using System.ComponentModel.DataAnnotations.Schema;

namespace ItemApi.Models
{
    // Back office Day Reports (api/DayReport) — rows of the z_sp_DayReport* procs (DBScript/21_BackOffice_DayReports.sql).
    // Bills and cash movements count by their own date (till clock), the Zs by their business date.

    public class DayReport
    {
        public DateTime Date { get; set; }
        public int? TerminalId { get; set; }
        public List<DayTill> Tills { get; set; } = new();
        public List<DayZ> ZReports { get; set; } = new();
        public List<DayCashMovement> CashMovements { get; set; } = new();
    }

    // z_sp_DayReportTills — one row per till. Payments: refunds negative. ExpectedCash = opening + cash + paid in − paid out.
    public class DayTill
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public string? TerminalName { get; set; }
        public DateTime? LastSyncAt { get; set; }
        public int Bills { get; set; }
        public int Refunds { get; set; }
        public int Voided { get; set; }
        public decimal SalesBeforeDiscount { get; set; }
        public decimal ItemDiscount { get; set; }
        public decimal BillDiscount { get; set; }
        public decimal SalesAmount { get; set; }
        public decimal RefundAmount { get; set; }
        public decimal NetSales { get; set; }
        public decimal Cash { get; set; }
        public decimal Card { get; set; }
        public decimal Bank { get; set; }
        public decimal Cheque { get; set; }
        public decimal OtherPay { get; set; }
        public decimal OpeningCash { get; set; }
        public decimal PaidIn { get; set; }
        public decimal PaidOut { get; set; }
        public decimal ExpectedCash { get; set; }
        public DateTime? FirstBillAt { get; set; }
        public DateTime? LastBillAt { get; set; }
        public DateTime? LastMoveAt { get; set; }
        // cash paid back on sale bills under 0 (till U039, U041), plus - already inside Cash, not a paid out
        public decimal CashBack { get; set; }
        public int CashBackBills { get; set; }
    }

    // z_sp_DayReportZ — Status 2 received, 3 reconciled, 4 mismatch
    public class DayZ
    {
        public int ZId { get; set; }
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int ZNo { get; set; }
        public DateTime BusinessDate { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public DateTime? OpenedAt { get; set; }
        public DateTime? ClosedAt { get; set; }
        public int InvoiceCount { get; set; }
        public decimal SalesAmount { get; set; }
        public decimal RefundAmount { get; set; }
        public decimal NetSales { get; set; }
        public decimal CashAmount { get; set; }
        public decimal CardAmount { get; set; }
        public decimal OtherAmount { get; set; }
        public decimal? BankAmount { get; set; }
        public decimal? ChequeAmount { get; set; }
        // card machine settlement typed at day end (U045 / U046); null = not entered. Difference = this − CardAmount
        public decimal? CardSettlement { get; set; }
        public decimal ItemDiscount { get; set; }
        public decimal BillDiscount { get; set; }
        public decimal OpeningCash { get; set; }
        public decimal PaidIn { get; set; }
        public decimal PaidOut { get; set; }
        public decimal ExpectedCash { get; set; }
        // drawer cash counted at day end (U054, z_tb_ZReport.CountedCash; null = not counted). Cash short / over =
        // CountedCash - ExpectedCash. Filled by DayReportRepository, not by the proc
        [NotMapped] public decimal? CountedCash { get; set; }
        // false = the till sent no cash in / out for this Z (none made, or a till without U018)
        public bool HasCashMovements { get; set; }
        public int Status { get; set; }
        public string? MismatchNote { get; set; }
        // cash paid back on the Z's sale bills under 0 (till U039, U041), plus - already inside CashAmount
        public decimal CashBack { get; set; }
        public int CashBackBills { get; set; }
    }

    // z_sp_DayReportCash — Kind 1 opening cash, 2 paid in, 3 paid out; Status 1 active, 9 replaced
    public class DayCashMovement
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int ZNo { get; set; }
        public int MoveId { get; set; }
        public int Kind { get; set; }
        public decimal Amount { get; set; }
        public string? Reason { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public DateTime CreatedAt { get; set; }
        public int Status { get; set; }
    }

    // z_sp_DayReportItems — Net* = sold − refunded; amounts after the item discount, before the bill discount
    public class DayItem
    {
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Barcode { get; set; }
        public string? Name { get; set; }
        public bool IsOther { get; set; }
        public decimal SoldQty { get; set; }
        public decimal RefundQty { get; set; }
        public decimal NetQty { get; set; }
        public decimal SoldAmount { get; set; }
        public decimal RefundAmount { get; set; }
        public decimal NetAmount { get; set; }
        public decimal Discount { get; set; }
        public int Bills { get; set; }
        public decimal MinPrice { get; set; }
        public decimal MaxPrice { get; set; }
        // after the bill discount share, lines with a cost only (NULL = none has one); UncostedQty = net qty left out
        public decimal? Cost { get; set; }
        public decimal? Profit { get; set; }
        public decimal UncostedQty { get; set; }
    }

    // z_sp_DayReportBills / z_sp_DayReportBill
    public class DayBill
    {
        public int InvoiceId { get; set; }
        public string InvoiceNo { get; set; } = "";
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int ZNo { get; set; }
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public decimal GrossAmount { get; set; }
        public decimal Discount { get; set; }
        public decimal NetAmount { get; set; }
        public int Status { get; set; }
        public int PriceType { get; set; }
        public int Lines { get; set; }
        public decimal ItemDiscount { get; set; }
        public decimal Cash { get; set; }
        public decimal Card { get; set; }
        // bank transfer (PayType 5) and cheque (PayType 6), U043; OtherPay = the rest (credit, voucher, points ...)
        public decimal Bank { get; set; }
        public decimal Cheque { get; set; }
        public decimal OtherPay { get; set; }
        // transfer reference / cheque number of the bill (U043), null = none
        public string? PayRef { get; set; }
        // refunds negative, NULL on a voided bill or when no line has a cost; UncostedLines = lines left out
        public decimal? Cost { get; set; }
        public decimal? Profit { get; set; }
        public int UncostedLines { get; set; }
        // back dated bill (U077): when it was really billed (InvDate = the day it was dated) and why; null = normal
        public DateTime? BackDatedAt { get; set; }
        public string? BackDateReason { get; set; }
    }

    // GET api/DayReport/Bill/{invoiceNo} — everything a bill copy shows
    public class DayBillDetail
    {
        public int InvoiceId { get; set; }
        public string InvoiceNo { get; set; } = "";
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public string? TerminalName { get; set; }
        public int ZNo { get; set; }
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public decimal GrossAmount { get; set; }
        public decimal Discount { get; set; }
        public decimal NetAmount { get; set; }
        public int Status { get; set; }
        public int PriceType { get; set; }
        public decimal ItemDiscount { get; set; }
        public decimal TotalQty { get; set; }
        // filled by separate procs (SqlQuery can't read lists)
        [NotMapped] public List<DayBillLine> Lines { get; set; } = new();
        [NotMapped] public List<DayBillPayment> Payments { get; set; } = new();
    }

    public class DayBillLine
    {
        public int LineNum { get; set; }
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Barcode { get; set; }
        public string? Name { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Discount { get; set; }
        public decimal Amount { get; set; }
        public int PriceType { get; set; }
    }

    // PayType 1 cash, 2 card, 3 credit, 4 voucher, 5 bank transfer, 6 cheque
    public class DayBillPayment
    {
        public int LineNum { get; set; }
        public int PayType { get; set; }
        public decimal Amount { get; set; }
        public string? RefNo { get; set; }
    }

    // GET api/DayReport/BankCheque — one bank transfer (PayType 5) / cheque (PayType 6) payment (z_sp_DayReportBankCheque, U042).
    // Amount negative on a refund bill (InvType 2); NetAmount = the bill's own amount (plus).
    public class DayBankChequeRow
    {
        public int InvoiceId { get; set; }
        public string InvoiceNo { get; set; } = "";
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int ZNo { get; set; }
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public decimal NetAmount { get; set; }
        public int LineNum { get; set; }
        public int PayType { get; set; }
        public decimal Amount { get; set; }
        public string? RefNo { get; set; }
        // U060: received (the cheque handed over / the transfer in the bank) or pending; z_tb_BankChequeStatus
        public bool Received { get; set; }
        public DateTime? ReceivedDate { get; set; }
        public string? ReceivedNote { get; set; }
        public string? ReceivedBy { get; set; }
        public DateTime? MarkedAt { get; set; }
        // U074: reference corrected on the back office - the till's reference before the first edit, last edit by / at
        public string? OrigRefNo { get; set; }
        public string? RefEditedBy { get; set; }
        public DateTime? RefEditedAt { get; set; }
        // U081: the customer kept on the payment line (z_tb_SalesPayment.CustomerId); null = none picked
        public int? CustomerId { get; set; }
        public string? CustomerName { get; set; }
        // U082: the customer payment that marked the line received; null = marked by hand / pending
        public int? ReceiptId { get; set; }
    }

    // ---- customer payments and balances (U082): a customer pays part of the TOTAL of the bills ----

    // GET api/DayReport/BankCheque/Balances: Balance = BillsTotal (pending) - OnAccount; minus = paid more than the bills
    public class BankChequeBalance
    {
        public int CustomerId { get; set; }
        public string CustomerName { get; set; } = "";
        public string? ShortName { get; set; }
        public bool Active { get; set; }
        public int Bills { get; set; }
        public decimal BillsTotal { get; set; }
        public decimal OnAccount { get; set; }
        public decimal Balance { get; set; }
    }

    // GET api/DayReport/BankCheque/Account/{customerId}
    public class BankChequeAccount
    {
        public List<BankChequeAccountBill> Bills { get; set; } = new();      // pending, oldest first
        public List<BankChequeReceipt> Receipts { get; set; } = new();       // newest first, cancelled too
    }

    public class BankChequeAccountBill
    {
        public int InvoiceId { get; set; }
        public int LineNum { get; set; }
        public string InvoiceNo { get; set; } = "";
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        public int PayType { get; set; }
        public string? RefNo { get; set; }
        public decimal Amount { get; set; }     // minus on a refund bill
    }

    public class BankChequeReceipt
    {
        public int ReceiptId { get; set; }
        public int PayType { get; set; }
        public string? RefNo { get; set; }
        public DateTime ReceivedDate { get; set; }
        public decimal Amount { get; set; }
        public decimal Adjust { get; set; }         // difference closed
        public decimal CreditChange { get; set; }   // + kept on account, - taken from it
        public string? Note { get; set; }
        public string? UserName { get; set; }
        public DateTime CreatedAt { get; set; }
        public int Status { get; set; }             // 1 active, 9 cancelled
        public string? CancelledBy { get; set; }
        public DateTime? CancelledAt { get; set; }
        public string? CancelReason { get; set; }
        public List<BankChequeReceiptBill> Bills { get; set; } = new();
    }

    public class BankChequeReceiptBill
    {
        public string InvoiceNo { get; set; } = "";
        public DateTime InvDate { get; set; }
        public decimal Amount { get; set; }
    }

    // z_sp_BankChequeReceipts: one row per bill of a payment (no bill = one row with no InvoiceNo)
    public class BankChequeReceiptRow
    {
        public int ReceiptId { get; set; }
        public int PayType { get; set; }
        public string? RefNo { get; set; }
        public DateTime ReceivedDate { get; set; }
        public decimal Amount { get; set; }
        public decimal Adjust { get; set; }         // difference closed
        public decimal CreditChange { get; set; }   // + kept on account, - taken from it
        public string? Note { get; set; }
        public string? UserName { get; set; }
        public DateTime CreatedAt { get; set; }
        public int Status { get; set; }             // 1 active, 9 cancelled
        public string? CancelledBy { get; set; }
        public DateTime? CancelledAt { get; set; }
        public string? CancelReason { get; set; }
        public string? InvoiceNo { get; set; }
        public DateTime? InvDate { get; set; }
        public decimal? BillAmount { get; set; }
    }

    // POST api/DayReport/BankCheque/Receive. ExpectedBalance = the balance on the page (changed since = refused)
    public class BankChequeReceiveRequest
    {
        public int CustomerId { get; set; }
        public int PayType { get; set; }
        public string? RefNo { get; set; }
        public DateTime? ReceivedDate { get; set; }
        public decimal Amount { get; set; }
        public decimal Adjust { get; set; }
        public string? Note { get; set; }
        public decimal ExpectedBalance { get; set; }
    }

    // Bills = lines marked received; OnAccount / Balance = the customer's after it
    public class BankChequeReceiveResult
    {
        public int ReceiptId { get; set; }
        public int Bills { get; set; }
        public decimal OnAccount { get; set; }
        public decimal Balance { get; set; }
    }

    // POST api/DayReport/BankCheque/Receipt/{id}/Cancel
    public class BankChequeCancelRequest
    {
        public string? Reason { get; set; }
    }

    // POST api/DayReport/BankCheque/Ref (U074): correct the reference / cheque no of one line (empty = none)
    public class BankChequeRefRequest
    {
        public int InvoiceId { get; set; }
        public int LineNum { get; set; }
        public string? RefNo { get; set; }
        // U081: true = also set the customer (null = none); false (an older page) = the customer is kept
        public bool SetCustomer { get; set; }
        public int? CustomerId { get; set; }
    }

    // POST api/DayReport/BankCheque/Status (U060): the ticked payment lines → received on ReceivedDate, or back to pending
    public class BankChequeStatusRequest
    {
        public bool Received { get; set; }
        public DateTime? ReceivedDate { get; set; }
        public string? Note { get; set; }
        public List<BankChequeKey> Lines { get; set; } = new();
    }

    // GET api/Sync/BankCheque (U060, z_sp_TillBankCheque): a till's bank transfer / cheque line with its status
    public class TillBankChequeLine
    {
        public string InvoiceNo { get; set; } = "";
        public int LineNum { get; set; }
        public int ZNo { get; set; }
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        public string? CashierId { get; set; }
        public int PayType { get; set; }
        public decimal Amount { get; set; }
        public string? RefNo { get; set; }
        public bool Received { get; set; }
        public DateTime? ReceivedDate { get; set; }
        public string? ReceivedNote { get; set; }
        public string? ReceivedBy { get; set; }
    }

    // POST api/Sync/BankCheque/Status (U060): the till marks its lines (by bill no) received / back to pending
    public class TillBankChequeStatusRequest
    {
        public int TerminalId { get; set; }
        public string? CashierId { get; set; }
        public bool Received { get; set; }
        public DateTime? ReceivedDate { get; set; }
        public string? Note { get; set; }
        public List<TillBankChequeKey> Lines { get; set; } = new();
    }

    public class TillBankChequeKey
    {
        public string InvoiceNo { get; set; } = "";
        public int LineNum { get; set; }
    }

    // z_sp_BankChequeSetStatus → lines changed
    public class BankChequeStatusResult
    {
        public int Changed { get; set; }
    }

    public class BankChequeKey
    {
        public int InvoiceId { get; set; }
        public int LineNum { get; set; }
    }

    // ─── upload from the tills (POST api/Sync/CashMovements) ────────────────────

    public class SyncCashMovementBatch
    {
        public int TerminalId { get; set; }
        public List<SyncCashMovement> Movements { get; set; } = new();
    }

    // zf_tb_CashMovement row of the till
    public class SyncCashMovement
    {
        public int MoveId { get; set; }
        public int ZNo { get; set; }
        public int Kind { get; set; }
        public decimal Amount { get; set; }
        public string? Reason { get; set; }
        public string? CashierId { get; set; }
        public DateTime CreatedAt { get; set; }
        public int Status { get; set; } = 1;
    }

    public class SyncCashMovementResult
    {
        public int Received { get; set; }
    }

    // ─── Voids & No Sale (api/DayReport/Loss, DBScript/22_BackOffice_VoidReport.sql) ─────────

    public class DayLoss
    {
        public DateTime Date { get; set; }
        public int? TerminalId { get; set; }
        public List<DayLossCashier> Cashiers { get; set; } = new();
        public List<DayVoidLine> Voids { get; set; } = new();
        public List<DayNoSale> NoSales { get; set; } = new();
    }

    // z_sp_DayReportLossCashiers — voids leave out lines of refund bills. VoidPercent = voids / (sales + voids) × 100
    public class DayLossCashier
    {
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public int Bills { get; set; }
        public decimal SalesAmount { get; set; }
        public int VoidLines { get; set; }
        public decimal VoidLineAmount { get; set; }
        public int VoidBills { get; set; }
        public decimal VoidBillAmount { get; set; }
        public int QtyCuts { get; set; }
        public decimal QtyCutAmount { get; set; }
        public decimal VoidTotal { get; set; }
        public decimal VoidPercent { get; set; }
        public int NoSales { get; set; }
        public int DrawerFailed { get; set; }
        public int Refunds { get; set; }
        public decimal RefundAmount { get; set; }
        public int VoidedBills { get; set; }
        public decimal VoidedAmount { get; set; }
    }

    // z_sp_DayReportVoids — Kind 1 void line, 2 void bill (same GroupNo), 3 qty made smaller
    public class DayVoidLine
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int VoidId { get; set; }
        public int GroupNo { get; set; }
        public DateTime LoggedAt { get; set; }
        public int Kind { get; set; }
        public int? ZNo { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public bool Refund { get; set; }
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Barcode { get; set; }
        public string? Name { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Amount { get; set; }
    }

    // z_sp_DayReportNoSales — Opened false = the drawer did not open
    public class DayNoSale
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int DrawerLogId { get; set; }
        public DateTime OpenedAt { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public string? Reason { get; set; }
        public bool Opened { get; set; }
    }

    // ─── upload from the tills (POST api/Sync/TillLog) ──────────────────────────

    public class SyncTillLogBatch
    {
        public int TerminalId { get; set; }
        public List<SyncVoidLog> Voids { get; set; } = new();
        public List<SyncDrawerLog> Drawer { get; set; } = new();
    }

    // zf_tb_VoidLog row of the till
    public class SyncVoidLog
    {
        public int VoidId { get; set; }
        public int GroupNo { get; set; }
        public DateTime LoggedAt { get; set; }
        public int Kind { get; set; }
        public int? ZNo { get; set; }
        public string? CashierId { get; set; }
        public bool Refund { get; set; }
        public int ItemId { get; set; }
        public string? Descrip { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Amount { get; set; }
    }

    // zf_tb_DrawerLog row of the till
    public class SyncDrawerLog
    {
        public int DrawerLogId { get; set; }
        public DateTime OpenedAt { get; set; }
        public int Kind { get; set; }
        public string? InvoiceNo { get; set; }
        public string? CashierId { get; set; }
        public string? Reason { get; set; }
        public bool Opened { get; set; }
    }

    public class SyncTillLogResult
    {
        public int Voids { get; set; }
        public int Drawer { get; set; }
    }

    // ─── Abandoned bills (api/DayReport/Abandoned, DBScript/23_BackOffice_AbandonedBills.sql) ─────────

    public class DayAbandoned
    {
        public DateTime Date { get; set; }
        public int? TerminalId { get; set; }
        public List<DayAbandonedBill> Bills { get; set; } = new();
        public List<DayAbandonedLine> Lines { get; set; } = new();
    }

    // z_sp_DayReportAbandoned — Outcome 1 taken back, 2 thrown away; FinalStatus 1 paid, 2 suspended, 3 cleared,
    // 8 thrown away, null = still open. DownMinutes = last change → till back.
    public class DayAbandonedBill
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public int AbandonId { get; set; }
        public int? ZNo { get; set; }
        public string? CashierId { get; set; }
        public string? CashierName { get; set; }
        public int InvType { get; set; }
        public int LineCount { get; set; }
        public decimal NetAmount { get; set; }
        public DateTime StartedAt { get; set; }
        public DateTime LastSavedAt { get; set; }
        public DateTime FoundAt { get; set; }
        public string? FoundBy { get; set; }
        public string? FoundByName { get; set; }
        public int DownMinutes { get; set; }
        public int Outcome { get; set; }
        public string? Reason { get; set; }
        public int? FinalStatus { get; set; }
        public DateTime? FinalAt { get; set; }
        public string? InvoiceNo { get; set; }
        public int? SuspendId { get; set; }
    }

    // z_sp_DayReportAbandonedLines — the lines when the till stopped
    public class DayAbandonedLine
    {
        public int TerminalId { get; set; }
        public int AbandonId { get; set; }
        public int LineNum { get; set; }
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Name { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Discount { get; set; }
        public decimal Amount { get; set; }
    }

    // ─── upload from the tills (POST api/Sync/AbandonedBills) ───────────────────

    public class SyncAbandonedBatch
    {
        public int TerminalId { get; set; }
        public List<SyncAbandonedBill> Bills { get; set; } = new();
        public List<SyncAbandonedLine> Lines { get; set; } = new();
    }

    // zf_tb_AbandonedBill row of the till
    public class SyncAbandonedBill
    {
        public int AbandonId { get; set; }
        public Guid DraftKey { get; set; }
        public int? ZNo { get; set; }
        public string? CashierId { get; set; }
        public int InvType { get; set; }
        public int LineCount { get; set; }
        public decimal NetAmount { get; set; }
        public DateTime StartedAt { get; set; }
        public DateTime LastSavedAt { get; set; }
        public DateTime FoundAt { get; set; }
        public string? FoundBy { get; set; }
        public int Outcome { get; set; }
        public string? Reason { get; set; }
        public int? FinalStatus { get; set; }
        public DateTime? FinalAt { get; set; }
        public string? InvoiceNo { get; set; }
        public int? SuspendId { get; set; }
    }

    // zf_tb_AbandonedBillItem row of the till
    public class SyncAbandonedLine
    {
        public int AbandonId { get; set; }
        public int LineNum { get; set; }
        public int ItemId { get; set; }
        public string? Descrip { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Discount { get; set; }
        public decimal Amount { get; set; }
    }

    public class SyncAbandonedResult
    {
        public int Bills { get; set; }
    }
}
