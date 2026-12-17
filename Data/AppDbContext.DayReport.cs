using System.Data;
using ItemApi.Models;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Data
{
    // Day Reports — read-only calls to the z_sp_DayReport* procs, and the till upload of cash movements
    // (DBScript/21_BackOffice_DayReports.sql, Updates/U018_BackOffice_DayReports.sql).
    public partial class AppDbContext
    {
        public Task<List<DayTill>> GetDayTillsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayTill>("z_sp_DayReportTills", date, locationId, terminalId);

        public Task<List<DayZ>> GetDayZReportsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayZ>("z_sp_DayReportZ", date, locationId, terminalId);

        public Task<List<DayCashMovement>> GetDayCashMovementsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayCashMovement>("z_sp_DayReportCash", date, locationId, terminalId);

        public Task<List<DayItem>> GetDayItemsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayItem>("z_sp_DayReportItems", date, locationId, terminalId);

        public Task<List<DayBill>> GetDayBillsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayBill>("z_sp_DayReportBills", date, locationId, terminalId);

        // bank transfer / cheque payments of the bills dated from..to (both included); payType null = both (U042)
        // status null = all, 0 = pending only, 1 = received only (U060)
        public async Task<List<DayBankChequeRow>> GetDayBankChequeAsync(DateTime from, DateTime to, int locationId, int? terminalId, int? payType, int? status)
        {
            await AutoReceiveBankChequeAsync(locationId);
            return await Database.SqlQueryRaw<DayBankChequeRow>(
                "EXEC dbo.z_sp_DayReportBankCheque @From = @From, @To = @To, @LocationId = @LocationId, @TerminalId = @TerminalId, @PayType = @PayType, @Status = @Status",
                new SqlParameter("@From", SqlDbType.Date) { Value = from.Date },
                new SqlParameter("@To", SqlDbType.Date) { Value = to.Date },
                new SqlParameter("@LocationId", locationId),
                new SqlParameter("@TerminalId", SqlDbType.Int) { Value = (object?)terminalId ?? DBNull.Value },
                new SqlParameter("@PayType", SqlDbType.Int) { Value = (object?)payType ?? DBNull.Value },
                new SqlParameter("@Status", SqlDbType.Int) { Value = (object?)status ?? DBNull.Value }).ToListAsync();
        }

        // ticked bank transfer / cheque lines → received on receivedDate (note), or back to pending (U060). → lines changed
        public async Task<int> SetBankChequeStatusAsync(BankChequeStatusRequest req, int locationId, int? userId)
        {
            // column order = dbo.z_tt_BankChequeKey
            var keys = new DataTable();
            keys.Columns.Add("InvoiceId", typeof(int));
            keys.Columns.Add("LineNum", typeof(int));
            foreach (var k in req.Lines.DistinctBy(k => (k.InvoiceId, k.LineNum)))
                keys.Rows.Add(k.InvoiceId, k.LineNum);

            return (await Database.SqlQueryRaw<BankChequeStatusResult>(
                "EXEC dbo.z_sp_BankChequeSetStatus @Received = @Received, @ReceivedDate = @ReceivedDate, @Note = @Note, @UserId = @UserId, @LocationId = @LocationId, @Keys = @Keys",
                new SqlParameter("@Received", SqlDbType.Bit) { Value = req.Received },
                new SqlParameter("@ReceivedDate", SqlDbType.Date) { Value = (object?)req.ReceivedDate?.Date ?? DBNull.Value },
                new SqlParameter("@Note", SqlDbType.NVarChar, 200) { Value = (object?)req.Note?.Trim() ?? DBNull.Value },
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value },
                new SqlParameter("@LocationId", locationId),
                new SqlParameter("@Keys", SqlDbType.Structured) { TypeName = "dbo.z_tt_BankChequeKey", Value = keys })
                .ToListAsync()).FirstOrDefault()?.Changed ?? 0;
        }

        // correct the reference / cheque no of one bank transfer / cheque line (U074) → 1 changed, 0 same as before
        public async Task<int> SetBankChequeRefAsync(BankChequeRefRequest req, int locationId, int? userId) =>
            (await Database.SqlQueryRaw<BankChequeStatusResult>(
                "EXEC dbo.z_sp_BankChequeSetRef @InvoiceId = @InvoiceId, @LineNum = @LineNum, @RefNo = @RefNo, @UserId = @UserId, @LocationId = @LocationId, " +
                "@SetCustomer = @SetCustomer, @CustomerId = @CustomerId",
                new SqlParameter("@SetCustomer", SqlDbType.Bit) { Value = req.SetCustomer },
                new SqlParameter("@CustomerId", SqlDbType.Int) { Value = (object?)req.CustomerId ?? DBNull.Value },
                new SqlParameter("@InvoiceId", req.InvoiceId),
                new SqlParameter("@LineNum", req.LineNum),
                new SqlParameter("@RefNo", SqlDbType.VarChar, 30) { Value = (object?)req.RefNo?.Trim() ?? DBNull.Value },
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value },
                new SqlParameter("@LocationId", locationId))
                .ToListAsync()).FirstOrDefault()?.Changed ?? 0;

        // ---- customer payments and balances (U082) ----

        public async Task<List<BankChequeBalance>> GetBankChequeBalancesAsync(int locationId)
        {
            await AutoReceiveBankChequeAsync(locationId);
            return await Database.SqlQueryRaw<BankChequeBalance>("EXEC dbo.z_sp_BankChequeBalances @LocationId = @LocationId",
                new SqlParameter("@LocationId", locationId)).ToListAsync();
        }

        // the customer's pending lines (oldest first) and payments (newest first)
        public async Task<BankChequeAccount> GetBankChequeAccountAsync(int customerId, int locationId)
        {
            await AutoReceiveBankChequeAsync(locationId);
            var bills = await Database.SqlQueryRaw<BankChequeAccountBill>(
                "EXEC dbo.z_sp_BankChequeAccountBills @CustomerId = @CustomerId, @LocationId = @LocationId",
                new SqlParameter("@CustomerId", customerId), new SqlParameter("@LocationId", locationId)).ToListAsync();
            var rows = await Database.SqlQueryRaw<BankChequeReceiptRow>(
                "EXEC dbo.z_sp_BankChequeReceipts @CustomerId = @CustomerId, @LocationId = @LocationId",
                new SqlParameter("@CustomerId", customerId), new SqlParameter("@LocationId", locationId)).ToListAsync();
            return new BankChequeAccount
            {
                Bills = bills,
                Receipts = rows.GroupBy(r => r.ReceiptId).Select(g =>
                {
                    var r = g.First();
                    return new BankChequeReceipt
                    {
                        ReceiptId = r.ReceiptId, PayType = r.PayType, RefNo = r.RefNo, ReceivedDate = r.ReceivedDate,
                        Amount = r.Amount, Adjust = r.Adjust, CreditChange = r.CreditChange, Note = r.Note,
                        UserName = r.UserName, CreatedAt = r.CreatedAt, Status = r.Status,
                        CancelledBy = r.CancelledBy, CancelledAt = r.CancelledAt, CancelReason = r.CancelReason,
                        Bills = g.Where(x => x.InvoiceNo != null).Select(x => new BankChequeReceiptBill
                        {
                            InvoiceNo = x.InvoiceNo!, InvDate = x.InvDate ?? default, Amount = x.BillAmount ?? 0
                        }).ToList()
                    };
                }).ToList()
            };
        }

        // saves a payment; whole bills are marked received, oldest first, the rest stays on account
        public async Task<BankChequeReceiveResult> ReceiveBankChequeAsync(BankChequeReceiveRequest req, int locationId, int? userId) =>
            (await Database.SqlQueryRaw<BankChequeReceiveResult>(
                "EXEC dbo.z_sp_BankChequeReceive @CustomerId = @CustomerId, @PayType = @PayType, @RefNo = @RefNo, @ReceivedDate = @ReceivedDate, " +
                "@Amount = @Amount, @Adjust = @Adjust, @Note = @Note, @ExpectedBalance = @ExpectedBalance, @UserId = @UserId, @LocationId = @LocationId",
                new SqlParameter("@CustomerId", req.CustomerId),
                new SqlParameter("@PayType", req.PayType),
                new SqlParameter("@RefNo", SqlDbType.VarChar, 50) { Value = (object?)req.RefNo?.Trim() ?? DBNull.Value },
                new SqlParameter("@ReceivedDate", SqlDbType.Date) { Value = (object?)req.ReceivedDate?.Date ?? DBNull.Value },
                new SqlParameter("@Amount", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = req.Amount },
                new SqlParameter("@Adjust", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = req.Adjust },
                new SqlParameter("@Note", SqlDbType.NVarChar, 200) { Value = (object?)req.Note?.Trim() ?? DBNull.Value },
                new SqlParameter("@ExpectedBalance", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = req.ExpectedBalance },
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value },
                new SqlParameter("@LocationId", locationId))
                .ToListAsync()).First();

        public async Task CancelBankChequeReceiptAsync(int receiptId, string reason, int locationId, int? userId) =>
            await Database.SqlQueryRaw<BankChequeStatusResult>(
                "EXEC dbo.z_sp_BankChequeCancelReceipt @ReceiptId = @ReceiptId, @Reason = @Reason, @UserId = @UserId, @LocationId = @LocationId",
                new SqlParameter("@ReceiptId", receiptId),
                new SqlParameter("@Reason", SqlDbType.NVarChar, 200) { Value = reason },
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value },
                new SqlParameter("@LocationId", locationId)).ToListAsync();

        // the till's lines: Z zNo (any status) + its earlier lines still pending (U060)
        public async Task<List<TillBankChequeLine>> GetTillBankChequeAsync(int terminalId, int? zNo)
        {
            await AutoReceiveBankChequeAsync(null, terminalId);
            return await Database.SqlQueryRaw<TillBankChequeLine>(
                "EXEC dbo.z_sp_TillBankCheque @TerminalId = @TerminalId, @ZNo = @ZNo",
                new SqlParameter("@TerminalId", terminalId),
                new SqlParameter("@ZNo", SqlDbType.Int) { Value = (object?)zNo ?? DBNull.Value }).ToListAsync();
        }

        // U086: the bank transfer / cheque lines of customers with AutoReceive (own use, no money comes) are marked
        // received before the status is read. A db without U086: nothing happens.
        private Task AutoReceiveBankChequeAsync(int? locationId, int? terminalId = null) =>
            Database.ExecuteSqlRawAsync(
                "IF OBJECT_ID(N'dbo.z_sp_BankChequeAutoReceive', 'P') IS NOT NULL " +
                "EXEC dbo.z_sp_BankChequeAutoReceive @LocationId = @LocationId, @TerminalId = @TerminalId",
                new SqlParameter("@LocationId", SqlDbType.Int) { Value = (object?)locationId ?? DBNull.Value },
                new SqlParameter("@TerminalId", SqlDbType.Int) { Value = (object?)terminalId ?? DBNull.Value });

        // the till marks its lines (by bill no) received / back to pending (U060) → lines changed
        public async Task<int> SetTillBankChequeStatusAsync(TillBankChequeStatusRequest req)
        {
            // column order = dbo.z_tt_TillBankChequeKey
            var keys = new DataTable();
            keys.Columns.Add("InvoiceNo", typeof(string));
            keys.Columns.Add("LineNum", typeof(int));
            foreach (var k in req.Lines.DistinctBy(k => (k.InvoiceNo.Trim(), k.LineNum)))
                keys.Rows.Add(k.InvoiceNo.Trim(), k.LineNum);

            return (await Database.SqlQueryRaw<BankChequeStatusResult>(
                "EXEC dbo.z_sp_TillBankChequeSetStatus @TerminalId = @TerminalId, @CashierId = @CashierId, @Received = @Received, @ReceivedDate = @ReceivedDate, @Note = @Note, @Keys = @Keys",
                new SqlParameter("@TerminalId", req.TerminalId),
                new SqlParameter("@CashierId", SqlDbType.VarChar, 50) { Value = (object?)req.CashierId?.Trim() ?? DBNull.Value },
                new SqlParameter("@Received", SqlDbType.Bit) { Value = req.Received },
                new SqlParameter("@ReceivedDate", SqlDbType.Date) { Value = (object?)req.ReceivedDate?.Date ?? DBNull.Value },
                new SqlParameter("@Note", SqlDbType.NVarChar, 200) { Value = (object?)req.Note?.Trim() ?? DBNull.Value },
                new SqlParameter("@Keys", SqlDbType.Structured) { TypeName = "dbo.z_tt_TillBankChequeKey", Value = keys })
                .ToListAsync()).FirstOrDefault()?.Changed ?? 0;
        }

        // null = no such bill
        public async Task<DayBillDetail?> GetDayBillAsync(string invoiceNo)
        {
            var bill = (await BillQuery<DayBillDetail>("z_sp_DayReportBill", invoiceNo)).FirstOrDefault();
            if (bill == null)
                return null;

            bill.Lines = await BillQuery<DayBillLine>("z_sp_DayReportBillLines", invoiceNo);
            bill.Payments = await BillQuery<DayBillPayment>("z_sp_DayReportBillPayments", invoiceNo);
            return bill;
        }

        // A movement made after its finished (reconciled) Z was closed is of another Z with the same number (till db reset
        // / replaced): not saved, so the old Z's cash stays right. Both times are the till's clock. Logged as an error.
        private async Task<List<SyncCashMovement>> WithoutOtherZMovementsAsync(int terminalId, List<SyncCashMovement> rows)
        {
            if (rows.Count == 0)
                return rows;
            string zNos = string.Join(",", rows.Select(r => r.ZNo).Distinct());   // ints only
            var closed = (await Database.SqlQueryRaw<ClosedZ>(
                "SELECT ZNo, ClosedAt FROM dbo.z_tb_ZReport WHERE TerminalId = @TerminalId AND Status = 3 " +
                $"AND ClosedAt IS NOT NULL AND ZNo IN ({zNos})",
                new SqlParameter("@TerminalId", terminalId)).ToListAsync()).ToDictionary(z => z.ZNo, z => z.ClosedAt);

            var keep = new List<SyncCashMovement>();
            foreach (var m in rows)
            {
                if (closed.TryGetValue(m.ZNo, out var at) && m.CreatedAt > at.AddSeconds(5))
                    Serilog.Log.Error("Z number used again: cash movement {MoveId} of till {TerminalId} (Z {ZNo}, kind {Kind}, {Amount}, made " +
                        "{CreatedAt}) was NOT saved - the Z with this number was closed {ClosedAt}", m.MoveId, terminalId, m.ZNo, m.Kind,
                        m.Amount, m.CreatedAt, at);
                else
                    keep.Add(m);
            }
            return keep;
        }

        private class ClosedZ
        {
            public int ZNo { get; set; }
            public DateTime ClosedAt { get; set; }
        }

        public async Task<SyncCashMovementResult> SyncCashMovementsAsync(int terminalId, List<SyncCashMovement> rows)
        {
            rows = await WithoutOtherZMovementsAsync(terminalId, rows);
            if (rows.Count == 0)
                return new SyncCashMovementResult();

            // column order = dbo.z_tt_CashMovement
            var t = new DataTable();
            t.Columns.Add("MoveId", typeof(int));
            t.Columns.Add("ZNo", typeof(int));
            t.Columns.Add("Kind", typeof(int));
            t.Columns.Add("Amount", typeof(decimal));
            t.Columns.Add("Reason", typeof(string));
            t.Columns.Add("CashierId", typeof(string));
            t.Columns.Add("CreatedAt", typeof(DateTime));
            t.Columns.Add("Status", typeof(int));
            foreach (var m in rows.GroupBy(r => r.MoveId).Select(g => g.Last()))
                t.Rows.Add(m.MoveId, m.ZNo, m.Kind, m.Amount, (object?)m.Reason ?? DBNull.Value,
                           (object?)m.CashierId ?? DBNull.Value, m.CreatedAt, m.Status);

            var result = await Database.SqlQueryRaw<SyncCashMovementResult>(
                "EXEC dbo.z_sp_SyncCashMovements @TerminalId = @TerminalId, @Rows = @Rows",
                new SqlParameter("@TerminalId", terminalId),
                new SqlParameter("@Rows", SqlDbType.Structured) { TypeName = "dbo.z_tt_CashMovement", Value = t }).ToListAsync();
            return result.FirstOrDefault() ?? new SyncCashMovementResult();
        }

        public Task<List<DayLossCashier>> GetDayLossCashiersAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayLossCashier>("z_sp_DayReportLossCashiers", date, locationId, terminalId);

        public Task<List<DayVoidLine>> GetDayVoidsAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayVoidLine>("z_sp_DayReportVoids", date, locationId, terminalId);

        public Task<List<DayNoSale>> GetDayNoSalesAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayNoSale>("z_sp_DayReportNoSales", date, locationId, terminalId);

        // void lines and drawer openings of a till (DBScript/22_BackOffice_VoidReport.sql)
        public async Task<SyncTillLogResult> SyncTillLogAsync(int terminalId, List<SyncVoidLog> voids, List<SyncDrawerLog> drawer)
        {
            // column order = dbo.z_tt_TillVoidLog
            var v = new DataTable();
            v.Columns.Add("VoidId", typeof(int));
            v.Columns.Add("GroupNo", typeof(int));
            v.Columns.Add("LoggedAt", typeof(DateTime));
            v.Columns.Add("Kind", typeof(int));
            v.Columns.Add("ZNo", typeof(int));
            v.Columns.Add("CashierId", typeof(string));
            v.Columns.Add("Refund", typeof(bool));
            v.Columns.Add("ItemId", typeof(int));
            v.Columns.Add("Descrip", typeof(string));
            v.Columns.Add("Qty", typeof(decimal));
            v.Columns.Add("UnitPrice", typeof(decimal));
            v.Columns.Add("Amount", typeof(decimal));
            foreach (var r in voids.GroupBy(r => r.VoidId).Select(g => g.Last()))
                v.Rows.Add(r.VoidId, r.GroupNo, r.LoggedAt, r.Kind, (object?)r.ZNo ?? DBNull.Value, (object?)r.CashierId ?? DBNull.Value,
                           r.Refund, r.ItemId, (object?)r.Descrip ?? DBNull.Value, r.Qty, r.UnitPrice, r.Amount);

            // column order = dbo.z_tt_TillDrawerLog
            var d = new DataTable();
            d.Columns.Add("DrawerLogId", typeof(int));
            d.Columns.Add("OpenedAt", typeof(DateTime));
            d.Columns.Add("Kind", typeof(int));
            d.Columns.Add("InvoiceNo", typeof(string));
            d.Columns.Add("CashierId", typeof(string));
            d.Columns.Add("Reason", typeof(string));
            d.Columns.Add("Opened", typeof(bool));
            foreach (var r in drawer.GroupBy(r => r.DrawerLogId).Select(g => g.Last()))
                d.Rows.Add(r.DrawerLogId, r.OpenedAt, r.Kind, (object?)r.InvoiceNo ?? DBNull.Value, (object?)r.CashierId ?? DBNull.Value,
                           (object?)r.Reason ?? DBNull.Value, r.Opened);

            var result = await Database.SqlQueryRaw<SyncTillLogResult>(
                "EXEC dbo.z_sp_SyncTillLog @TerminalId = @TerminalId, @Voids = @Voids, @Drawer = @Drawer",
                new SqlParameter("@TerminalId", terminalId),
                new SqlParameter("@Voids", SqlDbType.Structured) { TypeName = "dbo.z_tt_TillVoidLog", Value = v },
                new SqlParameter("@Drawer", SqlDbType.Structured) { TypeName = "dbo.z_tt_TillDrawerLog", Value = d }).ToListAsync();
            return result.FirstOrDefault() ?? new SyncTillLogResult();
        }

        public Task<List<DayAbandonedBill>> GetDayAbandonedAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayAbandonedBill>("z_sp_DayReportAbandoned", date, locationId, terminalId);

        public Task<List<DayAbandonedLine>> GetDayAbandonedLinesAsync(DateTime date, int locationId, int? terminalId) =>
            DayQuery<DayAbandonedLine>("z_sp_DayReportAbandonedLines", date, locationId, terminalId);

        // bills a till found still open after a restart (DBScript/23_BackOffice_AbandonedBills.sql)
        public async Task<SyncAbandonedResult> SyncAbandonedBillsAsync(int terminalId, List<SyncAbandonedBill> bills, List<SyncAbandonedLine> lines)
        {
            // column order = dbo.z_tt_TillAbandonedBill
            var b = new DataTable();
            b.Columns.Add("AbandonId", typeof(int));
            b.Columns.Add("DraftKey", typeof(Guid));
            b.Columns.Add("ZNo", typeof(int));
            b.Columns.Add("CashierId", typeof(string));
            b.Columns.Add("InvType", typeof(int));
            b.Columns.Add("LineCount", typeof(int));
            b.Columns.Add("NetAmount", typeof(decimal));
            b.Columns.Add("StartedAt", typeof(DateTime));
            b.Columns.Add("LastSavedAt", typeof(DateTime));
            b.Columns.Add("FoundAt", typeof(DateTime));
            b.Columns.Add("FoundBy", typeof(string));
            b.Columns.Add("Outcome", typeof(int));
            b.Columns.Add("Reason", typeof(string));
            b.Columns.Add("FinalStatus", typeof(int));
            b.Columns.Add("FinalAt", typeof(DateTime));
            b.Columns.Add("InvoiceNo", typeof(string));
            b.Columns.Add("SuspendId", typeof(int));
            foreach (var r in bills.GroupBy(r => r.AbandonId).Select(g => g.Last()))
                b.Rows.Add(r.AbandonId, r.DraftKey, (object?)r.ZNo ?? DBNull.Value, (object?)r.CashierId ?? DBNull.Value, r.InvType,
                           r.LineCount, r.NetAmount, r.StartedAt, r.LastSavedAt, r.FoundAt, (object?)r.FoundBy ?? DBNull.Value,
                           r.Outcome, (object?)r.Reason ?? DBNull.Value, (object?)r.FinalStatus ?? DBNull.Value,
                           (object?)r.FinalAt ?? DBNull.Value, (object?)r.InvoiceNo ?? DBNull.Value, (object?)r.SuspendId ?? DBNull.Value);

            // column order = dbo.z_tt_TillAbandonedLine
            var l = new DataTable();
            l.Columns.Add("AbandonId", typeof(int));
            l.Columns.Add("LineNum", typeof(int));
            l.Columns.Add("ItemId", typeof(int));
            l.Columns.Add("Descrip", typeof(string));
            l.Columns.Add("Qty", typeof(decimal));
            l.Columns.Add("UnitPrice", typeof(decimal));
            l.Columns.Add("Discount", typeof(decimal));
            l.Columns.Add("Amount", typeof(decimal));
            foreach (var r in lines.GroupBy(r => (r.AbandonId, r.LineNum)).Select(g => g.Last()))
                l.Rows.Add(r.AbandonId, r.LineNum, r.ItemId, (object?)r.Descrip ?? DBNull.Value, r.Qty, r.UnitPrice, r.Discount, r.Amount);

            var result = await Database.SqlQueryRaw<SyncAbandonedResult>(
                "EXEC dbo.z_sp_SyncAbandonedBills @TerminalId = @TerminalId, @Bills = @Bills, @Lines = @Lines",
                new SqlParameter("@TerminalId", terminalId),
                new SqlParameter("@Bills", SqlDbType.Structured) { TypeName = "dbo.z_tt_TillAbandonedBill", Value = b },
                new SqlParameter("@Lines", SqlDbType.Structured) { TypeName = "dbo.z_tt_TillAbandonedLine", Value = l }).ToListAsync();
            return result.FirstOrDefault() ?? new SyncAbandonedResult();
        }

        // Tills > Z report: discounts / refunds / exchanges / voids of one Z (U047). null = no U047 on the db.
        public async Task<ZReportDetails?> GetZReportDetailsAsync(int terminalId, int zNo, int locationId)
        {
            try
            {
                return (await Database.SqlQueryRaw<ZReportDetails>(
                    "EXEC dbo.z_sp_ZReportDetails @TerminalId = @TerminalId, @ZNo = @ZNo, @LocationId = @LocationId",
                    new SqlParameter("@TerminalId", terminalId),
                    new SqlParameter("@ZNo", zNo),
                    new SqlParameter("@LocationId", locationId)).ToListAsync()).FirstOrDefault();
            }
            catch (SqlException ex) when (ex.Number == 2812)   // procedure not there (U047 not run)
            {
                return null;
            }
        }

        private async Task<List<T>> DayQuery<T>(string proc, DateTime date, int locationId, int? terminalId)
        {
            return await Database.SqlQueryRaw<T>(
                $"EXEC dbo.{proc} @Date = @Date, @LocationId = @LocationId, @TerminalId = @TerminalId",
                new SqlParameter("@Date", SqlDbType.Date) { Value = date.Date },
                new SqlParameter("@LocationId", locationId),
                new SqlParameter("@TerminalId", SqlDbType.Int) { Value = (object?)terminalId ?? DBNull.Value }).ToListAsync();
        }

        private async Task<List<T>> BillQuery<T>(string proc, string invoiceNo)
        {
            return await Database.SqlQueryRaw<T>(
                $"EXEC dbo.{proc} @InvoiceNo = @InvoiceNo",
                new SqlParameter("@InvoiceNo", SqlDbType.VarChar, 30) { Value = invoiceNo }).ToListAsync();
        }
    }
}
