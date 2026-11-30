using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using ItemApi.Models;
using Microsoft.Data.SqlClient;
using Serilog;

namespace ItemApi.Service
{
    // Day end slips on WhatsApp (U078): after a till balance the slips it prints (cash in / out, bank transfers, cheques,
    // Z report) come up from the till (POST api/Sync/ZSlips) and go as pictures to the numbers on Settings > WhatsApp
    // (WaZ.Phone1 / WaZ.Phone2) and the group there (WaZ.Group, U079), through the local WhatsApp sender.
    // The slips are kept first (z_tb_WaZSlip) with a row a number / group (z_tb_WaZSend.Phone), then sent in the background: the till
    // never waits for WhatsApp, and a slip that did not go (sender off, server restarted) goes later. One number failing
    // does not stop or repeat the other. WaZ.Enabled off / no number = the slips are not kept and nothing is sent.
    // Cash to bank and card (U080, WaZ.Takings): when the Z report itself arrives (POST api/Sync/ZReport), a short text
    // message with its figures goes the same way - kept as a slip with Width 0 (Body = the text), once per Z.
    public class WaZSlipService : BackgroundService
    {
        public const string KeyPrefix = "WaZ.", EnabledKey = "WaZ.Enabled", Phone1Key = "WaZ.Phone1", Phone2Key = "WaZ.Phone2",
            GroupKey = "WaZ.Group", TakingsKey = "WaZ.Takings";
        private const int TextWidth = 0;   // z_tb_WaZSlip.Width of a text message
        private const int MaxTries = 10, KeepDays = 3;

        private readonly IConfiguration _config;
        private readonly SemaphoreSlim _wake = new(0, 1);

        public WaZSlipService(IConfiguration config) => _config = config;

        // Same rules as the sender (WhatsAppSender/server.js): 077 123 4567 -> 94771234567. null = not a phone number.
        public static string? Normalize(string? phone)
        {
            var d = new string((phone ?? "").Where(char.IsAsciiDigit).ToArray());
            if (d.StartsWith("00")) d = d[2..];
            if (d.Length == 10 && d[0] == '0') d = "94" + d[1..];
            else if (d.Length == 9 && d[0] != '0') d = "94" + d;
            return d.Length is >= 10 and <= 15 && d[0] != '0' ? d : null;
        }

        private static readonly Regex GroupId = new(@"^[0-9]{5,30}(-[0-9]{5,20})?@g\.us\z", RegexOptions.CultureInvariant);

        public static bool IsGroup(string? id) => id != null && GroupId.IsMatch(id);

        // WaZ.Group = "<group id>|<name>" (the name is only to show). null = no / not a group.
        public static string? ParseGroup(string? value)
        {
            var id = (value ?? "").Split('|', 2)[0].Trim();
            return IsGroup(id) ? id : null;
        }

        private static Task<WhatsAppSender.Result> SendPictureAsync(string to, string fileName, byte[] png, string caption, CancellationToken ct) =>
            IsGroup(to)
                ? WhatsAppSender.SendFileToGroupAsync(to, fileName, png, "image/png", caption, ct)
                : WhatsAppSender.SendFileAsync(to, fileName, png, "image/png", caption, ct);

        private static Task<WhatsAppSender.Result> SendTextAsync(string to, string text, CancellationToken ct) =>
            IsGroup(to) ? WhatsAppSender.SendTextToGroupAsync(to, text, ct) : WhatsAppSender.SendTextAsync(to, text, ct);

        private async Task<SqlConnection> OpenAsync(CancellationToken ct = default)
        {
            var con = new SqlConnection(_config.GetConnectionString("DefaultConnection"));
            try { await con.OpenAsync(ct); }
            catch { await con.DisposeAsync(); throw; }
            return con;
        }

        private static async Task<(bool Enabled, List<string> Phones, bool Takings)> SettingsAsync(SqlConnection con)
        {
            var v = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            await using var cmd = new SqlCommand(
                "SELECT SettingKey, ISNULL(Value, DefaultValue) FROM dbo.z_tb_Setting WHERE SettingKey LIKE 'WaZ.%'", con);
            await using var r = await cmd.ExecuteReaderAsync();
            while (await r.ReadAsync()) v[r.GetString(0)] = r.IsDBNull(1) ? "" : r.GetString(1);
            var phones = new[] { Phone1Key, Phone2Key }.Select(k => Normalize(v.GetValueOrDefault(k)))
                .OfType<string>().Distinct().ToList();   // the same number typed twice gets them once
            if (ParseGroup(v.GetValueOrDefault(GroupKey)) is { } group) phones.Add(group);
            return (v.GetValueOrDefault(EnabledKey) == "1", phones, v.GetValueOrDefault(TakingsKey) == "1");   // no row (no U080) = off
        }

        // Keeps the slips to send; returns how many. 0 = switched off, no number or group, or sent up before.
        public async Task<int> SaveAsync(WaZSlipBatch b)
        {
            await using var con = await OpenAsync();
            var (enabled, phones, _) = await SettingsAsync(con);
            if (!enabled || phones.Count == 0) return 0;

            var saved = 0;
            await using (var tx = (SqlTransaction)await con.BeginTransactionAsync())
            {
                for (var i = 0; i < b.Slips.Count; i++)
                {
                    var s = b.Slips[i];
                    if (await InsertAsync(con, tx, phones, b.BatchKey, i + 1, b.TerminalId, b.TerminalCode, b.ZNo, b.ClosedAt,
                            s.Title, s.Width, JsonSerializer.Serialize(s.Lines)))
                        saved++;
                }
                await tx.CommitAsync();
            }
            if (saved > 0) Wake();
            return saved;
        }

        private void Wake()
        {
            try { _wake.Release(); } catch (SemaphoreFullException) { /* already asked */ }
        }

        // one slip / message with a row a number or group; false = it is kept already
        private static async Task<bool> InsertAsync(SqlConnection con, SqlTransaction tx, List<string> phones, Guid key, int no,
            int terminalId, string? terminalCode, int zNo, DateTime? closedAt, string title, int width, string body)
        {
            await using var cmd = new SqlCommand(
                "INSERT dbo.z_tb_WaZSlip (BatchKey, SlipNo, TerminalId, TerminalCode, ZNo, ClosedAt, Title, Width, Body) " +
                "SELECT @Key, @No, @Term, @Code, @Z, @Closed, @Title, @Width, @Body WHERE NOT EXISTS " +
                "(SELECT 1 FROM dbo.z_tb_WaZSlip WITH (UPDLOCK, HOLDLOCK) WHERE BatchKey = @Key AND SlipNo = @No); " +
                "SELECT CASE WHEN @@ROWCOUNT = 1 THEN CAST(SCOPE_IDENTITY() AS INT) END;", con, tx);
            cmd.Parameters.AddWithValue("@Key", key);
            cmd.Parameters.AddWithValue("@No", no);
            cmd.Parameters.AddWithValue("@Term", terminalId);
            cmd.Parameters.AddWithValue("@Code", (object?)terminalCode ?? DBNull.Value);
            cmd.Parameters.AddWithValue("@Z", zNo);
            cmd.Parameters.AddWithValue("@Closed", (object?)closedAt ?? DBNull.Value);
            cmd.Parameters.AddWithValue("@Title", title);
            cmd.Parameters.AddWithValue("@Width", width);
            cmd.Parameters.AddWithValue("@Body", body);
            if (await cmd.ExecuteScalarAsync() is not int slipId) return false;
            foreach (var phone in phones)
            {
                await using var add = new SqlCommand("INSERT dbo.z_tb_WaZSend (SlipId, Phone) VALUES (@Id, @Phone)", con, tx);
                add.Parameters.AddWithValue("@Id", slipId);
                add.Parameters.AddWithValue("@Phone", phone);
                await add.ExecuteNonQueryAsync();
            }
            return true;
        }

        // ---- cash to bank and card (U080) -----------------------------------------------------------------------------

        // false = no message to make (the figures need not be read)
        public async Task<bool> TakingsOnAsync()
        {
            await using var con = await OpenAsync();
            var (enabled, phones, takings) = await SettingsAsync(con);
            return enabled && takings && phones.Count > 0;
        }

        private static string Rs(decimal n) => "Rs " + n.ToString("#,##0.00", CultureInfo.InvariantCulture);

        // zt = this Z, day = every Z of its business date so far (AppDbContext.GetZTakingsAsync / GetDayTakingsAsync - the
        // same figures as the cheque sheet)
        public static string TakingsText(string till, ZReportSubmit z, DayTakings zt, DayTakings day)
        {
            var how = zt.SlipZCount > 0 ? "from the cash slip"
                : zt.CountedZCount > 0 ? "counted cash - opening cash"
                : "cash not counted: cash sales + paid in - paid out";
            var sb = new StringBuilder();
            sb.Append('*').Append(till).Append(" - Z ").Append(z.ZNo).Append("*\n");
            if (z.ClosedAt is DateTime at) sb.Append(at.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture)).Append('\n');
            sb.Append("\nCash to bank: *").Append(Rs(zt.BankCash)).Append("*\n(").Append(how).Append(")\n");
            sb.Append("Card: *").Append(Rs(zt.Card)).Append('*');
            if (day.ZCount > 1)
                sb.Append("\n\n*Total ").Append(z.BusinessDate.ToString("dd/MM/yyyy", CultureInfo.InvariantCulture))
                  .Append(" so far (").Append(day.ZCount).Append(" Z)*\nCash to bank: *").Append(Rs(day.BankCash))
                  .Append("*\nCard: *").Append(Rs(day.Card)).Append('*');
            return sb.ToString();
        }

        // Keeps the message; false = off, sent up before, or an old Z. The till sends a Z again while it does not
        // reconcile: the key is made from the till, Z and its day end, so the message goes once. A Z closed more than
        // KeepDays ago (sent again after this was switched on) gets none.
        public async Task<bool> SaveTakingsAsync(ZReportSubmit z, DayTakings zt, DayTakings day)
        {
            if (zt.ZCount == 0 || z.ClosedAt is not DateTime closed || closed < DateTime.Now.AddDays(-KeepDays)) return false;
            await using var con = await OpenAsync();
            var (enabled, phones, takings) = await SettingsAsync(con);
            if (!enabled || !takings || phones.Count == 0) return false;

            string? code;
            await using (var cmd = new SqlCommand("SELECT TerminalCode FROM dbo.z_tb_Terminal WHERE TerminalId = @Id", con))
            {
                cmd.Parameters.AddWithValue("@Id", z.TerminalId);
                code = await cmd.ExecuteScalarAsync() as string;
            }
            if (code?.Length > 20) code = code[..20];
            var till = string.IsNullOrWhiteSpace(code) ? "Till " + z.TerminalId : code;
            var key = new Guid(MD5.HashData(Encoding.UTF8.GetBytes(
                $"takings|{z.TerminalId}|{z.ZNo}|{closed.ToString("yyyyMMddHHmmss", CultureInfo.InvariantCulture)}")));

            bool saved;
            await using (var tx = (SqlTransaction)await con.BeginTransactionAsync())
            {
                saved = await InsertAsync(con, tx, phones, key, 1, z.TerminalId, code, z.ZNo, closed,
                    $"CASH TO BANK / CARD Z{z.ZNo}", TextWidth, TakingsText(till, z, zt, day));
                await tx.CommitAsync();
            }
            if (saved) Wake();
            return saved;
        }

        // straight after slips arrive, and every minute for the ones that did not go
        protected override async Task ExecuteAsync(CancellationToken stoppingToken)
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(20), stoppingToken);
                while (!stoppingToken.IsCancellationRequested)
                {
                    try { await SendWaitingAsync(stoppingToken); }
                    catch (SqlException ex) when (ex.Number == 208) { /* db without U078: nothing to send */ }
                    catch (Exception ex) when (!stoppingToken.IsCancellationRequested) { Log.Error(ex, "WhatsApp day end slips: send failed"); }
                    await _wake.WaitAsync(TimeSpan.FromMinutes(1), stoppingToken);
                }
            }
            catch (Exception) when (stoppingToken.IsCancellationRequested) { /* stopping */ }
        }

        private record Waiting(int SlipId, string Phone, int PartsSent, int Tries, string Till, int ZNo, DateTime? ClosedAt,
            string Title, int Width, string Body);

        private async Task SendWaitingAsync(CancellationToken ct)
        {
            await using var con = await OpenAsync(ct);
            if (!(await SettingsAsync(con)).Enabled) return;   // switched off: the waiting ones stop too

            var list = new List<Waiting>();
            await using (var cmd = new SqlCommand(
                "SELECT d.SlipId, d.Phone, d.PartsSent, d.Tries, ISNULL(s.TerminalCode, CAST(s.TerminalId AS VARCHAR(10))), " +
                "  s.ZNo, s.ClosedAt, s.Title, s.Width, s.Body " +
                "FROM dbo.z_tb_WaZSend d JOIN dbo.z_tb_WaZSlip s ON s.SlipId = d.SlipId " +
                "WHERE d.SentAt IS NULL AND d.Tries < @Max AND d.NextTryAt <= GETDATE() AND s.CreatedAt > DATEADD(DAY, -@Days, GETDATE()) " +
                "ORDER BY d.SlipId, d.Phone", con))
            {
                cmd.Parameters.AddWithValue("@Max", MaxTries);
                cmd.Parameters.AddWithValue("@Days", KeepDays);
                await using var r = await cmd.ExecuteReaderAsync(ct);
                while (await r.ReadAsync(ct))
                    list.Add(new Waiting(r.GetInt32(0), r.GetString(1), r.GetInt32(2), r.GetInt32(3), r.GetString(4), r.GetInt32(5),
                        r.IsDBNull(6) ? null : r.GetDateTime(6), r.GetString(7), r.GetInt32(8), r.GetString(9)));
            }

            foreach (var w in list)
            {
                // the sender is off / not linked: not a try, all wait for the next minute
                if (!(await WhatsAppSender.GetStatusAsync(ct)).Ready) return;
                await SendOneAsync(con, w, ct);
            }
        }

        private static async Task SendOneAsync(SqlConnection con, Waiting w, CancellationToken ct)
        {
            string? error = null;
            try
            {
                if (w.Width == TextWidth)
                {
                    var sent = await SendTextAsync(w.Phone, w.Body, ct);
                    if (!sent.Ok) error = sent.Error ?? "not sent";
                }
                var parts = w.Width == TextWidth ? new List<List<WaZSlipLine>>()
                    : WaZSlipImage.Parts(JsonSerializer.Deserialize<List<WaZSlipLine>>(w.Body) ?? new());
                for (var i = w.PartsSent; i < parts.Count; i++)
                {
                    var caption = $"{w.Till} - {w.Title}"
                        + (parts.Count > 1 ? $" ({i + 1}/{parts.Count})" : "")
                        + (w.ClosedAt is DateTime at ? "\n" + at.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture) : "");
                    var res = await SendPictureAsync(w.Phone, $"{w.Till}-Z{w.ZNo}-{w.SlipId}-{i + 1}.png",
                        WaZSlipImage.Render(parts[i], w.Width), caption, ct);
                    if (!res.Ok)
                    {
                        error = res.Error ?? "not sent";
                        break;
                    }
                    // each picture is marked when it went, so a retry goes on from the next one
                    await UpdateAsync(con, w, "PartsSent = @Parts", ("@Parts", i + 1));
                }
            }
            catch (Exception ex) when (!ct.IsCancellationRequested) { error = ex.Message; }
            if (error != null && ct.IsCancellationRequested) return;   // stopped in the middle: not a failed try

            if (error == null)
            {
                await UpdateAsync(con, w, "SentAt = GETDATE(), Error = NULL");
                Log.Information("WhatsApp day end: {Till} {Title} sent to {Phone}", w.Till, w.Title, w.Phone);
                return;
            }
            await UpdateAsync(con, w, "Tries = Tries + 1, NextTryAt = DATEADD(MINUTE, @Wait, GETDATE()), Error = @Error",
                ("@Wait", (w.Tries + 1) * 2), ("@Error", error[..Math.Min(400, error.Length)]));
            Log.Warning("WhatsApp day end: {Till} {Title} NOT sent to {Phone} (try {Try} of {Max}): {Error}",
                w.Till, w.Title, w.Phone, w.Tries + 1, MaxTries, error);
        }

        // Settings > WhatsApp > Test: a sample slip picture to one number (a normalized one) or group id, now. Nothing is
        // kept; works with WaZ.Enabled off, so it can be checked first. Returns null = sent, else why not.
        public static async Task<string?> SendTestAsync(string to, CancellationToken ct)
        {
            var status = await WhatsAppSender.GetStatusAsync(ct);
            if (!status.Ready)
                return $"The WhatsApp sender on the server is not ready ({status.State}).";
            const int width = 48;
            var lines = new List<WaZSlipLine>
            {
                new() { Text = "*** TEST ***", Align = 1, Bold = true, Tall = true },
                new() { Text = "Till balance reports on WhatsApp", Align = 1 },
                new() { Text = new string('-', width) },
                new() { Text = "Sent" + DateTime.Now.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture).PadLeft(width - 4) },
                new() { Text = new string('-', width) },
                new() { Text = $"This {(IsGroup(to) ? "group" : "number")} can get the till balance reports.", Align = 1 },
            };
            var res = await SendPictureAsync(to, "test.png", WaZSlipImage.Render(lines, width), "TEST - till balance reports", ct);
            Log.Information("WhatsApp day end test to {To}: {Result}", to, res.Ok ? "sent" : "FAILED " + res.Error);
            return res.Ok ? null : res.Error ?? "not sent";
        }

        private static async Task UpdateAsync(SqlConnection con, Waiting w, string set, params (string Name, object Value)[] values)
        {
            await using var cmd = new SqlCommand($"UPDATE dbo.z_tb_WaZSend SET {set} WHERE SlipId = @Id AND Phone = @Phone", con);
            cmd.Parameters.AddWithValue("@Id", w.SlipId);
            cmd.Parameters.AddWithValue("@Phone", w.Phone);
            foreach (var (name, value) in values) cmd.Parameters.AddWithValue(name, value);
            await cmd.ExecuteNonQueryAsync();
        }
    }
}
