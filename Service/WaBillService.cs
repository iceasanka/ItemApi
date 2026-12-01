using System.Data;
using System.Globalization;
using System.Text;
using ItemApi.Data;
using ItemApi.Models;
using ItemApi.Repositories;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;
using Serilog;

namespace ItemApi.Service
{
    // WhatsApp bills (U076): a bill paid by bank transfer (PayType 5) / cheque (6) is sent on WhatsApp to the customer
    // picked at the till (z_tb_SalesPayment.CustomerId, U081). No customer on the bill (older bills / tills) = the one
    // whose SHORT NAME (Customers page) the cashier typed in the till's Reference / cheque no box (e.g. HQ).
    // Sent through the local WhatsApp sender (WhatsAppSender/server.js, Service/WhatsAppSender.cs) from the shop's number.
    //   manual  - Bank transfer & cheque report: tick bills > WhatsApp (each bill, or one list a customer). Any customer
    //             with a phone, Auto send on or off. A bill can be sent again.
    //   live    - setting WaBill.Live: as soon as the till uploads the bill (SyncController.Invoices).
    //   at time - setting WaBill.Schedule + WaBill.Time: every day, the bills of the last WaBill.Days days not sent yet.
    //   live / at time: only customers with Auto send on (z_tb_Customer.WaBills), never a refund, never a bill sent before.
    // WaBill.Enabled off = nothing is sent at all (everything as before U076). Every send / try is in z_tb_WaBillSend.
    public class WaBillService : BackgroundService
    {
        public const byte ModeManual = 1, ModeLive = 2, ModeTimed = 3;

        private readonly IConfiguration _config;
        private readonly IServiceScopeFactory _scopes;
        private readonly int _locationId;
        private readonly SemaphoreSlim _gate = new(1, 1);   // one send run at a time (no bill sent twice by two runs)
        private DateTime? _timedDoneFor;                     // the day the timed send last ran for

        public WaBillService(IConfiguration config, IServiceScopeFactory scopes, IOptions<AppSettings> app)
        {
            _config = config;
            _scopes = scopes;
            _locationId = app.Value.LocationId;
        }

        private string Conn => _config.GetConnectionString("DefaultConnection")!;
        private string Shop => _config["WhatsAppSender:ShopName"] ?? "";

        // ---- settings -------------------------------------------------------------------------------------------------

        // Image: a bill goes as a picture (WaBillImage) instead of text; ListItems: a list message shows each bill's items
        public record Settings(bool Enabled, bool Live, bool Schedule, TimeSpan Time, bool ScheduleList, int Days,
            bool Image, bool ListItems);

        public async Task<Settings> ReadSettingsAsync()
        {
            var v = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                await using var con = new SqlConnection(Conn);
                await con.OpenAsync();
                await using var cmd = new SqlCommand(
                    "SELECT SettingKey, ISNULL(Value, DefaultValue) FROM dbo.z_tb_Setting WHERE SettingKey LIKE 'WaBill.%'", con);
                await using var r = await cmd.ExecuteReaderAsync();
                while (await r.ReadAsync()) v[r.GetString(0)] = r.IsDBNull(1) ? "" : r.GetString(1).Trim();
            }
            catch (SqlException ex) when (ex.Number == 208)
            {
                // z_tb_Setting missing: off
            }
            return new Settings(
                v.GetValueOrDefault("WaBill.Enabled", "0") == "1",
                v.GetValueOrDefault("WaBill.Live", "0") == "1",
                v.GetValueOrDefault("WaBill.Schedule", "0") == "1",
                TimeSpan.TryParse(v.GetValueOrDefault("WaBill.Time", "21:00"), out var t) && t < TimeSpan.FromDays(1) ? t : new TimeSpan(21, 0, 0),
                v.GetValueOrDefault("WaBill.ScheduleList", "1") == "2",
                int.TryParse(v.GetValueOrDefault("WaBill.Days", "7"), out var d) && d is >= 1 and <= 31 ? d : 7,
                v.GetValueOrDefault("WaBill.Image", "0") == "1",
                v.GetValueOrDefault("WaBill.ListItems", "0") == "1");
        }

        // ---- the bills and their customers ----------------------------------------------------------------------------

        public class WaCustomer
        {
            public int CustomerId { get; set; }
            public string Name { get; set; } = "";
            public string? Phone { get; set; }
            public bool Auto { get; set; }
        }

        public class WaBill
        {
            public int InvoiceId { get; set; }
            public string InvoiceNo { get; set; } = "";
            public DateTime InvDate { get; set; }
            public int InvType { get; set; }
            public decimal NetAmount { get; set; }
            public decimal Bank { get; set; }
            public decimal Cheque { get; set; }
            public List<string> Refs { get; set; } = new();
            // the customer kept on the bill (U081). Set = only that customer, never one found by the reference
            public int? LinkedId { get; set; }
            public WaCustomer? Customer { get; set; }
            // the last send of this bill (null = never)
            public DateTime? LastAt { get; set; }
            public bool? LastOk { get; set; }
            public string? LastError { get; set; }
            public byte? LastMode { get; set; }
            public bool EverSent { get; set; }
        }

        // the active customers: by id, and by short name (those with one)
        private async Task<(Dictionary<int, WaCustomer> ById, Dictionary<string, WaCustomer> ByName)> CustomersAsync(SqlConnection con)
        {
            var byId = new Dictionary<int, WaCustomer>();
            var map = new Dictionary<string, WaCustomer>(StringComparer.OrdinalIgnoreCase);
            await using var cmd = new SqlCommand(
                "SELECT CustomerId, Name, Phone, WaBills, ShortName FROM dbo.z_tb_Customer WHERE Status = 1", con);
            await using var r = await cmd.ExecuteReaderAsync();
            while (await r.ReadAsync())
            {
                var c = new WaCustomer
                {
                    CustomerId = r.GetInt32(0), Name = r.GetString(1),
                    Phone = r.IsDBNull(2) ? null : r.GetString(2).Trim(), Auto = r.GetBoolean(3),
                };
                byId[c.CustomerId] = c;
                foreach (var n in CustomerRepository.ShortNames(r.IsDBNull(4) ? null : r.GetString(4))) map.TryAdd(n, c);
            }
            return (byId, map);
        }

        // bank transfer / cheque bills (not voided) of this location: by id, by bill no or by date range
        private async Task<List<WaBill>> BillsAsync(SqlConnection con, IEnumerable<int>? ids = null, IEnumerable<string>? nos = null,
            DateTime? from = null, DateTime? to = null)
        {
            var where = new StringBuilder("p.PayType IN (5, 6) AND s.Status <> 9 AND s.LocationId = @Loc");
            await using var cmd = new SqlCommand { Connection = con };
            cmd.Parameters.AddWithValue("@Loc", _locationId);
            if (ids != null)
            {
                var t = new DataTable(); t.Columns.Add("Id", typeof(int));
                foreach (var i in ids.Distinct()) t.Rows.Add(i);
                cmd.Parameters.Add(new SqlParameter("@Ids", SqlDbType.Structured) { TypeName = "dbo.z_tt_IdList", Value = t });
                where.Append(" AND s.InvoiceId IN (SELECT Id FROM @Ids)");
            }
            if (nos != null)
            {
                var list = nos.Distinct().ToList();
                if (list.Count == 0) return new();
                var names = new List<string>();
                for (var i = 0; i < list.Count; i++) { names.Add("@N" + i); cmd.Parameters.AddWithValue("@N" + i, list[i]); }
                where.Append($" AND s.InvoiceNo IN ({string.Join(",", names)})");
            }
            if (from != null) { where.Append(" AND s.InvDate >= @From"); cmd.Parameters.AddWithValue("@From", from.Value); }
            if (to != null) { where.Append(" AND s.InvDate < @To"); cmd.Parameters.AddWithValue("@To", to.Value); }

            cmd.CommandText =
                "SELECT s.InvoiceId, s.InvoiceNo, s.InvDate, s.InvType, s.NetAmount, p.PayType, p.Amount, LTRIM(RTRIM(ISNULL(p.RefNo, ''))), p.CustomerId " +
                "FROM dbo.z_tb_SalesInvoice s JOIN dbo.z_tb_SalesPayment p ON p.InvoiceId = s.InvoiceId " +
                $"WHERE {where} ORDER BY s.InvDate, s.InvoiceId, p.LineNum";
            var bills = new Dictionary<int, WaBill>();
            await using (var r = await cmd.ExecuteReaderAsync())
                while (await r.ReadAsync())
                {
                    var id = r.GetInt32(0);
                    if (!bills.TryGetValue(id, out var b))
                        bills[id] = b = new WaBill
                        {
                            InvoiceId = id, InvoiceNo = r.GetString(1), InvDate = r.GetDateTime(2),
                            InvType = Convert.ToInt32(r.GetValue(3)), NetAmount = r.GetDecimal(4),
                        };
                    var amount = r.GetDecimal(6);
                    if (Convert.ToInt32(r.GetValue(5)) == 5) b.Bank += amount; else b.Cheque += amount;
                    var reference = r.GetString(7).ToUpperInvariant();
                    if (reference.Length > 0 && !b.Refs.Contains(reference)) b.Refs.Add(reference);
                    if (b.LinkedId == null && !r.IsDBNull(8)) b.LinkedId = r.GetInt32(8);
                }
            if (bills.Count == 0) return new();

            var (byId, byName) = await CustomersAsync(con);
            foreach (var b in bills.Values)
                b.Customer = b.LinkedId != null ? byId.GetValueOrDefault(b.LinkedId.Value)
                    : b.Refs.Select(x => byName.GetValueOrDefault(x)).FirstOrDefault(c => c != null);

            // last send + ever sent ok
            var t2 = new DataTable(); t2.Columns.Add("Id", typeof(int));
            foreach (var i in bills.Keys) t2.Rows.Add(i);
            await using var last = new SqlCommand(
                "SELECT w.InvoiceId, w.SentAt, w.Ok, w.Error, w.Mode, " +
                "  CASE WHEN EXISTS (SELECT 1 FROM dbo.z_tb_WaBillSend o WHERE o.InvoiceId = w.InvoiceId AND o.Ok = 1) THEN 1 ELSE 0 END " +
                "FROM dbo.z_tb_WaBillSend w JOIN (SELECT InvoiceId, MAX(SendId) SendId FROM dbo.z_tb_WaBillSend " +
                "  WHERE InvoiceId IN (SELECT Id FROM @Ids) GROUP BY InvoiceId) m ON m.SendId = w.SendId", con);
            last.Parameters.Add(new SqlParameter("@Ids", SqlDbType.Structured) { TypeName = "dbo.z_tt_IdList", Value = t2 });
            await using (var r = await last.ExecuteReaderAsync())
                while (await r.ReadAsync())
                {
                    var b = bills[r.GetInt32(0)];
                    b.LastAt = r.GetDateTime(1); b.LastOk = r.GetBoolean(2);
                    b.LastError = r.IsDBNull(3) ? null : r.GetString(3); b.LastMode = r.GetByte(4);
                    b.EverSent = r.GetInt32(5) == 1;
                }
            return bills.Values.ToList();
        }

        // the report page: customer + last send of these bills
        public async Task<List<WaBill>> StatusAsync(IEnumerable<int> invoiceIds)
        {
            await using var con = new SqlConnection(Conn);
            await con.OpenAsync();
            return await BillsAsync(con, ids: invoiceIds);
        }

        // ---- the message text -----------------------------------------------------------------------------------------

        private static readonly CultureInfo Lk = CultureInfo.GetCultureInfo("en-US");
        private static string Rs(decimal n) => n.ToString("#,##0.00", Lk);
        private static string Qty(decimal n) => n.ToString("0.###", Lk);

        private static string PaidBy(WaBill b)
        {
            var how = b.Bank != 0 && b.Cheque != 0 ? "bank transfer / cheque" : b.Cheque != 0 ? "cheque" : "bank transfer";
            return b.Refs.Count > 0 ? $"{how} - ref {string.Join(", ", b.Refs)}" : how;
        }

        // the bill with its lines and payments (null = not found)
        private async Task<DayBillDetail?> DetailAsync(string invoiceNo)
        {
            using var scope = _scopes.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            return await db.GetDayBillAsync(invoiceNo);
        }

        private async Task<string> BillTextAsync(WaBill b)
        {
            var d = await DetailAsync(b.InvoiceNo);
            var sb = new StringBuilder();
            if (Shop.Length > 0) sb.Append('*').Append(Shop).Append("*\n");
            sb.Append(b.InvType == 2 ? "*REFUND* " : "").Append("Bill: ").Append(b.InvoiceNo).Append('\n');
            sb.Append("Date: ").Append(b.InvDate.ToString("dd/MM/yyyy HH:mm", Lk)).Append('\n');
            if (b.Customer != null) sb.Append("Customer: ").Append(b.Customer.Name).Append('\n');
            sb.Append('\n');
            if (d != null)
            {
                foreach (var l in d.Lines)
                {
                    sb.Append(l.Name).Append('\n');
                    sb.Append("   ").Append(Qty(l.Qty)).Append(" x ").Append(Rs(l.UnitPrice));
                    if (l.Discount != 0) sb.Append(" - ").Append(Rs(l.Discount));
                    sb.Append(" = ").Append(Rs(l.Amount)).Append('\n');
                }
                if (d.Discount != 0) sb.Append("\nBill discount: -").Append(Rs(d.Discount)).Append('\n');
            }
            sb.Append("\n*TOTAL: Rs ").Append(Rs(b.NetAmount)).Append("*\n");
            sb.Append("Paid by ").Append(PaidBy(b)).Append('\n');
            sb.Append("\nThank you!");
            return sb.ToString();
        }

        private async Task<string> ListTextAsync(WaCustomer c, List<WaBill> bills, bool withItems)
        {
            var sb = new StringBuilder();
            if (Shop.Length > 0) sb.Append('*').Append(Shop).Append("*\n");
            sb.Append("Bills for ").Append(c.Name).Append('\n');
            var first = bills.Min(x => x.InvDate); var last = bills.Max(x => x.InvDate);
            sb.Append(first.Date == last.Date ? first.ToString("dd/MM/yyyy", Lk)
                : $"{first.ToString("dd/MM/yyyy", Lk)} - {last.ToString("dd/MM/yyyy", Lk)}").Append("\n\n");
            var n = 0;
            foreach (var b in bills.OrderBy(x => x.InvDate))
            {
                n++;
                sb.Append(n).Append(". ").Append(b.InvDate.ToString("dd/MM", Lk)).Append("  ").Append(b.InvoiceNo)
                  .Append("  Rs ").Append(Rs(b.NetAmount)).Append(b.InvType == 2 ? " (refund)" : "").Append('\n');
                sb.Append("    ").Append(PaidBy(b)).Append('\n');
                if (withItems)
                {
                    var d = await DetailAsync(b.InvoiceNo);
                    foreach (var l in d?.Lines ?? new())
                        sb.Append("    - ").Append(l.Name).Append("  ").Append(Qty(l.Qty)).Append(" x ").Append(Rs(l.UnitPrice))
                          .Append(" = ").Append(Rs(l.Amount)).Append('\n');
                    sb.Append('\n');
                }
            }
            sb.Append("\n*TOTAL: Rs ").Append(Rs(bills.Sum(x => x.NetAmount))).Append("*  (").Append(bills.Count)
              .Append(bills.Count == 1 ? " bill)" : " bills)").Append("\n\nThank you!");
            return sb.ToString();
        }

        // ---- sending --------------------------------------------------------------------------------------------------

        public record SendResult(int Sent, int Failed, int Skipped, List<string> Notes);

        // send the bills: each one alone, or one list a customer. Bills with no customer / no phone are skipped.
        private async Task<SendResult> SendAsync(SqlConnection con, List<WaBill> bills, bool asList, byte mode, int? userId, Settings s)
        {
            int sent = 0, failed = 0, skipped = 0;
            var notes = new List<string>();
            foreach (var b in bills.Where(b => b.Customer == null))
            {
                skipped++;
                notes.Add(b.LinkedId != null ? $"{b.InvoiceNo}: the bill's customer was deleted"
                    : b.Refs.Count == 0 ? $"{b.InvoiceNo}: no reference on the bill"
                    : $"{b.InvoiceNo}: no customer with short name {string.Join(", ", b.Refs)}");
            }
            foreach (var g in bills.Where(b => b.Customer != null).GroupBy(b => b.Customer!.CustomerId))
            {
                var c = g.First().Customer!;
                var list = g.ToList();
                if (string.IsNullOrWhiteSpace(c.Phone))
                {
                    skipped += list.Count;
                    notes.Add($"{c.Name}: no phone number");
                    continue;
                }
                // a message: its bills + how it is sent (a list as text; a bill as text, or a picture with WaBill.Image)
                var messages = asList
                    ? new List<(List<WaBill> Bills, Func<Task<WhatsAppSender.Result>> Send)>
                        { (list, async () => await WhatsAppSender.SendTextAsync(c.Phone!, await ListTextAsync(c, list, s.ListItems))) }
                    : list.Select(b => (new List<WaBill> { b }, (Func<Task<WhatsAppSender.Result>>)(() => SendBillAsync(c, b, s.Image)))).ToList();
                foreach (var (mb, send) in messages)
                {
                    WhatsAppSender.Result r;
                    try { r = await send(); }
                    catch (Exception ex) { r = new WhatsAppSender.Result(false, null, ex.Message); }
                    await LogAsync(con, mb, c, r, mode, asList, userId);
                    if (r.Ok) sent += mb.Count;
                    else
                    {
                        failed += mb.Count;
                        notes.Add($"{c.Name}: {r.Error}");
                    }
                }
            }
            return new SendResult(sent, failed, skipped, notes);
        }

        // one bill: as text, or (WaBill.Image) as a picture with a one-line caption
        private async Task<WhatsAppSender.Result> SendBillAsync(WaCustomer c, WaBill b, bool image)
        {
            if (!image) return await WhatsAppSender.SendTextAsync(c.Phone!, await BillTextAsync(b));
            var d = await DetailAsync(b.InvoiceNo);
            if (d == null) return new WhatsAppSender.Result(false, null, $"Bill {b.InvoiceNo} not found");
            var png = WaBillImage.Render(d, Shop, c.Name);
            var caption = $"{(b.InvType == 2 ? "Refund" : "Bill")} {b.InvoiceNo} - Rs {Rs(b.NetAmount)}\nPaid by {PaidBy(b)}";
            return await WhatsAppSender.SendFileAsync(c.Phone!, b.InvoiceNo + ".png", png, "image/png", caption);
        }

        private static async Task LogAsync(SqlConnection con, List<WaBill> bills, WaCustomer c, WhatsAppSender.Result r,
            byte mode, bool asList, int? userId)
        {
            int? listNo = null;
            foreach (var b in bills)
            {
                await using var cmd = new SqlCommand(
                    "INSERT dbo.z_tb_WaBillSend (InvoiceId, CustomerId, Phone, Mode, ListNo, Ok, Error, UserId) " +
                    "VALUES (@Inv, @Cust, @Phone, @Mode, @List, @Ok, @Err, @User); SELECT CAST(SCOPE_IDENTITY() AS INT);", con);
                cmd.Parameters.AddWithValue("@Inv", b.InvoiceId);
                cmd.Parameters.AddWithValue("@Cust", c.CustomerId);
                cmd.Parameters.AddWithValue("@Phone", (object?)c.Phone?[..Math.Min(20, c.Phone.Length)] ?? DBNull.Value);
                cmd.Parameters.AddWithValue("@Mode", mode);
                cmd.Parameters.AddWithValue("@List", (object?)listNo ?? DBNull.Value);
                cmd.Parameters.AddWithValue("@Ok", r.Ok);
                var err = r.Ok ? null : r.Error ?? "not sent";
                cmd.Parameters.AddWithValue("@Err", (object?)err?[..Math.Min(400, err.Length)] ?? DBNull.Value);
                cmd.Parameters.AddWithValue("@User", (object?)userId ?? DBNull.Value);
                var id = (int)(await cmd.ExecuteScalarAsync())!;
                // a list message: every row gets the first row's id as ListNo
                if (asList && listNo == null && bills.Count > 0)
                {
                    listNo = id;
                    await using var u = new SqlCommand("UPDATE dbo.z_tb_WaBillSend SET ListNo = @Id WHERE SendId = @Id", con);
                    u.Parameters.AddWithValue("@Id", id);
                    await u.ExecuteNonQueryAsync();
                }
            }
            Log.Information("WhatsApp bill {Mode} to {Customer} {Phone}: {Bills} {Result}", mode, c.Name, c.Phone,
                string.Join(",", bills.Select(b => b.InvoiceNo)), r.Ok ? "sent" : "FAILED " + r.Error);
        }

        // the report page: send the ticked bills (any customer with a phone, sent before or not)
        public async Task<SendResult> SendManualAsync(IEnumerable<int> invoiceIds, bool asList, int? userId)
        {
            var s = await ReadSettingsAsync();
            if (!s.Enabled) throw new InvalidOperationException("WhatsApp bills are off (Settings > WhatsApp).");
            await _gate.WaitAsync();
            try
            {
                await using var con = new SqlConnection(Conn);
                await con.OpenAsync();
                var bills = await BillsAsync(con, ids: invoiceIds);
                if (bills.Count == 0) return new SendResult(0, 0, 0, new() { "No bank transfer / cheque bill among the ticked lines." });
                return await SendAsync(con, bills, asList, ModeManual, userId, s);
            }
            finally { _gate.Release(); }
        }

        // auto (live / at time): customers with Auto send on, sales only, never sent before
        private static List<WaBill> AutoOnly(List<WaBill> bills) =>
            bills.Where(b => b.Customer is { Auto: true } && b.InvType != 2 && !b.EverSent).ToList();

        // SyncController.Invoices: the bills just uploaded (never waits for WhatsApp, never fails the upload)
        public void OnUploaded(IEnumerable<string> invoiceNos)
        {
            var nos = invoiceNos.Where(n => !string.IsNullOrWhiteSpace(n)).ToList();
            if (nos.Count == 0) return;
            _ = Task.Run(async () =>
            {
                try
                {
                    var s = await ReadSettingsAsync();
                    if (!s.Enabled || !s.Live) return;
                    await _gate.WaitAsync();
                    try
                    {
                        await using var con = new SqlConnection(Conn);
                        await con.OpenAsync();
                        var bills = AutoOnly(await BillsAsync(con, nos: nos));
                        if (bills.Count > 0) await SendAsync(con, bills, false, ModeLive, null, s);
                    }
                    finally { _gate.Release(); }
                }
                catch (Exception ex)
                {
                    Log.Error(ex, "WhatsApp bills: live send failed");
                }
            });
        }

        // the timed send: every minute, once a day after the set time
        protected override async Task ExecuteAsync(CancellationToken stoppingToken)
        {
            try { await Task.Delay(TimeSpan.FromSeconds(45), stoppingToken); } catch (OperationCanceledException) { return; }
            while (!stoppingToken.IsCancellationRequested)
            {
                try { await TickAsync(); }
                catch (Exception ex) { Log.Error(ex, "WhatsApp bills: timed send failed"); }
                try { await Task.Delay(TimeSpan.FromMinutes(1), stoppingToken); } catch (OperationCanceledException) { return; }
            }
        }

        private async Task TickAsync()
        {
            var now = DateTime.Now;
            if (_timedDoneFor == now.Date) return;
            var s = await ReadSettingsAsync();
            if (!s.Enabled || !s.Schedule || now < now.Date + s.Time) return;
            // the sender not up yet: try again next minute (bills stay unsent, nothing is logged)
            if (!(await WhatsAppSender.GetStatusAsync()).Ready) return;

            await _gate.WaitAsync();
            try
            {
                await using var con = new SqlConnection(Conn);
                await con.OpenAsync();
                var bills = AutoOnly(await BillsAsync(con, from: now.Date.AddDays(1 - s.Days), to: now.Date.AddDays(1)));
                _timedDoneFor = now.Date;
                if (bills.Count == 0) return;
                var r = await SendAsync(con, bills, s.ScheduleList, ModeTimed, null, s);
                Log.Information("WhatsApp bills timed send: {Sent} sent, {Failed} failed", r.Sent, r.Failed);
            }
            finally { _gate.Release(); }
        }
    }
}
