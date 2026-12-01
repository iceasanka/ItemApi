using System.ComponentModel.DataAnnotations;
using System.ComponentModel.DataAnnotations.Schema;

namespace ItemApi.Models
{
    // ─── Entities (read-only in EF; written by z_sp_* procs) ─────────────────────

    // Cashier till registered with the back office
    [Table("z_tb_Terminal")]
    public class Terminal
    {
        [Key]
        [DatabaseGenerated(DatabaseGeneratedOption.None)]
        public int TerminalId { get; set; }

        [MaxLength(10)]
        public string TerminalCode { get; set; }

        public int LocationId { get; set; }

        [MaxLength(50)]
        public string? TerminalName { get; set; }

        // 1 active, 0 disabled (sync refused)
        public int Status { get; set; }

        public int LastZNo { get; set; }

        public DateTime? LastSyncAt { get; set; }

        public DateTime? LastItemSyncAt { get; set; }

        public DateTime CDate { get; set; }
    }

    [Table("z_tb_ZReport")]
    public class ZReport
    {
        [Key]
        public int ZId { get; set; }
        public int TerminalId { get; set; }
        public int ZNo { get; set; }
        public int LocationId { get; set; }
        public DateTime BusinessDate { get; set; }
        [MaxLength(20)]
        public string? CashierId { get; set; }
        public DateTime? OpenedAt { get; set; }
        public DateTime? ClosedAt { get; set; }
        public int? FromSeq { get; set; }
        public int? ToSeq { get; set; }
        public int InvoiceCount { get; set; }
        public int LineCount { get; set; }
        [Column(TypeName = "decimal(18,3)")] public decimal TotalQty { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal SalesAmount { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal RefundAmount { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal NetSales { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal CashAmount { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal CardAmount { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal OtherAmount { get; set; }
        // part of OtherAmount: bank transfer (PayType 5) and cheque (PayType 6); null = the till sent no split
        [Column(TypeName = "decimal(18,2)")] public decimal? BankAmount { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal? ChequeAmount { get; set; }
        // card machine settlement typed at day end on the till (U045); null = not entered. Difference = this - CardAmount
        [Column(TypeName = "decimal(18,2)")] public decimal? CardSettlement { get; set; }
        public int? SrvInvoiceCount { get; set; }
        public int? SrvLineCount { get; set; }
        [Column(TypeName = "decimal(18,3)")] public decimal? SrvTotalQty { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal? SrvNetSales { get; set; }
        public int? MissingCount { get; set; }
        // Meta.ZReportStatus
        public int Status { get; set; }
        [MaxLength(500)]
        public string? MismatchNote { get; set; }
        public DateTime SubmittedAt { get; set; }
        public DateTime? ReconciledAt { get; set; }

        [NotMapped]
        public string? TerminalCode { get; set; }

        // Z search and GET ZReport/{terminalId}/{zNo}: drawer cash counted at day end (U054, null = not counted) and what should be in the drawer
        // (opening cash + cash sales + paid in - paid out). Cash short / over = CountedCash - ExpectedCash
        [NotMapped]
        public decimal? CountedCash { get; set; }
        [NotMapped]
        public decimal? ExpectedCash { get; set; }

        [NotMapped]
        public List<ZReportItem>? Items { get; set; }

        // GET ZReport/{terminalId}/{zNo} only: discounts / refunds / exchanges / voids (z_sp_ZReportDetails, U047);
        // null = not read (no U047)
        [NotMapped]
        public ZReportDetails? Details { get; set; }
    }

    // One row of z_sp_ZReportDetails (U047), from the Z's bills and void log on the server. Amounts plus.
    // Exchange = sale bills with items brought back (minus lines), already inside the sales.
    // Voids: Kind 1 void line, 2 void bill (bills = groups), 3 qty made smaller; lines of refund bills left out.
    public class ZReportDetails
    {
        public decimal ItemDiscount { get; set; }
        public decimal BillDiscount { get; set; }
        public int RefundBills { get; set; }
        public decimal RefundAmount { get; set; }
        public int ExchangeBills { get; set; }
        public decimal ExchangeAmount { get; set; }
        public int VoidLines { get; set; }
        public decimal VoidLineAmount { get; set; }
        public int VoidBills { get; set; }
        public decimal VoidBillAmount { get; set; }
        public int QtyCuts { get; set; }
        public decimal QtyCutAmount { get; set; }
    }

    // Key (ZId, ItemId) set in AppDbContext.StockLedger.cs
    [Table("z_tb_ZReportItem")]
    public class ZReportItem
    {
        public int ZId { get; set; }
        public int ItemId { get; set; }
        [Column(TypeName = "decimal(18,3)")] public decimal Qty { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal Amount { get; set; }
        [Column(TypeName = "decimal(18,3)")] public decimal? SrvQty { get; set; }
        [Column(TypeName = "decimal(18,2)")] public decimal? SrvAmount { get; set; }

        [NotMapped]
        public string? RefCode { get; set; }

        [NotMapped]
        public string? Descrip { get; set; }
    }

    // ─── Requests / responses for api/Sync ────────────────────────────────────────

    // POST api/Sync/Terminal — register or update a till
    public class TerminalRegisterRequest
    {
        public int TerminalId { get; set; }

        [Required]
        [MaxLength(10)]
        public string TerminalCode { get; set; }

        [MaxLength(50)]
        public string? TerminalName { get; set; }

        // 1 active, 0 disabled
        public int Status { get; set; } = 1;
    }

    // GET api/Sync/Terminals — back office dashboard / adjustment-screen warning
    public class TerminalStatus
    {
        public int TerminalId { get; set; }
        public string TerminalCode { get; set; } = "";
        public string? TerminalName { get; set; }
        public int Status { get; set; }
        public DateTime? LastSyncAt { get; set; }
        public DateTime? LastItemSyncAt { get; set; }
        public int LastZNo { get; set; }
        // Z reports received but not reconciled (Status 2 or 4)
        public int OpenZCount { get; set; }
        // no upload for a while — sales may be waiting on the till (counts may be off)
        public bool IsStale { get; set; }
    }

    // GET api/Sync/Items — row = z_sp_GetItemsForSync = zf_tt_Item on the till
    public class SyncItem
    {
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Barcode { get; set; }
        public string? Descrip { get; set; }
        public string? Inv_Descrip { get; set; }
        public string? SinhalaDescrip { get; set; }
        public bool OpenPrice { get; set; }
        public decimal? MaxPrice { get; set; }
        public decimal? RetailPrice { get; set; }
        public decimal? WholesalePrice { get; set; }
        public decimal? SpecialPrice { get; set; }
        public bool IsSaleLocked { get; set; }
        public bool NoDiscount { get; set; }
        public decimal? DiscountAmount { get; set; }
        public decimal? DiscountPercent { get; set; }
        public decimal? QtyLevel2 { get; set; }
        public decimal? PriceLevel2 { get; set; }
        public decimal? QtyLevel3 { get; set; }
        public decimal? PriceLevel3 { get; set; }
        public decimal? QtyLevel4 { get; set; }
        public decimal? PriceLevel4 { get; set; }
        public int Status { get; set; }
        public DateTime? UDate { get; set; }
        // z_tb_ItemDet.CostPrice — till profit view and bill discount cap
        public decimal? CostPrice { get; set; }
        // z_tb_Unit.UnitCode — KGS = scale item (the till reads the weight from the scale sticker barcode)
        public string? UnitCode { get; set; }
    }

    // GET api/Sync/PriceLinks — row = z_sp_GetPriceLinksForSync = zf_tt_PriceLink on the till. Status 0 = deleted.
    public class SyncPriceLink
    {
        public int PriceLinkId { get; set; }
        public int ItemId { get; set; }
        public decimal RetailPrice { get; set; }
        public decimal? WholesalePrice { get; set; }
        public string? Remark { get; set; }
        public int Status { get; set; }
        public DateTime? UDate { get; set; }
        // NULL → the till uses the item's CostPrice
        public decimal? CostPrice { get; set; }
    }

    public class SyncStockBalance
    {
        public int ItemId { get; set; }
        public decimal Qty { get; set; }
        public DateTime? UDate { get; set; }
    }

    // Download response: the till stores ServerTime and sends it back as "since" next time
    public class SyncDownload<T>
    {
        public DateTime ServerTime { get; set; }
        public List<T> Rows { get; set; } = new();
    }

    // POST api/Sync/Invoices — from zf_sp_GetUnsyncedInvoices
    public class SyncInvoiceBatch
    {
        public int TerminalId { get; set; }

        [Required]
        public List<SyncInvoice> Invoices { get; set; } = new();
    }

    public class SyncInvoice
    {
        [Required]
        [MaxLength(30)]
        public string InvoiceNo { get; set; }
        public int InvoiceSeq { get; set; }
        public int ZNo { get; set; }
        // 1 sale, 2 refund
        public int InvType { get; set; }
        public DateTime InvDate { get; set; }
        [MaxLength(20)]
        public string? CashierId { get; set; }
        public decimal GrossAmount { get; set; }
        public decimal Discount { get; set; }
        public decimal NetAmount { get; set; }
        // 1 completed, 9 voided
        public int Status { get; set; }
        // 1 retail, 2 wholesale bill. Tills older than wholesale bills don't send it → retail.
        public int PriceType { get; set; } = 1;
        // back dated bill (till db U077): when it was really billed (InvDate = the day picked) and why. Null = normal.
        public DateTime? BackDatedAt { get; set; }
        public string? BackDateReason { get; set; }
        public List<SyncInvoiceItem> Items { get; set; } = new();
        public List<SyncPayment> Payments { get; set; } = new();
    }

    public class SyncInvoiceItem
    {
        public int LineNum { get; set; }
        // 0 = "other item" (not in the item list) — then LineDescrip holds what the cashier typed; no stock
        public int ItemId { get; set; }
        [MaxLength(50)]
        public string? LineDescrip { get; set; }
        // 1 retail, 2 wholesale price on this line. Null (older tills) → the bill's PriceType
        public int? PriceType { get; set; }
        public decimal Qty { get; set; }
        public decimal UnitPrice { get; set; }
        public decimal Discount { get; set; }
        public decimal Amount { get; set; }
        // the cost the till used (its profit view / discount cap). Null = older till or unknown cost.
        public decimal? UnitCost { get; set; }
    }

    public class SyncPayment
    {
        public int LineNum { get; set; }
        // 1 cash, 2 card, 3 credit, 4 voucher, 5 bank transfer, 6 cheque
        public int PayType { get; set; }
        public decimal Amount { get; set; }
        [MaxLength(30)]
        public string? RefNo { get; set; }
        // bank transfer / cheque: the customer picked at the till (U081); null = none, or an older till
        public int? CustomerId { get; set; }
    }

    // One per invoice sent. The till marks BOTH "Inserted" and "Duplicate" as synced.
    public class SyncInvoiceResult
    {
        public string InvoiceNo { get; set; } = "";
        public string Result { get; set; } = "";
    }

    // POST api/Sync/ZReport — from zf_sp_GetZForSubmit
    public class ZReportSubmit
    {
        public int TerminalId { get; set; }
        public int ZNo { get; set; }
        public DateTime BusinessDate { get; set; }
        [MaxLength(20)]
        public string? CashierId { get; set; }
        public DateTime? OpenedAt { get; set; }
        public DateTime? ClosedAt { get; set; }
        public int? FromSeq { get; set; }
        public int? ToSeq { get; set; }
        public int InvoiceCount { get; set; }
        public int LineCount { get; set; }
        public decimal TotalQty { get; set; }
        public decimal SalesAmount { get; set; }
        public decimal RefundAmount { get; set; }
        public decimal NetSales { get; set; }
        public decimal CashAmount { get; set; }
        public decimal CardAmount { get; set; }
        public decimal OtherAmount { get; set; }
        // part of OtherAmount; not sent by tills on the old TillService
        public decimal? BankAmount { get; set; }
        public decimal? ChequeAmount { get; set; }
        // card machine settlement typed at day end (till U045); null = not entered / older TillService
        public decimal? CardSettlement { get; set; }
        // drawer cash counted at day end (till U054); null = not entered / older TillService
        public decimal? CountedCash { get; set; }
        // Cash Management slip (z_tb_CashSettlement, U055) scanned on the day end screen: linked to this Z, its cash
        // to bank goes to the cheque sheet. null = counted cash typed by hand / older TillService
        public int? SettlementId { get; set; }
        public List<ZReportSubmitItem> Items { get; set; } = new();
    }

    public class ZReportSubmitItem
    {
        public int ItemId { get; set; }
        public decimal Qty { get; set; }
        public decimal Amount { get; set; }
    }

    // Result row of z_sp_SubmitZReport / z_sp_ReconcileZReport
    public class ZReportResult
    {
        public int ZId { get; set; }
        public int TerminalId { get; set; }
        public int ZNo { get; set; }
        public DateTime BusinessDate { get; set; }
        // 3 reconciled, 4 mismatch
        public int Status { get; set; }
        public int InvoiceCount { get; set; }
        public int? SrvInvoiceCount { get; set; }
        public int LineCount { get; set; }
        public int? SrvLineCount { get; set; }
        public decimal TotalQty { get; set; }
        public decimal? SrvTotalQty { get; set; }
        public decimal NetSales { get; set; }
        public decimal? SrvNetSales { get; set; }
        public int MissingCount { get; set; }
        public string? MismatchNote { get; set; }
    }

    // Response of POST api/Sync/ZReport
    public class ZReportSubmitResponse
    {
        public ZReportResult Result { get; set; }

        // Status 4 only: invoice numbers the till must resend (zf_sp_GetInvoicesByNo), then submit the Z again
        public List<string> MissingInvoiceNos { get; set; } = new();
    }

    public class ZMissingInvoice
    {
        public int InvoiceSeq { get; set; }
        public string InvoiceNo { get; set; } = "";
    }

    // POST api/Sync/ZReports/Search
    public class ZReportSearchRequest
    {
        public DateTime? FromDate { get; set; }
        public DateTime? ToDate { get; set; }
        public int? TerminalId { get; set; }
        public int? Status { get; set; }
    }
}

namespace ItemApi.Models
{
    // A day's money for the cheque Google sheet (AppDbContext.GetDayTakingsAsync): BankCash = cash to bank of every Z
    // (its Cash Management slip's cash to bank; else counted cash - opening cash; a Z not counted: cash sales + paid in
    // - paid out), Card = card sales.
    // AppDbContext.GetZCashCountsAsync: counted / expected drawer cash of one Z
    public class ZCashCount
    {
        public int ZId { get; set; }
        public decimal? CountedCash { get; set; }
        public decimal ExpectedCash { get; set; }
    }

    public class DayTakings
    {
        public int ZCount { get; set; }
        public int CountedZCount { get; set; }
        // Z's whose cash to bank came from a Cash Management slip (U055)
        public int SlipZCount { get; set; }
        public decimal BankCash { get; set; }
        public decimal Card { get; set; }
    }
}
