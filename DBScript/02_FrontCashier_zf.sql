/* =============================================================================
   02_FrontCashier_zf.sql
   Run on: each CASHIER TILL's local database (e.g. SQL Server Express / LocalDB, db name easyway_front)
   Prefix: zf_ (tables zf_tb_, types zf_tt_, procs zf_sp_)
   Safe to re-run: tables are created only if missing; types and procs are dropped and recreated.

   The till works fully offline:
     - bills from its local copy of items/prices (zf_tb_Item), downloaded from the back office
     - saves invoices locally (Synced = 0), numbered <TerminalCode>-<8 digit seq>, e.g. T01-00000123
     - uploads unsynced invoices whenever the back office is reachable (API: POST api/Sync/Invoices)
     - at day end closes the Z (zf_sp_CloseZ) and submits it (API: POST api/Sync/ZReport)
   The till NEVER changes stock itself and NEVER blocks a sale because of stock.
   See Docs/StockSystem.md for the full flow.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------------
   1. Tables
   --------------------------------------------------------------------------- */

-- One row (Id = 1). Filled once by zf_sp_SetupTerminal when the till is installed.
IF OBJECT_ID('dbo.zf_tb_Config', 'U') IS NULL
CREATE TABLE dbo.zf_tb_Config (
    Id               INT          NOT NULL CONSTRAINT PK_zf_tb_Config PRIMARY KEY CONSTRAINT CK_zf_tb_Config_One CHECK (Id = 1),
    TerminalId       INT          NOT NULL,   -- must match z_tb_Terminal.TerminalId on the back office
    TerminalCode     VARCHAR(10)  NOT NULL,   -- 'T01'
    LocationId       INT          NOT NULL,
    ApiBaseUrl       VARCHAR(200) NULL,       -- e.g. http://backoffice:5000/api/
    LastInvoiceSeq   INT          NOT NULL CONSTRAINT DF_zf_tb_Config_LastInvoiceSeq DEFAULT (0),
    LastItemSyncAt   DATETIME     NULL,       -- SERVER time of the last item download (next "since")
    LastStockSyncAt  DATETIME     NULL,       -- SERVER time of the last stock download
    CDate            DATETIME     NOT NULL CONSTRAINT DF_zf_tb_Config_CDate DEFAULT (GETDATE()),
    LastPriceLinkSyncAt DATETIME  NULL        -- SERVER time of the last price link download
);
GO

-- added after the first release — tills set up before it get the column here
IF COL_LENGTH('dbo.zf_tb_Config', 'LastPriceLinkSyncAt') IS NULL
    ALTER TABLE dbo.zf_tb_Config ADD LastPriceLinkSyncAt DATETIME NULL;
GO

-- Local copy of items + prices (download only — never edited on the till)
IF OBJECT_ID('dbo.zf_tb_Item', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_Item (
        ItemId          INT            NOT NULL CONSTRAINT PK_zf_tb_Item PRIMARY KEY,
        RefCode         NVARCHAR(50)   NULL,
        Barcode         NVARCHAR(50)   NULL,
        Descrip         NVARCHAR(200)  NULL,
        Inv_Descrip     NVARCHAR(50)   NULL,
        SinhalaDescrip  NVARCHAR(200)  NULL,
        OpenPrice       BIT            NOT NULL CONSTRAINT DF_zf_tb_Item_OpenPrice DEFAULT (0),
        MaxPrice        DECIMAL(18,2)  NULL,
        RetailPrice     DECIMAL(18,2)  NULL,
        WholesalePrice  DECIMAL(18,2)  NULL,
        SpecialPrice    DECIMAL(18,2)  NULL,
        IsSaleLocked    BIT            NOT NULL CONSTRAINT DF_zf_tb_Item_IsSaleLocked DEFAULT (0),
        NoDiscount      BIT            NOT NULL CONSTRAINT DF_zf_tb_Item_NoDiscount DEFAULT (0),
        DiscountAmount  DECIMAL(18,2)  NULL,
        DiscountPercent DECIMAL(18,2)  NULL,
        QtyLevel2       DECIMAL(18,3)  NULL,
        PriceLevel2     DECIMAL(18,2)  NULL,
        QtyLevel3       DECIMAL(18,3)  NULL,
        PriceLevel3     DECIMAL(18,2)  NULL,
        QtyLevel4       DECIMAL(18,3)  NULL,
        PriceLevel4     DECIMAL(18,2)  NULL,
        Status          INT            NOT NULL,
        UDate           DATETIME2      NULL   -- datetime2: back office items can carry 0001-01-01
    );
    CREATE INDEX IX_zf_tb_Item_Barcode ON dbo.zf_tb_Item (Barcode);
    CREATE INDEX IX_zf_tb_Item_RefCode ON dbo.zf_tb_Item (RefCode);
END
GO

-- Back-office stock balance copy — display only
IF OBJECT_ID('dbo.zf_tb_StockBalance', 'U') IS NULL
CREATE TABLE dbo.zf_tb_StockBalance (
    ItemId  INT           NOT NULL CONSTRAINT PK_zf_tb_StockBalance PRIMARY KEY,
    Qty     DECIMAL(18,3) NOT NULL,
    UDate   DATETIME      NULL
);
GO

-- Local copy of the item's extra prices (z_tb_ItemPriceLink, download only). Status 0 = deleted on the back office.
IF OBJECT_ID('dbo.zf_tb_ItemPriceLink', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_ItemPriceLink (
        PriceLinkId     INT            NOT NULL CONSTRAINT PK_zf_tb_ItemPriceLink PRIMARY KEY,
        ItemId          INT            NOT NULL,
        RetailPrice     DECIMAL(18,2)  NOT NULL,
        Remark          NVARCHAR(50)   NULL,
        Status          INT            NOT NULL,
        UDate           DATETIME       NULL,
        WholesalePrice  DECIMAL(18,2)  NULL      -- used on wholesale bills; NULL → RetailPrice
    );
    CREATE INDEX IX_zf_tb_ItemPriceLink_Item ON dbo.zf_tb_ItemPriceLink (ItemId, Status);
END
GO

-- added with wholesale bills. Links already on the till have no wholesale price yet → download them all again.
IF COL_LENGTH('dbo.zf_tb_ItemPriceLink', 'WholesalePrice') IS NULL
BEGIN
    ALTER TABLE dbo.zf_tb_ItemPriceLink ADD WholesalePrice DECIMAL(18,2) NULL;
    UPDATE dbo.zf_tb_Config SET LastPriceLinkSyncAt = NULL;
END
GO

IF OBJECT_ID('dbo.zf_tb_Invoice', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_Invoice (
        InvoiceNo    VARCHAR(30)   NOT NULL CONSTRAINT PK_zf_tb_Invoice PRIMARY KEY,   -- T01-00000123
        InvoiceSeq   INT           NOT NULL,
        ZNo          INT           NOT NULL,
        InvType      INT           NOT NULL,   -- 1 sale, 2 refund
        InvDate      DATETIME      NOT NULL,
        CashierId    VARCHAR(20)   NULL,
        GrossAmount  DECIMAL(18,2) NOT NULL,   -- SUM(Qty * UnitPrice)
        Discount     DECIMAL(18,2) NOT NULL,   -- bill-level discount
        NetAmount    DECIMAL(18,2) NOT NULL,   -- SUM(line Amount) - Discount
        Status       INT           NOT NULL,   -- 1 completed, 9 voided (only before upload)
        Synced       BIT           NOT NULL CONSTRAINT DF_zf_tb_Invoice_Synced DEFAULT (0),
        SyncedAt     DATETIME      NULL,
        PriceType    INT           NOT NULL CONSTRAINT DF_zf_tb_Invoice_PriceType DEFAULT (1),   -- 1 retail, 2 = has wholesale line(s); each line has its own
        CONSTRAINT UQ_zf_tb_Invoice_Seq UNIQUE (InvoiceSeq)
    );
    CREATE INDEX IX_zf_tb_Invoice_Unsynced ON dbo.zf_tb_Invoice (Synced, InvoiceSeq);
    CREATE INDEX IX_zf_tb_Invoice_Z        ON dbo.zf_tb_Invoice (ZNo);
END
GO

IF COL_LENGTH('dbo.zf_tb_Invoice', 'PriceType') IS NULL
    ALTER TABLE dbo.zf_tb_Invoice ADD PriceType INT NOT NULL CONSTRAINT DF_zf_tb_Invoice_PriceType DEFAULT (1);
GO

IF OBJECT_ID('dbo.zf_tb_InvoiceItem', 'U') IS NULL
CREATE TABLE dbo.zf_tb_InvoiceItem (
    InvoiceNo  VARCHAR(30)   NOT NULL,
    LineNum    INT           NOT NULL,
    ItemId     INT           NOT NULL,
    Qty        DECIMAL(18,3) NOT NULL,   -- positive; InvType gives direction
    UnitPrice  DECIMAL(18,2) NOT NULL,   -- price actually charged
    Discount   DECIMAL(18,2) NOT NULL,   -- line discount
    Amount     DECIMAL(18,2) NOT NULL,   -- Qty * UnitPrice - Discount
    LineDescrip NVARCHAR(50) NULL,       -- "other item" (ItemId 0, not in the item list): what the cashier typed
    PriceType  INT           NOT NULL CONSTRAINT DF_zf_tb_InvoiceItem_PriceType DEFAULT (1),   -- 1 retail, 2 wholesale price on this line
    CONSTRAINT PK_zf_tb_InvoiceItem PRIMARY KEY (InvoiceNo, LineNum)
);
GO

-- added with "other item" lines — tills set up before get the column here
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'LineDescrip') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD LineDescrip NVARCHAR(50) NULL;
GO

-- added with per-line wholesale (a retail bill can have wholesale lines and the other way round)
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'PriceType') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD PriceType INT NOT NULL CONSTRAINT DF_zf_tb_InvoiceItem_PriceType DEFAULT (1);
GO

IF OBJECT_ID('dbo.zf_tb_InvoicePayment', 'U') IS NULL
CREATE TABLE dbo.zf_tb_InvoicePayment (
    InvoiceNo  VARCHAR(30)   NOT NULL,
    LineNum    INT           NOT NULL,
    PayType    INT           NOT NULL,   -- 1 cash, 2 card, 3 credit, 4 voucher, 5 bank transfer, 6 cheque
    Amount     DECIMAL(18,2) NOT NULL,   -- amount applied to the bill (cash tendered minus change)
    RefNo      VARCHAR(30)   NULL,
    CONSTRAINT PK_zf_tb_InvoicePayment PRIMARY KEY (InvoiceNo, LineNum)
);
GO

-- Suspended (parked) bills: a bill the cashier puts aside before payment and recalls later — any time,
-- also after a restart or a day end. Not an invoice: no number, no Z, never uploaded, no stock.
-- Status 1 suspended, 2 recalled (back on the billing screen), 9 cancelled. Rows are kept for audit.
IF OBJECT_ID('dbo.zf_tb_SuspendedBill', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_SuspendedBill (
        SuspendId    INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_SuspendedBill PRIMARY KEY,   -- shown as #12
        Label        NVARCHAR(50)  NULL,       -- what the cashier typed, e.g. customer name
        InvType      INT           NOT NULL,   -- 1 sale, 2 refund
        PriceType    INT           NOT NULL,   -- the page's default mode for new lines (1 retail, 2 wholesale)
        CashierId    VARCHAR(20)   NULL,
        Discount     DECIMAL(18,2) NOT NULL,   -- bill-level discount
        LineCount    INT           NOT NULL,
        NetAmount    DECIMAL(18,2) NOT NULL,   -- SUM(line Amount) - Discount, at the prices when suspended
        SuspendedAt  DATETIME      NOT NULL,
        Status       INT           NOT NULL,
        ClosedAt     DATETIME      NULL,       -- recalled / cancelled at
        ClosedBy     VARCHAR(20)   NULL
    );
    CREATE INDEX IX_zf_tb_SuspendedBill_Status ON dbo.zf_tb_SuspendedBill (Status, SuspendId);
END
GO

IF OBJECT_ID('dbo.zf_tb_SuspendedBillItem', 'U') IS NULL
CREATE TABLE dbo.zf_tb_SuspendedBillItem (
    SuspendId   INT           NOT NULL,
    LineNum     INT           NOT NULL,
    ItemId      INT           NOT NULL,   -- 0 = other item
    PriceLinkId INT           NULL,       -- the price link the cashier picked, NULL = normal / quantity price
    PriceType   INT           NOT NULL,   -- 1 retail, 2 wholesale
    Qty         DECIMAL(18,3) NOT NULL,
    UnitPrice   DECIMAL(18,2) NOT NULL,   -- price when suspended (the page re-prices real items on recall)
    Discount    DECIMAL(18,2) NOT NULL,
    Amount      DECIMAL(18,2) NOT NULL,
    LineDescrip NVARCHAR(50)  NULL,       -- other item only
    CONSTRAINT PK_zf_tb_SuspendedBillItem PRIMARY KEY (SuspendId, LineNum)
);
GO

-- One Z per cashier shift/day. Status 0 open, 1 closed, 2 submitted, 3 reconciled, 4 mismatch
IF OBJECT_ID('dbo.zf_tb_ZReport', 'U') IS NULL
CREATE TABLE dbo.zf_tb_ZReport (
    ZNo           INT           NOT NULL CONSTRAINT PK_zf_tb_ZReport PRIMARY KEY,
    BusinessDate  DATE          NOT NULL,
    CashierId     VARCHAR(20)   NULL,
    OpenedAt      DATETIME      NOT NULL,
    ClosedAt      DATETIME      NULL,
    FromSeq       INT           NULL,
    ToSeq         INT           NULL,
    InvoiceCount  INT           NULL,
    LineCount     INT           NULL,
    TotalQty      DECIMAL(18,3) NULL,
    SalesAmount   DECIMAL(18,2) NULL,
    RefundAmount  DECIMAL(18,2) NULL,
    NetSales      DECIMAL(18,2) NULL,
    CashAmount    DECIMAL(18,2) NULL,
    CardAmount    DECIMAL(18,2) NULL,
    OtherAmount   DECIMAL(18,2) NULL,
    Status        INT           NOT NULL,
    ServerNote    VARCHAR(500)  NULL,   -- z_tb_ZReport.MismatchNote from the back office
    SubmittedAt   DATETIME      NULL
);
GO

IF OBJECT_ID('dbo.zf_tb_ZReportItem', 'U') IS NULL
CREATE TABLE dbo.zf_tb_ZReportItem (
    ZNo     INT           NOT NULL,
    ItemId  INT           NOT NULL,
    Qty     DECIMAL(18,3) NOT NULL,   -- sold - refunded
    Amount  DECIMAL(18,2) NOT NULL,
    CONSTRAINT PK_zf_tb_ZReportItem PRIMARY KEY (ZNo, ItemId)
);
GO

-- Added with printed receipts, profit view, bill discount % and the cash drawer (2026-10-06).
-- Cost prices: items and price links already on the till have none yet → download them all again.
IF COL_LENGTH('dbo.zf_tb_Item', 'CostPrice') IS NULL
BEGIN
    ALTER TABLE dbo.zf_tb_Item ADD CostPrice DECIMAL(18,2) NULL;   -- z_tb_ItemDet.CostPrice; never shown without the supervisor PIN
    UPDATE dbo.zf_tb_Config SET LastItemSyncAt = NULL;
END
GO
IF COL_LENGTH('dbo.zf_tb_ItemPriceLink', 'CostPrice') IS NULL
BEGIN
    ALTER TABLE dbo.zf_tb_ItemPriceLink ADD CostPrice DECIMAL(18,2) NULL;   -- NULL → the item's CostPrice
    UPDATE dbo.zf_tb_Config SET LastPriceLinkSyncAt = NULL;
END
GO
IF COL_LENGTH('dbo.zf_tb_Invoice', 'DiscountPercent') IS NULL
    ALTER TABLE dbo.zf_tb_Invoice ADD DiscountPercent DECIMAL(5,2) NULL;   -- bill discount given as %, for the receipt
GO
-- added with scale sticker barcodes. Items already on the till have no unit yet → download them all again.
IF COL_LENGTH('dbo.zf_tb_Item', 'UnitCode') IS NULL
BEGIN
    ALTER TABLE dbo.zf_tb_Item ADD UnitCode VARCHAR(5) NULL;               -- z_tb_Unit.UnitCode; KGS = scale item
    UPDATE dbo.zf_tb_Config SET LastItemSyncAt = NULL;
END
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_Invoice_Date' AND object_id = OBJECT_ID('dbo.zf_tb_Invoice'))
    CREATE INDEX IX_zf_tb_Invoice_Date ON dbo.zf_tb_Invoice (InvDate);   -- reprint: bills of a day
GO
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'PriceLinkId') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD PriceLinkId INT NULL;            -- the price link the cashier picked
GO
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'UnitCost') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD UnitCost DECIMAL(18,2) NULL;     -- cost when sold (zf_fn_BillLineCost), NULL = unknown
GO
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'MktPrice') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD MktPrice DECIMAL(18,2) NULL;     -- item MaxPrice (MRP) when sold, printed as MktPrice
GO
IF COL_LENGTH('dbo.zf_tb_InvoicePayment', 'Tendered') IS NULL
    ALTER TABLE dbo.zf_tb_InvoicePayment ADD Tendered DECIMAL(18,2) NULL;  -- cash handed over (Amount + change), for the receipt
GO
IF COL_LENGTH('dbo.zf_tb_InvoicePayment', 'CustomerId') IS NULL
    ALTER TABLE dbo.zf_tb_InvoicePayment ADD CustomerId INT NULL;          -- back office customer, bank transfer / cheque (U081)
GO
IF COL_LENGTH('dbo.zf_tb_SuspendedBill', 'DiscountPercent') IS NULL
    ALTER TABLE dbo.zf_tb_SuspendedBill ADD DiscountPercent DECIMAL(5,2) NULL;
GO

-- Every time the cash drawer is opened: Kind 1 = after a bill paid (partly) in cash, 2 = No Sale (supervisor PIN),
-- 3 = opening cash, 4 = paid in, 5 = paid out (zf_tb_CashMovement).
IF OBJECT_ID('dbo.zf_tb_DrawerLog', 'U') IS NULL
CREATE TABLE dbo.zf_tb_DrawerLog (
    DrawerLogId  INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_DrawerLog PRIMARY KEY,
    OpenedAt     DATETIME      NOT NULL CONSTRAINT DF_zf_tb_DrawerLog_OpenedAt DEFAULT (GETDATE()),
    Kind         INT           NOT NULL,
    InvoiceNo    VARCHAR(30)   NULL,
    CashierId    VARCHAR(20)   NULL,
    Reason       NVARCHAR(100) NULL,
    Opened       BIT           NOT NULL   -- 0 = the printer did not take the command (offline, no paper …)
);
GO
-- sent to the back office (2026-10-25, zf_sp_GetUnsyncedDrawerLog → POST api/Sync/TillLog)
IF COL_LENGTH('dbo.zf_tb_DrawerLog', 'Synced') IS NULL
    ALTER TABLE dbo.zf_tb_DrawerLog ADD Synced   BIT      NOT NULL CONSTRAINT DF_zf_tb_DrawerLog_Synced DEFAULT (0),
                                        SyncedAt DATETIME NULL;
GO

-- Lines taken off a bill before it was paid (2026-10-25, back office Voids & No Sale report). Kind 1 void line,
-- 2 void bill (every line, same GroupNo), 3 qty made smaller (Qty = what was taken off). ZNo = the open Z at that
-- time (NULL = none open yet). Rows are never changed; sent up by zf_sp_GetUnsyncedVoidLog → POST api/Sync/TillLog.
IF OBJECT_ID('dbo.zf_tb_VoidLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_VoidLog (
        VoidId     INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_VoidLog PRIMARY KEY,
        GroupNo    INT           NOT NULL,   -- VoidId of the first line of the same void
        LoggedAt   DATETIME      NOT NULL CONSTRAINT DF_zf_tb_VoidLog_LoggedAt DEFAULT (GETDATE()),
        Kind       INT           NOT NULL,
        ZNo        INT           NULL,
        CashierId  VARCHAR(20)   NULL,
        Refund     BIT           NOT NULL CONSTRAINT DF_zf_tb_VoidLog_Refund DEFAULT (0),   -- a line of a refund bill
        ItemId     INT           NOT NULL,   -- 0 = other item
        Descrip    NVARCHAR(100) NULL,
        Qty        DECIMAL(18,3) NOT NULL,
        UnitPrice  DECIMAL(18,2) NOT NULL,
        Amount     DECIMAL(18,2) NOT NULL,
        Synced     BIT           NOT NULL CONSTRAINT DF_zf_tb_VoidLog_Synced DEFAULT (0),
        SyncedAt   DATETIME      NULL
    );
    CREATE INDEX IX_zf_tb_VoidLog_Synced ON dbo.zf_tb_VoidLog (Synced, VoidId);
END
GO

-- Bill recovery after a power cut (2026-10-26, back office Day reports > Abandoned bills).
-- The bill on the billing screen, saved by the page as it changes (one row per bill, DraftKey made by the page).
-- Status 0 open (on the screen - or left there by a power cut / crash / closed browser), 1 paid, 2 suspended,
-- 3 cleared (void bill / every line taken off), 8 thrown away after a restart. A closed row loses its lines and is
-- deleted after 7 days; until then a save that arrives late can't open it again. SaveSeq: an older save is ignored.
IF OBJECT_ID(N'dbo.zf_tb_DraftBill', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_DraftBill (
        DraftKey         UNIQUEIDENTIFIER NOT NULL CONSTRAINT PK_zf_tb_DraftBill PRIMARY KEY,
        SaveSeq          INT           NOT NULL,
        Status           INT           NOT NULL,
        CashierId        VARCHAR(20)   NULL,
        InvType          INT           NOT NULL,   -- 1 sale, 2 refund
        PriceType        INT           NOT NULL,   -- the page's default for new lines (1 retail, 2 wholesale)
        Discount         DECIMAL(18,2) NOT NULL,   -- bill discount
        DiscountPercent  DECIMAL(5,2)  NULL,
        LineCount        INT           NOT NULL,
        NetAmount        DECIMAL(18,2) NOT NULL,   -- SUM(line Amount) - Discount
        PageState        NVARCHAR(MAX) NULL,       -- the page's own extras (an exchange held for the bill), JSON
        StartedAt        DATETIME      NOT NULL,
        SavedAt          DATETIME      NOT NULL,
        ClosedAt         DATETIME      NULL,
        InvoiceNo        VARCHAR(30)   NULL,       -- Status 1
        SuspendId        INT           NULL,       -- Status 2
        Recovered        INT           NOT NULL CONSTRAINT DF_zf_tb_DraftBill_Recovered DEFAULT (0)   -- taken back after a restart
    );
    CREATE INDEX IX_zf_tb_DraftBill_Status ON dbo.zf_tb_DraftBill (Status, SavedAt);
END
GO
IF OBJECT_ID(N'dbo.zf_tb_DraftBillItem', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_DraftBillItem (
        DraftKey    UNIQUEIDENTIFIER NOT NULL,
        LineNum     INT           NOT NULL,
        ItemId      INT           NOT NULL,   -- 0 = other item
        PriceLinkId INT           NULL,
        PriceType   INT           NOT NULL,   -- 1 retail, 2 wholesale
        Qty         DECIMAL(18,3) NOT NULL,
        UnitPrice   DECIMAL(18,2) NOT NULL,
        Discount    DECIMAL(18,2) NOT NULL,
        Amount      DECIMAL(18,2) NOT NULL,
        LineDescrip NVARCHAR(50)  NULL,       -- other item only
        Name        NVARCHAR(100) NULL,       -- as on the screen (the abandoned bills report keeps it)
        CONSTRAINT PK_zf_tb_DraftBillItem PRIMARY KEY (DraftKey, LineNum)
    );
END
GO
-- A bill found open after a restart: what was on it at that moment (LineCount / NetAmount / the lines), taken back
-- (Outcome 1) or thrown away (Outcome 2, supervisor PIN, Reason), and how the bill ended: FinalStatus as
-- zf_tb_DraftBill.Status (NULL = still open). ZNo = the open Z when it was found. A row whose FinalStatus changes
-- is set back to Synced 0 and goes to the back office again.
IF OBJECT_ID(N'dbo.zf_tb_AbandonedBill', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_AbandonedBill (
        AbandonId    INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_AbandonedBill PRIMARY KEY,
        DraftKey     UNIQUEIDENTIFIER NOT NULL,
        ZNo          INT           NULL,
        CashierId    VARCHAR(20)   NULL,       -- who was billing
        InvType      INT           NOT NULL,
        LineCount    INT           NOT NULL,
        NetAmount    DECIMAL(18,2) NOT NULL,
        StartedAt    DATETIME      NOT NULL,   -- first line of the bill
        LastSavedAt  DATETIME      NOT NULL,   -- last change saved before it stopped
        FoundAt      DATETIME      NOT NULL,
        FoundBy      VARCHAR(20)   NULL,       -- cashier signed in when it was found
        Outcome      INT           NOT NULL,   -- 1 taken back, 2 thrown away
        Reason       NVARCHAR(100) NULL,
        FinalStatus  INT           NULL,       -- 1 paid, 2 suspended, 3 cleared, 8 thrown away
        FinalAt      DATETIME      NULL,
        InvoiceNo    VARCHAR(30)   NULL,
        SuspendId    INT           NULL,
        Synced       BIT           NOT NULL CONSTRAINT DF_zf_tb_AbandonedBill_Synced DEFAULT (0),
        SyncedAt     DATETIME      NULL
    );
    CREATE INDEX IX_zf_tb_AbandonedBill_Synced ON dbo.zf_tb_AbandonedBill (Synced, AbandonId);
    CREATE INDEX IX_zf_tb_AbandonedBill_Draft ON dbo.zf_tb_AbandonedBill (DraftKey);
END
GO
IF OBJECT_ID(N'dbo.zf_tb_AbandonedBillItem', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_AbandonedBillItem (
        AbandonId  INT           NOT NULL,
        LineNum    INT           NOT NULL,
        ItemId     INT           NOT NULL,   -- 0 = other item
        Descrip    NVARCHAR(100) NULL,
        Qty        DECIMAL(18,3) NOT NULL,
        UnitPrice  DECIMAL(18,2) NOT NULL,
        Discount   DECIMAL(18,2) NOT NULL,
        Amount     DECIMAL(18,2) NOT NULL,
        CONSTRAINT PK_zf_tb_AbandonedBillItem PRIMARY KEY (AbandonId, LineNum)
    );
END
GO

-- Cash put into / taken out of the drawer without a sale, per Z (shift). Added 2026-10-06.
--   Kind 1 opening cash (the float given to the till before it opens; one per Z),
--        2 paid in (money added), 3 paid out (money removed, e.g. paying a supplier — reason required).
--   Status 1 active, 9 replaced (opening cash typed again before the first bill of the Z). Rows are never deleted.
-- The Z's expected cash = opening + cash sales − cash refunds + paid in − paid out. Closing the Z ends its float:
-- the next Z starts with no opening cash until one is entered.
IF OBJECT_ID('dbo.zf_tb_CashMovement', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.zf_tb_CashMovement (
        MoveId     INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_CashMovement PRIMARY KEY,
        ZNo        INT           NOT NULL,
        Kind       INT           NOT NULL,
        Amount     DECIMAL(18,2) NOT NULL,   -- always > 0; Kind gives the direction
        Reason     NVARCHAR(100) NULL,
        CashierId  VARCHAR(20)   NULL,
        CreatedAt  DATETIME      NOT NULL CONSTRAINT DF_zf_tb_CashMovement_CreatedAt DEFAULT (GETDATE()),
        Status     INT           NOT NULL CONSTRAINT DF_zf_tb_CashMovement_Status DEFAULT (1)
    );
    CREATE INDEX IX_zf_tb_CashMovement_Z ON dbo.zf_tb_CashMovement (ZNo, Status);
END
GO
-- sent to the back office (2026-10-25, zf_sp_GetUnsyncedCashMovements → POST api/Sync/CashMovements). A row whose
-- Status changes (opening cash replaced) is set back to 0 and goes again.
IF COL_LENGTH('dbo.zf_tb_CashMovement', 'Synced') IS NULL
    ALTER TABLE dbo.zf_tb_CashMovement ADD Synced   BIT      NOT NULL CONSTRAINT DF_zf_tb_CashMovement_Synced DEFAULT (0),
                                           SyncedAt DATETIME NULL;
GO

-- Z cash totals (filled by zf_sp_CloseZ)
IF COL_LENGTH('dbo.zf_tb_ZReport', 'OpeningCash') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD OpeningCash  DECIMAL(18,2) NULL,
                                      PaidIn       DECIMAL(18,2) NULL,
                                      PaidOut      DECIMAL(18,2) NULL,
                                      ExpectedCash DECIMAL(18,2) NULL;   -- opening + CashAmount + paid in − paid out
GO

-- Bank transfer (PayType 5) and cheque (PayType 6) as their own Z totals (2026-10-12, filled by zf_sp_CloseZ).
-- Both are PART OF OtherAmount (= everything that is not cash or card), which keeps its meaning.
-- NULL = Z closed before this change (not split).
IF COL_LENGTH('dbo.zf_tb_ZReport', 'BankAmount') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD BankAmount   DECIMAL(18,2) NULL,
                                      ChequeAmount DECIMAL(18,2) NULL;
GO

-- Refund against the original bill (2026-10-13, zf_sp_SaveBillRefund): the refund bill points at the bill and the
-- line it gives back, so the till can add up what was already refunded. NULL = a refund without a bill / a sale.
IF COL_LENGTH('dbo.zf_tb_Invoice', 'RefInvoiceNo') IS NULL
    ALTER TABLE dbo.zf_tb_Invoice ADD RefInvoiceNo VARCHAR(30) NULL;       -- refund bills: the sale bill refunded
GO
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'RefLineNum') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD RefLineNum INT NULL;             -- LineNum on that sale bill
GO

-- Back dated bill (2026-11-27, U077): a sale made earlier but billed now - InvDate is the day picked (with the time it was
-- made now), the bill stays in the open Z (its cash is in today's drawer). Needs the supervisor PIN, a reason, and the
-- back office setting Till.BackDateDays (0 = off). NULL = a normal bill.
IF COL_LENGTH('dbo.zf_tb_Invoice', 'BackDatedAt') IS NULL
    ALTER TABLE dbo.zf_tb_Invoice ADD BackDatedAt DATETIME NULL;           -- when it was really made (InvDate = the day picked)
GO
IF COL_LENGTH('dbo.zf_tb_Invoice', 'BackDateReason') IS NULL
    ALTER TABLE dbo.zf_tb_Invoice ADD BackDateReason NVARCHAR(100) NULL;
GO
-- Exchange (2026-10-26): a SALE bill can carry items brought back from an earlier bill of this till as minus lines
-- (Qty < 0, RefLineNum = the line given back, zf_tb_Invoice.RefInvoiceNo = that bill). The minus line's Discount
-- holds its own discount AND its share of the old bill's discount; RefBillDiscount = that share (so the till can
-- add up what was already given back). NULL on every other line.
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'RefBillDiscount') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD RefBillDiscount DECIMAL(18,2) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_Invoice_Ref' AND object_id = OBJECT_ID('dbo.zf_tb_Invoice'))
    CREATE INDEX IX_zf_tb_Invoice_Ref ON dbo.zf_tb_Invoice (RefInvoiceNo);
GO

-- Discounts given in the Z (2026-10-21, filled by zf_sp_CloseZ; zf_sp_GetXReport works them out the same way).
-- Sales bills only (not voided): ItemDiscount = SUM(line Discount), BillDiscount = SUM(bill Discount).
-- SalesAmount is already after both; SalesAmount + ItemDiscount + BillDiscount = sales before discounts.
-- NULL = Z closed before this change. Not sent to the back office (zf_sp_GetZForSubmit lists its columns).
IF COL_LENGTH('dbo.zf_tb_ZReport', 'ItemDiscount') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD ItemDiscount DECIMAL(18,2) NULL,
                                      BillDiscount DECIMAL(18,2) NULL;
GO

-- Card machine settlement (2026-11-03, U045): the total the card machine printed at its settlement, typed on the day
-- end screen (zf_sp_CloseZ @CardSettlement). Compared with CardAmount on the Z slip; sent to the back office.
-- NULL = not entered.
IF COL_LENGTH('dbo.zf_tb_ZReport', 'CardSettlement') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD CardSettlement DECIMAL(18,2) NULL;
-- counted cash at day end (U054)
IF COL_LENGTH('dbo.zf_tb_ZReport', 'CountedCash') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD CountedCash DECIMAL(18,2) NULL;
-- back office cash slip scanned at day end (U055): its counted cash; the back office links it to the Z
IF COL_LENGTH('dbo.zf_tb_ZReport', 'SettlementId') IS NULL
    ALTER TABLE dbo.zf_tb_ZReport ADD SettlementId INT NULL;
GO

-- Settings (2026-10-27, Docs/StockSystem.md 6.28): a copy of the back office z_tb_Setting / z_tb_UserSetting, the
-- whole list replaced on every download (zf_sp_SaveSettings). zf_tb_Setting.Value = the general value (its default
-- when none is set); zf_tb_UserSetting = a user's own value, used instead of the general one (zf_sp_GetSettings).
IF OBJECT_ID('dbo.zf_tb_Setting', 'U') IS NULL
CREATE TABLE dbo.zf_tb_Setting (
    SettingKey VARCHAR(50)   NOT NULL CONSTRAINT PK_zf_tb_Setting PRIMARY KEY,
    Value      NVARCHAR(200) NULL,
    SyncedAt   DATETIME      NOT NULL CONSTRAINT DF_zf_tb_Setting_SyncedAt DEFAULT (GETDATE())
);
GO
IF OBJECT_ID('dbo.zf_tb_UserSetting', 'U') IS NULL
CREATE TABLE dbo.zf_tb_UserSetting (
    LoginName  VARCHAR(50)   NOT NULL,
    SettingKey VARCHAR(50)   NOT NULL,
    Value      NVARCHAR(200) NOT NULL,
    CONSTRAINT PK_zf_tb_UserSetting PRIMARY KEY (LoginName, SettingKey)
);
GO
-- Sale lines (2026-10-27): 1 = the bill discount was taken off this line, 0 = it was not (NoDiscount item, or an item
-- discount while Till.BillDiscSkipItemDisc is on). A refund / exchange gives back the bill discount of the 1 lines
-- only. NULL = saved before this change (counts as 1) or a minus line.
IF COL_LENGTH('dbo.zf_tb_InvoiceItem', 'InDiscBase') IS NULL
    ALTER TABLE dbo.zf_tb_InvoiceItem ADD InDiscBase BIT NULL;
GO

/* ---------------------------------------------------------------------------
   2. Drop procs, then types
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.zf_sp_SetupTerminal', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_SetupTerminal;
IF OBJECT_ID('dbo.zf_sp_OpenZ', 'P')                IS NOT NULL DROP PROCEDURE dbo.zf_sp_OpenZ;
IF OBJECT_ID('dbo.zf_sp_SaveInvoice', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveInvoice;
IF OBJECT_ID('dbo.zf_sp_VoidInvoice', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_VoidInvoice;
IF OBJECT_ID('dbo.zf_sp_SuspendBill', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_SuspendBill;
IF OBJECT_ID('dbo.zf_sp_GetSuspendedBills', 'P')    IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSuspendedBills;
IF OBJECT_ID('dbo.zf_sp_RecallSuspendedBill', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_RecallSuspendedBill;
IF OBJECT_ID('dbo.zf_sp_GetSuspendedBill', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSuspendedBill;
IF OBJECT_ID('dbo.zf_sp_CancelSuspendedBill', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_CancelSuspendedBill;
IF OBJECT_ID('dbo.zf_sp_FindItem', 'P')             IS NOT NULL DROP PROCEDURE dbo.zf_sp_FindItem;
IF OBJECT_ID('dbo.zf_sp_SearchItems', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_SearchItems;
IF OBJECT_ID('dbo.zf_sp_GetUnsyncedInvoices', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedInvoices;
IF OBJECT_ID('dbo.zf_sp_GetInvoicesByNo', 'P')      IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetInvoicesByNo;
IF OBJECT_ID('dbo.zf_sp_MarkInvoicesSynced', 'P')   IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkInvoicesSynced;
IF OBJECT_ID('dbo.zf_sp_CloseZ', 'P')               IS NOT NULL DROP PROCEDURE dbo.zf_sp_CloseZ;
IF OBJECT_ID('dbo.zf_sp_GetZForSubmit', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetZForSubmit;
IF OBJECT_ID('dbo.zf_sp_SetZStatus', 'P')           IS NOT NULL DROP PROCEDURE dbo.zf_sp_SetZStatus;
IF OBJECT_ID('dbo.zf_sp_UpsertItems', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_UpsertItems;
IF OBJECT_ID('dbo.zf_sp_UpsertStockBalance', 'P')   IS NOT NULL DROP PROCEDURE dbo.zf_sp_UpsertStockBalance;
IF OBJECT_ID('dbo.zf_sp_UpsertPriceLinks', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_UpsertPriceLinks;
IF OBJECT_ID('dbo.zf_sp_GetBillProfit', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetBillProfit;
IF OBJECT_ID('dbo.zf_sp_GetInvoicesByDate', 'P')    IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetInvoicesByDate;
IF OBJECT_ID('dbo.zf_sp_GetInvoiceForPrint', 'P')   IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetInvoiceForPrint;
IF OBJECT_ID('dbo.zf_sp_LogDrawer', 'P')            IS NOT NULL DROP PROCEDURE dbo.zf_sp_LogDrawer;
IF OBJECT_ID('dbo.zf_sp_AddCashMovement', 'P')      IS NOT NULL DROP PROCEDURE dbo.zf_sp_AddCashMovement;
IF OBJECT_ID('dbo.zf_sp_GetCashSummary', 'P')       IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetCashSummary;
IF OBJECT_ID('dbo.zf_sp_GetUnsyncedCashMovements', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedCashMovements;
IF OBJECT_ID('dbo.zf_sp_MarkCashMovementsSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkCashMovementsSynced;
IF OBJECT_ID('dbo.zf_sp_LogVoid', 'P')              IS NOT NULL DROP PROCEDURE dbo.zf_sp_LogVoid;
IF OBJECT_ID('dbo.zf_sp_GetUnsyncedVoidLog', 'P')   IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedVoidLog;
IF OBJECT_ID('dbo.zf_sp_MarkVoidLogSynced', 'P')    IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkVoidLogSynced;
IF OBJECT_ID('dbo.zf_sp_GetUnsyncedDrawerLog', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedDrawerLog;
IF OBJECT_ID('dbo.zf_sp_MarkDrawerLogSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkDrawerLogSynced;
IF OBJECT_ID('dbo.zf_sp_SaveDraftBill', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveDraftBill;
IF OBJECT_ID('dbo.zf_sp_CloseDraftBill', 'P')       IS NOT NULL DROP PROCEDURE dbo.zf_sp_CloseDraftBill;
IF OBJECT_ID('dbo.zf_sp_GetOpenDraftBills', 'P')    IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetOpenDraftBills;
IF OBJECT_ID('dbo.zf_sp_LogAbandonedBill', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_LogAbandonedBill;
IF OBJECT_ID('dbo.zf_sp_RecoverDraftBill', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_RecoverDraftBill;
IF OBJECT_ID('dbo.zf_sp_DiscardDraftBill', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_DiscardDraftBill;
IF OBJECT_ID('dbo.zf_sp_GetUnsyncedAbandonedBills', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedAbandonedBills;
IF OBJECT_ID('dbo.zf_sp_MarkAbandonedBillsSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkAbandonedBillsSynced;
IF OBJECT_ID('dbo.zf_sp_GetXReport', 'P')           IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetXReport;
IF OBJECT_ID('dbo.zf_sp_GetInvoiceForRefund', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetInvoiceForRefund;
IF OBJECT_ID('dbo.zf_sp_SaveBillRefund', 'P')       IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveBillRefund;
IF OBJECT_ID('dbo.zf_fn_BillLineCost', 'IF')        IS NOT NULL DROP FUNCTION dbo.zf_fn_BillLineCost;
IF OBJECT_ID('dbo.zf_fn_RefundDone', 'IF')          IS NOT NULL DROP FUNCTION dbo.zf_fn_RefundDone;
IF OBJECT_ID('dbo.zf_fn_RefundBillDiscountBack', 'IF') IS NOT NULL DROP FUNCTION dbo.zf_fn_RefundBillDiscountBack;
IF OBJECT_ID('dbo.zf_fn_UnitDiscount', 'FN')        IS NOT NULL DROP FUNCTION dbo.zf_fn_UnitDiscount;
GO
IF TYPE_ID('dbo.zf_tt_RefundLine')     IS NOT NULL DROP TYPE dbo.zf_tt_RefundLine;
IF TYPE_ID('dbo.zf_tt_InvoiceItem')    IS NOT NULL DROP TYPE dbo.zf_tt_InvoiceItem;
IF TYPE_ID('dbo.zf_tt_InvoicePayment') IS NOT NULL DROP TYPE dbo.zf_tt_InvoicePayment;
IF TYPE_ID('dbo.zf_tt_InvoiceNo')      IS NOT NULL DROP TYPE dbo.zf_tt_InvoiceNo;
IF TYPE_ID('dbo.zf_tt_SuspendedItem')  IS NOT NULL DROP TYPE dbo.zf_tt_SuspendedItem;
IF TYPE_ID('dbo.zf_tt_Item')           IS NOT NULL DROP TYPE dbo.zf_tt_Item;
IF TYPE_ID('dbo.zf_tt_StockBalance')   IS NOT NULL DROP TYPE dbo.zf_tt_StockBalance;
IF TYPE_ID('dbo.zf_tt_PriceLink')      IS NOT NULL DROP TYPE dbo.zf_tt_PriceLink;
IF TYPE_ID('dbo.zf_tt_CashMoveSent')   IS NOT NULL DROP TYPE dbo.zf_tt_CashMoveSent;
IF TYPE_ID('dbo.zf_tt_VoidLine')       IS NOT NULL DROP TYPE dbo.zf_tt_VoidLine;
IF TYPE_ID('dbo.zf_tt_LogId')          IS NOT NULL DROP TYPE dbo.zf_tt_LogId;
IF TYPE_ID('dbo.zf_tt_DraftItem')      IS NOT NULL DROP TYPE dbo.zf_tt_DraftItem;
IF TYPE_ID('dbo.zf_tt_AbandonSent')    IS NOT NULL DROP TYPE dbo.zf_tt_AbandonSent;
GO

/* ---------------------------------------------------------------------------
   3. Table types
   --------------------------------------------------------------------------- */
CREATE TYPE dbo.zf_tt_InvoiceItem AS TABLE (
    LineNum    INT           NOT NULL PRIMARY KEY,
    ItemId     INT           NOT NULL,
    Qty        DECIMAL(18,3) NOT NULL,
    UnitPrice  DECIMAL(18,2) NOT NULL,
    Discount   DECIMAL(18,2) NOT NULL,
    Amount     DECIMAL(18,2) NOT NULL,
    LineDescrip NVARCHAR(50) NULL,      -- only for ItemId 0 ("other item")
    PriceType  INT           NULL,       -- 1 retail, 2 wholesale; NULL → the bill's @PriceType
    PriceLinkId INT          NULL        -- the price link the cashier picked (its cost is used for profit)
);
GO
CREATE TYPE dbo.zf_tt_InvoicePayment AS TABLE (
    LineNum  INT           NOT NULL PRIMARY KEY,
    PayType  INT           NOT NULL,
    Amount   DECIMAL(18,2) NOT NULL,
    RefNo    VARCHAR(30)   NULL,
    Tendered DECIMAL(18,2) NULL         -- cash handed over (>= Amount); only for the receipt
);
GO
CREATE TYPE dbo.zf_tt_InvoiceNo AS TABLE (
    InvoiceNo VARCHAR(30) NOT NULL PRIMARY KEY
);
GO
-- cash movements the back office answered for, with the Status that was sent (zf_sp_MarkCashMovementsSynced)
CREATE TYPE dbo.zf_tt_CashMoveSent AS TABLE (
    MoveId INT NOT NULL PRIMARY KEY,
    Status INT NOT NULL
);
GO
-- the lines of one void (zf_sp_LogVoid)
CREATE TYPE dbo.zf_tt_VoidLine AS TABLE (
    LineNum    INT           NOT NULL PRIMARY KEY,
    ItemId     INT           NOT NULL,
    Descrip    NVARCHAR(100) NULL,
    Qty        DECIMAL(18,3) NOT NULL,
    UnitPrice  DECIMAL(18,2) NOT NULL,
    Amount     DECIMAL(18,2) NOT NULL
);
GO
-- log rows the back office has (zf_sp_MarkVoidLogSynced / zf_sp_MarkDrawerLogSynced)
CREATE TYPE dbo.zf_tt_LogId AS TABLE (
    Id INT NOT NULL PRIMARY KEY
);
GO
-- the lines of the bill on the screen (zf_sp_SaveDraftBill)
CREATE TYPE dbo.zf_tt_DraftItem AS TABLE (
    LineNum     INT           NOT NULL PRIMARY KEY,
    ItemId      INT           NOT NULL,
    PriceLinkId INT           NULL,
    PriceType   INT           NULL,      -- NULL â†’ the bill's @PriceType
    Qty         DECIMAL(18,3) NOT NULL,
    UnitPrice   DECIMAL(18,2) NOT NULL,
    Discount    DECIMAL(18,2) NOT NULL,
    Amount      DECIMAL(18,2) NOT NULL,
    LineDescrip NVARCHAR(50)  NULL,      -- only for ItemId 0 ("other item")
    Name        NVARCHAR(100) NULL
);
GO
-- abandoned bills the back office answered for, with the FinalStatus that was sent (zf_sp_MarkAbandonedBillsSynced)
CREATE TYPE dbo.zf_tt_AbandonSent AS TABLE (
    AbandonId   INT NOT NULL PRIMARY KEY,
    FinalStatus INT NULL
);
GO
-- lines picked on the refund screen (zf_sp_SaveBillRefund): the till works out price and amount itself
CREATE TYPE dbo.zf_tt_RefundLine AS TABLE (
    RefLineNum INT           NOT NULL PRIMARY KEY,   -- LineNum on the sale bill
    Qty        DECIMAL(18,3) NOT NULL                -- how much of it comes back now
);
GO
CREATE TYPE dbo.zf_tt_SuspendedItem AS TABLE (
    LineNum     INT           NOT NULL PRIMARY KEY,
    ItemId      INT           NOT NULL,
    PriceLinkId INT           NULL,
    PriceType   INT           NULL,      -- NULL → the bill's @PriceType
    Qty         DECIMAL(18,3) NOT NULL,
    UnitPrice   DECIMAL(18,2) NOT NULL,
    Discount    DECIMAL(18,2) NOT NULL,
    Amount      DECIMAL(18,2) NOT NULL,
    LineDescrip NVARCHAR(50)  NULL       -- only for ItemId 0 ("other item")
);
GO
-- same columns/order as the back-office z_sp_GetItemsForSync result (API: GET api/Sync/Items)
CREATE TYPE dbo.zf_tt_Item AS TABLE (
    ItemId          INT            NOT NULL PRIMARY KEY,
    RefCode         NVARCHAR(50)   NULL,
    Barcode         NVARCHAR(50)   NULL,
    Descrip         NVARCHAR(200)  NULL,
    Inv_Descrip     NVARCHAR(50)   NULL,
    SinhalaDescrip  NVARCHAR(200)  NULL,
    OpenPrice       BIT            NOT NULL,
    MaxPrice        DECIMAL(18,2)  NULL,
    RetailPrice     DECIMAL(18,2)  NULL,
    WholesalePrice  DECIMAL(18,2)  NULL,
    SpecialPrice    DECIMAL(18,2)  NULL,
    IsSaleLocked    BIT            NOT NULL,
    NoDiscount      BIT            NOT NULL,
    DiscountAmount  DECIMAL(18,2)  NULL,
    DiscountPercent DECIMAL(18,2)  NULL,
    QtyLevel2       DECIMAL(18,3)  NULL,
    PriceLevel2     DECIMAL(18,2)  NULL,
    QtyLevel3       DECIMAL(18,3)  NULL,
    PriceLevel3     DECIMAL(18,2)  NULL,
    QtyLevel4       DECIMAL(18,3)  NULL,
    PriceLevel4     DECIMAL(18,2)  NULL,
    Status          INT            NOT NULL,
    UDate           DATETIME2      NULL,
    CostPrice       DECIMAL(18,2)  NULL,
    UnitCode        VARCHAR(5)     NULL
);
GO
CREATE TYPE dbo.zf_tt_StockBalance AS TABLE (
    ItemId  INT           NOT NULL PRIMARY KEY,
    Qty     DECIMAL(18,3) NOT NULL,
    UDate   DATETIME      NULL
);
GO
-- same columns/order as the back-office z_sp_GetPriceLinksForSync result (API: GET api/Sync/PriceLinks)
CREATE TYPE dbo.zf_tt_PriceLink AS TABLE (
    PriceLinkId     INT            NOT NULL PRIMARY KEY,
    ItemId          INT            NOT NULL,
    RetailPrice     DECIMAL(18,2)  NOT NULL,
    WholesalePrice  DECIMAL(18,2)  NULL,
    Remark          NVARCHAR(50)   NULL,
    Status          INT            NOT NULL,
    UDate           DATETIME       NULL,
    CostPrice       DECIMAL(18,2)  NULL
);
GO

/* ---------------------------------------------------------------------------
   4. Procs
   --------------------------------------------------------------------------- */

-- Item discount per unit — the ONE rule (2026-10-21), used by zf_sp_FindItem (what the billing page takes off)
-- and zf_fn_BillLineCost (what zf_sp_SaveInvoice allows):
--   DiscountPercent > 0 → ROUND(price * % / 100, 2), else DiscountAmount (Rs off each unit), else 0;
--   never below cost: at most price - cost (cut to cost); no cost known (NULL / 0) → no discount.
-- The line discount = ROUND(Qty * this, 2). Wholesale lines, open price items and other items get none.
CREATE FUNCTION dbo.zf_fn_UnitDiscount (@Price DECIMAL(18,2), @Percent DECIMAL(18,2), @Amount DECIMAL(18,2), @Cost DECIMAL(18,2))
RETURNS DECIMAL(18,2)
AS
BEGIN
    DECLARE @d DECIMAL(18,2);
    IF ISNULL(@Price, 0) <= 0 OR ISNULL(@Cost, 0) <= 0 RETURN 0;
    SET @d = CASE WHEN @Percent > 0 THEN ROUND(@Price * @Percent / 100, 2) ELSE ISNULL(@Amount, 0) END;
    IF @d > @Price - @Cost SET @d = @Price - @Cost;
    IF @d < 0 SET @d = 0;
    RETURN @d;
END
GO

-- Cost and profit of each bill line — the ONE rule used by the profit view (zf_sp_GetBillProfit) and the
-- bill discount cap (zf_sp_SaveInvoice).
--   UnitCost: the picked price link's CostPrice, else the item's CostPrice (0 counts as unknown).
--   Profit = Amount - ROUND(Qty * UnitCost, 2); NULL when the cost is unknown (other items, items without a cost).
--   Amount is after the item discount, so the profit (and the bill discount cap) already counts it.
--   Unknown-cost lines add nothing to the bill profit, so they never allow a bigger discount.
--   InDiscountBase 0 = the bill discount is not taken off this line: a NoDiscount item, or - unless the setting
--   Till.BillDiscSkipItemDisc is 0 ("All items") - a line with an item discount, or a retail line of an item that
--   has one set (also when the cost price rule gave it less or nothing).
--   MaxDiscount: the most item discount the line may have (zf_fn_UnitDiscount; 0 for wholesale / open price /
--   other items). A line without PriceType counts as retail.
CREATE FUNCTION dbo.zf_fn_BillLineCost (@Items dbo.zf_tt_InvoiceItem READONLY)
RETURNS TABLE
AS RETURN
    SELECT l.LineNum, l.ItemId, l.Qty, l.Amount, uc.UnitCost,
           CAST(ROUND(l.Qty * uc.UnitCost, 2) AS DECIMAL(18,2))            AS Cost,
           CAST(l.Amount - ROUND(l.Qty * uc.UnitCost, 2) AS DECIMAL(18,2)) AS Profit,
           CAST(CASE WHEN ISNULL(i.NoDiscount, 0) = 1 THEN 0
                     WHEN (l.Discount > 0
                           OR (ISNULL(l.PriceType, 1) <> 2 AND (i.DiscountPercent > 0 OR i.DiscountAmount > 0)))
                          AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Setting s
                                          WHERE s.SettingKey = 'Till.BillDiscSkipItemDisc' AND s.Value = N'0') THEN 0
                     ELSE 1 END AS BIT)                                     AS InDiscountBase,
           CASE WHEN i.MaxPrice > 0 THEN i.MaxPrice END                     AS MktPrice,
           CAST(CASE WHEN l.ItemId = 0 OR ISNULL(i.OpenPrice, 0) = 1 OR ISNULL(l.PriceType, 1) = 2 THEN 0
                     ELSE ROUND(l.Qty * dbo.zf_fn_UnitDiscount(l.UnitPrice, i.DiscountPercent, i.DiscountAmount, uc.UnitCost), 2)
                END AS DECIMAL(18,2))                                        AS MaxDiscount
    FROM @Items l
    LEFT JOIN dbo.zf_tb_Item i          ON i.ItemId = l.ItemId AND l.ItemId <> 0
    LEFT JOIN dbo.zf_tb_ItemPriceLink p ON p.PriceLinkId = l.PriceLinkId AND p.ItemId = l.ItemId
    CROSS APPLY (SELECT CAST(COALESCE(NULLIF(p.CostPrice, 0), NULLIF(i.CostPrice, 0)) AS DECIMAL(18,2)) AS UnitCost) uc;
GO

-- What was already given back per line of a sale bill: refund bills (InvType 2) and items brought back on an
-- exchange (minus lines on a later sale, 2026-10-26). Voided bills do not count. Qty and Discount are positive;
-- Discount = the line's OWN discount given back (an exchange line's share of the old bill discount is not in it).
CREATE FUNCTION dbo.zf_fn_RefundDone (@RefInvoiceNo VARCHAR(30))
RETURNS TABLE
AS RETURN
    SELECT it.RefLineNum AS LineNum,
           CAST(SUM(CASE WHEN r.InvType = 2 THEN it.Qty ELSE -it.Qty END) AS DECIMAL(18,3)) AS Qty,
           CAST(SUM(CASE WHEN r.InvType = 2 THEN it.Discount ELSE -it.Discount - ISNULL(it.RefBillDiscount, 0) END) AS DECIMAL(18,2)) AS Discount
    FROM dbo.zf_tb_Invoice r
    JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = r.InvoiceNo
    WHERE r.RefInvoiceNo = @RefInvoiceNo AND r.Status <> 9 AND it.RefLineNum IS NOT NULL
      AND (r.InvType = 2 OR it.Qty < 0)
    GROUP BY it.RefLineNum;
GO

-- How much of a sale bill's bill discount was already given back (refund bills + exchange minus lines).
CREATE FUNCTION dbo.zf_fn_RefundBillDiscountBack (@RefInvoiceNo VARCHAR(30))
RETURNS TABLE
AS RETURN
    SELECT CAST(ISNULL((SELECT SUM(r.Discount) FROM dbo.zf_tb_Invoice r
                        WHERE r.RefInvoiceNo = @RefInvoiceNo AND r.InvType = 2 AND r.Status <> 9), 0)
              + ISNULL((SELECT SUM(it.RefBillDiscount) FROM dbo.zf_tb_Invoice r
                        JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = r.InvoiceNo
                        WHERE r.RefInvoiceNo = @RefInvoiceNo AND r.InvType = 1 AND r.Status <> 9 AND it.Qty < 0), 0)
           AS DECIMAL(18,2)) AS Amount;
GO

-- One-time till setup. Register the same TerminalId/TerminalCode on the back office
-- (API: POST api/Sync/Terminal) before the first upload.
CREATE PROCEDURE dbo.zf_sp_SetupTerminal
    @TerminalId    INT,
    @TerminalCode  VARCHAR(10),
    @LocationId    INT,
    @ApiBaseUrl    VARCHAR(200) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM dbo.zf_tb_Config)
        UPDATE dbo.zf_tb_Config
        SET TerminalId = @TerminalId, TerminalCode = @TerminalCode, LocationId = @LocationId, ApiBaseUrl = @ApiBaseUrl
        WHERE Id = 1;
    ELSE
        INSERT dbo.zf_tb_Config (Id, TerminalId, TerminalCode, LocationId, ApiBaseUrl)
        VALUES (1, @TerminalId, @TerminalCode, @LocationId, @ApiBaseUrl);
END
GO

-- Returns the open Z, opening a new one if there is none (called at cashier sign-on and by SaveInvoice).
-- An open Z with no bill yet takes today's date (U044): the Z opened right after a day end at night is dated the
-- day it sells, not the night before. OpenedAt is not changed.
CREATE PROCEDURE dbo.zf_sp_OpenZ
    @CashierId VARCHAR(20) = NULL,
    @ZNo       INT = NULL OUTPUT,
    @Silent    BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRAN;
        SELECT @ZNo = ZNo FROM dbo.zf_tb_ZReport WITH (UPDLOCK, HOLDLOCK) WHERE Status = 0;

        IF @ZNo IS NOT NULL
            UPDATE dbo.zf_tb_ZReport SET BusinessDate = CAST(GETDATE() AS DATE)
            WHERE ZNo = @ZNo AND BusinessDate < CAST(GETDATE() AS DATE)
              AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Invoice i WHERE i.ZNo = @ZNo);

        IF @ZNo IS NULL
        BEGIN
            SELECT @ZNo = ISNULL(MAX(ZNo), 0) + 1 FROM dbo.zf_tb_ZReport WITH (UPDLOCK, HOLDLOCK);
            INSERT dbo.zf_tb_ZReport (ZNo, BusinessDate, CashierId, OpenedAt, Status)
            VALUES (@ZNo, CAST(GETDATE() AS DATE), @CashierId, GETDATE(), 0);
        END
    COMMIT;

    IF @Silent = 0
        SELECT ZNo, BusinessDate, CashierId, OpenedAt, Status FROM dbo.zf_tb_ZReport WHERE ZNo = @ZNo;
END
GO

-- Saves a completed bill. Allocates the next invoice number and puts it in the open Z.
-- Line Amount = Qty * UnitPrice - Discount; NetAmount = SUM(Amount) - bill Discount (checked).
-- Sales (InvType 1): each line's UnitPrice must be one the till offers for that item —
--   open price item: any price;
--   otherwise: the quantity price for that Qty (bulk levels, see below), or an active price link's retail price;
--   wholesale LINE (line PriceType 2) also: the item's WholesalePrice (> 0) or a price link's WholesalePrice.
--   A retail line can never be charged a wholesale price. Each line has its own PriceType, so a retail bill
--   can have wholesale lines and the other way round; a line without one takes @PriceType.
--   The bill is stored as PriceType 2 when any line is wholesale (for reports).
-- Refunds are not price-checked: they give back what was charged, which may be an older price.
-- "Other item" lines (ItemId 0, item not in the list): any price above 0 with a typed LineDescrip.
--   They are not price-checked and the back office does not move stock for them.
-- Item (line) discount: never negative or more than the line (51016); on a sale never more than the item allows —
--   zf_fn_BillLineCost.MaxDiscount (51017). Less is fine (an older page sends 0). Refunds give back what was charged.
-- Bill discount (sales): never more than the bill's profit (zf_fn_BillLineCost) — 51012. Given as a % →
--   @DiscountPercent is stored for the receipt and @Discount must be ROUND(base * % / 100, 2), base = the lines
--   with InDiscountBase 1 (not NoDiscount items; nor items with an item discount, unless the setting is "All items").
--   The billing page uses the SAME rule (GET the cap from POST /bill/profit). Each sale line keeps it (InDiscBase),
--   so a later refund / exchange gives back the bill discount of those lines only.
-- Refund lines on a sale (U027, Refund on the billing page, no receipt): Qty, Discount and Amount minus, RefLineNum
--   NULL. Price-checked like a sold line (its Qty without the minus picks the quantity price), the item discount
--   (minus) never more than the item allows. No bill discount on such a bill (51087). Only refund lines is a
--   refund bill (InvType 2). InDiscBase NULL (like exchange lines).
-- Cash back (U039): a sale (refund lines or an exchange) may come to less than 0 - then its only payment is CASH
--   of that minus amount, paid out of the drawer (51088 / 51070 otherwise).
-- Back dated bill (U077): @BackDate = an earlier day (at most Till.BackDateDays back; 0 / no setting = off) and a
--   @BackDateReason. A plain sale only (no refund lines, no items brought back). InvDate = that day with the time now,
--   BackDatedAt = now; the bill is in the open Z like any other (its cash is in today's drawer, day end as usual).
CREATE PROCEDURE dbo.zf_sp_SaveInvoice
    @InvType      INT = 1,            -- 1 sale, 2 refund
    @PriceType    INT = 1,            -- default for lines that don't send their own PriceType (1 retail, 2 wholesale)
    @CashierId    VARCHAR(20) = NULL,
    @Discount     DECIMAL(18,2) = 0,  -- bill-level discount
    @Items        dbo.zf_tt_InvoiceItem READONLY,
    @Payments     dbo.zf_tt_InvoicePayment READONLY,
    @InvoiceNo    VARCHAR(30) = NULL OUTPUT,
    @DiscountPercent DECIMAL(5,2) = NULL,  -- bill discount given as %; NULL = typed as an amount (or none)
    -- Exchange (2026-10-26, sale only): items brought back from an earlier bill of this till go on THIS bill as
    -- minus lines - one bill, one number. Only which lines and how much come in; price and discounts are taken
    -- from that bill exactly like zf_sp_SaveBillRefund (never more than is left on a line, its share of that
    -- bill's discount). The payments pay the new items less the items brought back.
    @ExchangeRef  VARCHAR(30) = NULL,
    @Exchange     dbo.zf_tt_RefundLine READONLY,
    -- back dated bill (U077): the day the sale was made, and why it is billed now (NULL = today, a normal bill)
    @BackDate       DATE = NULL,
    @BackDateReason NVARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Seq INT, @TerminalCode VARCHAR(10), @ZNo INT, @Gross DECIMAL(18,2), @Net DECIMAL(18,2), @BillPriceType INT;
    DECLARE @Now DATETIME, @InvDate DATETIME, @BackDays INT, @BackMsg NVARCHAR(200);
    SET @Now = GETDATE();
    SET @InvDate = @Now;
    DECLARE @Lines TABLE (LineNum INT PRIMARY KEY, UnitCost DECIMAL(18,2), Profit DECIMAL(18,2), InDiscountBase BIT, Amount DECIMAL(18,2), MktPrice DECIMAL(18,2),
                          MaxDiscount DECIMAL(18,2));
    -- exchange lines (positive here, saved as minus lines)
    DECLARE @X TABLE (Seq INT PRIMARY KEY, RefLineNum INT NOT NULL, ItemId INT, Qty DECIMAL(18,3), UnitPrice DECIMAL(18,2),
                      LineDisc DECIMAL(18,2), Amount DECIMAL(18,2), BillShare DECIMAL(18,2) NOT NULL DEFAULT (0),
                      LineDescrip NVARCHAR(50), PriceType INT, PriceLinkId INT, UnitCost DECIMAL(18,2), MktPrice DECIMAL(18,2),
                      InBase BIT NOT NULL DEFAULT (1));
    DECLARE @RefType INT, @RefStatus INT, @RefDiscount DECIMAL(18,2), @RefLines DECIMAL(18,2), @RefBack DECIMAL(18,2),
            @XSub DECIMAL(18,2), @XBase DECIMAL(18,2), @XBill DECIMAL(18,2), @XAllBack BIT, @XMsg NVARCHAR(400), @LastLine INT;

    IF @InvType NOT IN (1, 2)
        THROW 51001, 'InvType must be 1 (sale) or 2 (refund).', 1;
    IF @ExchangeRef IS NULL AND EXISTS (SELECT 1 FROM @Exchange)
        THROW 51071, 'Exchange lines need the bill they come from.', 1;
    IF @ExchangeRef IS NOT NULL AND (@InvType <> 1 OR NOT EXISTS (SELECT 1 FROM @Exchange))
        THROW 51071, 'An exchange is a sale with at least one line brought back.', 1;
    IF EXISTS (SELECT 1 FROM @Exchange WHERE Qty <= 0)
        THROW 51062, 'Refund quantity must be above 0.', 1;
    IF @BackDate IS NOT NULL
    BEGIN
        SET @BackDays = ISNULL((SELECT TOP 1 CASE WHEN Value NOT LIKE N'%[^0-9]%' AND LEN(Value) BETWEEN 1 AND 4
                                                  THEN CAST(Value AS INT) ELSE 0 END
                                FROM dbo.zf_tb_Setting WHERE SettingKey = 'Till.BackDateDays'), 0);
        IF @BackDays <= 0
            THROW 51090, 'Back dated bills are off (back office Settings > Till > Back dated bill).', 1;
        IF @InvType <> 1 OR @ExchangeRef IS NOT NULL OR EXISTS (SELECT 1 FROM @Items WHERE Qty < 0)
            THROW 51091, 'A back dated bill is a sale only - no refund items or items brought back.', 1;
        IF LTRIM(RTRIM(ISNULL(@BackDateReason, N''))) = N''
            THROW 51092, 'A back dated bill needs the reason.', 1;
        IF @BackDate >= CAST(@Now AS DATE) OR @BackDate < DATEADD(DAY, -@BackDays, CAST(@Now AS DATE))
        BEGIN
            SET @BackMsg = N'The bill date must be before today and at most ' + CAST(@BackDays AS NVARCHAR(10))
                         + N' days back. Check the date (and this PC''s clock).';
            THROW 51093, @BackMsg, 1;
        END
        -- that day, with the time it is billed now
        SET @InvDate = DATEADD(DAY, DATEDIFF(DAY, CAST(@Now AS DATE), @BackDate), @Now);
        SET @BackDateReason = LTRIM(RTRIM(@BackDateReason));
    END
    IF @PriceType NOT IN (1, 2)
        THROW 51009, 'PriceType must be 1 (retail) or 2 (wholesale).', 1;
    IF EXISTS (SELECT 1 FROM @Items WHERE PriceType NOT IN (1, 2))
        THROW 51009, 'Line PriceType must be 1 (retail) or 2 (wholesale).', 1;
    IF NOT EXISTS (SELECT 1 FROM @Items)
        THROW 51002, 'Bill has no items.', 1;
    -- minus = a refund line, on a sale only (a refund bill's lines are plus)
    IF EXISTS (SELECT 1 FROM @Items WHERE Qty = 0 OR (Qty < 0 AND @InvType <> 1))
        THROW 51003, 'Item quantity must be positive (use InvType 2 for refunds).', 1;
    IF @InvType = 1 AND @Discount <> 0 AND EXISTS (SELECT 1 FROM @Items WHERE Qty < 0)
        THROW 51087, 'No bill discount on a bill with refund items.', 1;
    IF EXISTS (SELECT 1 FROM @Items WHERE Amount <> ROUND(Qty * UnitPrice, 2) - Discount)
        THROW 51004, 'Line Amount must equal Qty * UnitPrice - Discount.', 1;
    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Config)
        THROW 51005, 'Till is not set up (run zf_sp_SetupTerminal).', 1;
    -- "other item" = an item that is not in the item list: ItemId 0, the cashier types the name and price
    IF EXISTS (SELECT 1 FROM @Items WHERE ItemId = 0 AND (LTRIM(RTRIM(ISNULL(LineDescrip, N''))) = N'' OR UnitPrice <= 0))
        THROW 51010, 'Other item needs a description and a price above 0.', 1;

    SELECT @Gross = SUM(ROUND(Qty * UnitPrice, 2)), @Net = SUM(Amount) - @Discount FROM @Items;
    -- bill type for reports: wholesale when any line is wholesale
    SET @BillPriceType = CASE WHEN EXISTS (SELECT 1 FROM @Items WHERE ISNULL(PriceType, @PriceType) = 2) THEN 2 ELSE 1 END;

    -- an exchange is checked after the lines brought back are worked out (in the transaction below)
    -- cash back (U039): a sale under 0 is paid out in cash only
    IF @ExchangeRef IS NULL AND @InvType = 1 AND @Net < 0 AND EXISTS (SELECT 1 FROM @Payments WHERE PayType <> 1 OR Amount > 0)
        THROW 51088, 'The refund items are worth more than the items sold - the difference is paid back in cash only.', 1;
    IF @ExchangeRef IS NULL AND ISNULL((SELECT SUM(Amount) FROM @Payments), 0) <> @Net
        THROW 51006, 'Payments must add up to the bill net amount.', 1;
    IF EXISTS (SELECT 1 FROM @Payments WHERE Tendered < Amount)
        THROW 51015, 'Cash tendered cannot be less than the amount paid.', 1;

    INSERT @Lines (LineNum, UnitCost, Profit, InDiscountBase, Amount, MktPrice, MaxDiscount)
    SELECT LineNum, UnitCost, Profit, InDiscountBase, Amount, MktPrice, MaxDiscount FROM dbo.zf_fn_BillLineCost(@Items);

    -- a refund line's discount is minus like its Qty
    IF EXISTS (SELECT 1 FROM @Items WHERE (Qty > 0 AND Discount < 0) OR (Qty < 0 AND Discount > 0)
                                       OR ABS(Discount) > ABS(ROUND(Qty * UnitPrice, 2)))
        THROW 51016, 'Item discount cannot be negative or more than the line.', 1;
    IF @InvType = 1
    BEGIN
        DECLARE @DiscItem NVARCHAR(200);
        SELECT TOP 1 @DiscItem = ISNULL(i.Inv_Descrip, i.Descrip)
        FROM @Items it
        JOIN @Lines c ON c.LineNum = it.LineNum
        LEFT JOIN dbo.zf_tb_Item i ON i.ItemId = it.ItemId
        WHERE ABS(it.Discount) > ABS(c.MaxDiscount);   -- refund lines: both minus
        IF @@ROWCOUNT > 0
        BEGIN
            DECLARE @DiscItemMsg NVARCHAR(400) = N'Item discount of ' + ISNULL(@DiscItem, N'an item')
                                               + N' has changed. Remove the line and scan it again.';
            THROW 51017, @DiscItemMsg, 1;
        END
    END

    IF @Discount < 0
        THROW 51013, 'Bill discount cannot be negative.', 1;
    IF @DiscountPercent IS NOT NULL
    BEGIN
        IF @DiscountPercent <= 0 OR @DiscountPercent > 100
            THROW 51014, 'Discount percent must be above 0 and at most 100.', 1;
        IF @Discount <> ROUND(ISNULL((SELECT SUM(Amount) FROM @Lines WHERE InDiscountBase = 1), 0) * @DiscountPercent / 100, 2)
            THROW 51014, 'Bill discount does not match the discount percent of the bill. Enter the discount again.', 1;
    END
    IF @InvType = 1 AND @Discount > 0
    BEGIN
        DECLARE @MaxDiscount DECIMAL(18,2) = ISNULL((SELECT SUM(ISNULL(Profit, 0)) FROM @Lines), 0);
        IF @MaxDiscount < 0 SET @MaxDiscount = 0;
        IF @Discount > @MaxDiscount
        BEGIN
            DECLARE @DiscMsg NVARCHAR(200) = N'Discount is more than this bill allows (max Rs ' + CONVERT(NVARCHAR(30), @MaxDiscount) + N').';
            THROW 51012, @DiscMsg, 1;
        END
    END

    IF @InvType = 1
    BEGIN
        DECLARE @BadItem NVARCHAR(200), @Msg NVARCHAR(400);

        SELECT TOP 1 @BadItem = CAST(l.ItemId AS NVARCHAR(20))
        FROM @Items l WHERE l.ItemId <> 0 AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Item i WHERE i.ItemId = l.ItemId);
        IF @BadItem IS NOT NULL
        BEGIN
            SET @Msg = N'Item ' + @BadItem + N' is not on this till. Scan it again.';
            THROW 51007, @Msg, 1;
        END

        -- Quantity price: the level with the highest MinQty that Qty reaches (MinQty and Price both > 0);
        -- none reached → RetailPrice. The billing page uses the SAME rule — change both together.
        SELECT TOP 1 @BadItem = ISNULL(i.Inv_Descrip, i.Descrip)
        FROM @Items l
        JOIN dbo.zf_tb_Item i ON i.ItemId = l.ItemId
        OUTER APPLY (
            SELECT TOP 1 v.Price
            FROM (VALUES (i.QtyLevel2, i.PriceLevel2), (i.QtyLevel3, i.PriceLevel3), (i.QtyLevel4, i.PriceLevel4)) v (MinQty, Price)
            WHERE v.MinQty > 0 AND v.Price > 0 AND ABS(l.Qty) >= v.MinQty
            ORDER BY v.MinQty DESC
        ) q
        -- ISNULLs keep every test TRUE/FALSE: a NULL price must never let a line through.
        WHERE i.OpenPrice = 0
          AND l.UnitPrice <> ISNULL(q.Price, ISNULL(i.RetailPrice, -1))
          AND NOT (ISNULL(l.PriceType, @PriceType) = 2 AND ISNULL(i.WholesalePrice, 0) > 0 AND l.UnitPrice = ISNULL(i.WholesalePrice, 0))
          AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_ItemPriceLink p
                          WHERE p.ItemId = l.ItemId AND p.Status = 1
                            AND (p.RetailPrice = l.UnitPrice OR (ISNULL(l.PriceType, @PriceType) = 2 AND p.WholesalePrice = l.UnitPrice)));
        IF @BadItem IS NOT NULL
        BEGIN
            SET @Msg = N'Price of ' + @BadItem + N' has changed. Remove the line and scan it again.';
            THROW 51008, @Msg, 1;
        END
    END

    BEGIN TRAN;
        IF @ExchangeRef IS NOT NULL
        BEGIN
            -- the old bill stays locked until this bill is saved (same rules as zf_sp_SaveBillRefund)
            SELECT @RefType = InvType, @RefStatus = Status, @RefDiscount = Discount
            FROM dbo.zf_tb_Invoice WITH (UPDLOCK, HOLDLOCK) WHERE InvoiceNo = @ExchangeRef;

            IF @RefType IS NULL
                THROW 51041, 'Bill not found on this till.', 1;
            IF @RefType <> 1
                THROW 51063, 'This is a refund bill - it cannot be refunded.', 1;
            IF @RefStatus <> 1
                THROW 51064, 'This bill was voided - it cannot be refunded.', 1;
            IF EXISTS (SELECT 1 FROM @Exchange l
                       WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_InvoiceItem it
                                         WHERE it.InvoiceNo = @ExchangeRef AND it.LineNum = l.RefLineNum AND it.Qty > 0))
                THROW 51065, 'A picked line is not on this bill. Scan the bill again.', 1;

            SELECT TOP 1 @XMsg = COALESCE(it.LineDescrip, m.Inv_Descrip, m.Descrip, N'Line ' + CAST(it.LineNum AS NVARCHAR(10)))
                   + CASE WHEN it.Qty - ISNULL(d.Qty, 0) <= 0 THEN N' was already refunded in full.'
                          ELSE N': only ' + CONVERT(NVARCHAR(30), CAST(it.Qty - ISNULL(d.Qty, 0) AS DECIMAL(18,3)))
                               + N' left to refund (sold ' + CONVERT(NVARCHAR(30), it.Qty)
                               + N', already refunded ' + CONVERT(NVARCHAR(30), CAST(ISNULL(d.Qty, 0) AS DECIMAL(18,3))) + N').' END
            FROM @Exchange l
            JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = @ExchangeRef AND it.LineNum = l.RefLineNum
            LEFT JOIN dbo.zf_fn_RefundDone(@ExchangeRef) d ON d.LineNum = it.LineNum
            LEFT JOIN dbo.zf_tb_Item m ON m.ItemId = it.ItemId AND it.ItemId <> 0
            WHERE l.Qty > it.Qty - ISNULL(d.Qty, 0)
            ORDER BY l.RefLineNum;
            IF @XMsg IS NOT NULL
                THROW 51066, @XMsg, 1;

            -- line discount in proportion to the qty (the last part of a line takes what is left of it)
            INSERT @X (Seq, RefLineNum, ItemId, Qty, UnitPrice, LineDisc, Amount, LineDescrip, PriceType, PriceLinkId, UnitCost, MktPrice, InBase)
            SELECT ROW_NUMBER() OVER (ORDER BY l.RefLineNum), l.RefLineNum, it.ItemId, l.Qty, it.UnitPrice, x.Discount,
                   ROUND(l.Qty * it.UnitPrice, 2) - x.Discount, CASE WHEN it.ItemId = 0 THEN it.LineDescrip END,
                   it.PriceType, it.PriceLinkId, it.UnitCost, it.MktPrice, ISNULL(it.InDiscBase, 1)
            FROM @Exchange l
            JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = @ExchangeRef AND it.LineNum = l.RefLineNum
            LEFT JOIN dbo.zf_fn_RefundDone(@ExchangeRef) d ON d.LineNum = it.LineNum
            CROSS APPLY (SELECT CAST(CASE WHEN l.Qty < it.Qty - ISNULL(d.Qty, 0) THEN ROUND(it.Discount * l.Qty / it.Qty, 2)
                                          WHEN it.Discount > ISNULL(d.Discount, 0) THEN it.Discount - ISNULL(d.Discount, 0)
                                          ELSE 0 END AS DECIMAL(18,2)) AS Discount) x;

            -- the old bill's discount: in proportion to the lines brought back that it was taken off (InDiscBase);
            -- the last of the bill takes what is left
            SELECT @XSub = SUM(Amount), @XBase = SUM(CASE WHEN InBase = 1 THEN Amount ELSE 0 END) FROM @X;
            SELECT @RefLines = SUM(Amount) FROM dbo.zf_tb_InvoiceItem
            WHERE InvoiceNo = @ExchangeRef AND Qty > 0 AND ISNULL(InDiscBase, 1) = 1;
            IF ISNULL(@RefLines, 0) <= 0   -- no line in the base (a discount typed as an amount): all lines share it
            BEGIN
                SELECT @RefLines = SUM(Amount) FROM dbo.zf_tb_InvoiceItem WHERE InvoiceNo = @ExchangeRef AND Qty > 0;
                UPDATE @X SET InBase = 1;
                SET @XBase = @XSub;
            END
            SELECT @RefBack = Amount FROM dbo.zf_fn_RefundBillDiscountBack(@ExchangeRef);
            SET @XAllBack = CASE WHEN EXISTS (SELECT 1 FROM dbo.zf_tb_InvoiceItem it
                                              LEFT JOIN dbo.zf_fn_RefundDone(@ExchangeRef) d ON d.LineNum = it.LineNum
                                              LEFT JOIN @Exchange l ON l.RefLineNum = it.LineNum
                                              WHERE it.InvoiceNo = @ExchangeRef AND it.Qty > 0
                                                AND it.Qty - ISNULL(d.Qty, 0) - ISNULL(l.Qty, 0) > 0)
                                 THEN 0 ELSE 1 END;
            SET @XBill = CASE WHEN @RefDiscount <= 0 OR @RefLines <= 0 THEN 0
                              WHEN @XAllBack = 1 THEN @RefDiscount - @RefBack
                              ELSE ROUND(@RefDiscount * @XBase / @RefLines, 2) END;
            IF @XBill < 0 SET @XBill = 0;
            IF @XBill > @XBase SET @XBill = @XBase;
            -- spread over those lines (it goes into each minus line's Discount; the last one takes the rounding)
            IF @XBill > 0 AND @XBase > 0
            BEGIN
                UPDATE @X SET BillShare = ROUND(@XBill * Amount / @XBase, 2) WHERE InBase = 1;
                UPDATE @X SET BillShare = @XBill - ISNULL((SELECT SUM(BillShare) FROM @X
                                                           WHERE InBase = 1 AND Seq < (SELECT MAX(Seq) FROM @X WHERE InBase = 1)), 0)
                WHERE Seq = (SELECT MAX(Seq) FROM @X WHERE InBase = 1);
            END

            SET @Gross = @Gross - ISNULL((SELECT SUM(ROUND(Qty * UnitPrice, 2)) FROM @X), 0);
            SET @Net = @Net - (@XSub - @XBill);
            IF @Net < 0 AND EXISTS (SELECT 1 FROM @Payments WHERE PayType <> 1 OR Amount > 0)
                THROW 51070, 'The items brought back are worth more than the new items - the difference is paid back in cash only.', 1;
            IF ISNULL((SELECT SUM(Amount) FROM @Payments), 0) <> @Net
                THROW 51006, 'Payments must add up to the bill net amount.', 1;
        END

        EXEC dbo.zf_sp_OpenZ @CashierId = @CashierId, @ZNo = @ZNo OUTPUT, @Silent = 1;

        UPDATE dbo.zf_tb_Config
        SET @Seq = LastInvoiceSeq = LastInvoiceSeq + 1, @TerminalCode = TerminalCode
        WHERE Id = 1;

        SET @InvoiceNo = @TerminalCode + '-' + RIGHT('00000000' + CAST(@Seq AS VARCHAR(10)), 8);

        INSERT dbo.zf_tb_Invoice (InvoiceNo, InvoiceSeq, ZNo, InvType, InvDate, CashierId, GrossAmount, Discount, NetAmount, Status, PriceType, DiscountPercent, RefInvoiceNo,
                                  BackDatedAt, BackDateReason)
        VALUES (@InvoiceNo, @Seq, @ZNo, @InvType, @InvDate, @CashierId, @Gross, @Discount, @Net, 1, @BillPriceType, @DiscountPercent, @ExchangeRef,
                CASE WHEN @BackDate IS NOT NULL THEN @Now END, CASE WHEN @BackDate IS NOT NULL THEN @BackDateReason END);

        INSERT dbo.zf_tb_InvoiceItem (InvoiceNo, LineNum, ItemId, Qty, UnitPrice, Discount, Amount, LineDescrip, PriceType,
                                      PriceLinkId, UnitCost, MktPrice, InDiscBase)
        SELECT @InvoiceNo, it.LineNum, it.ItemId, it.Qty, it.UnitPrice, it.Discount, it.Amount,
               CASE WHEN it.ItemId = 0 THEN LTRIM(RTRIM(it.LineDescrip)) END,   -- real items keep their name in zf_tb_Item
               ISNULL(it.PriceType, @PriceType),
               it.PriceLinkId, c.UnitCost, c.MktPrice, CASE WHEN @InvType = 1 AND it.Qty > 0 THEN c.InDiscountBase END
        FROM @Items it
        JOIN @Lines c ON c.LineNum = it.LineNum;

        -- exchange: the items brought back, as minus lines after the new items (cost / MRP of the old bill)
        SELECT @LastLine = ISNULL(MAX(LineNum), 0) FROM @Items;
        INSERT dbo.zf_tb_InvoiceItem (InvoiceNo, LineNum, ItemId, Qty, UnitPrice, Discount, Amount, LineDescrip, PriceType,
                                      PriceLinkId, UnitCost, MktPrice, RefLineNum, RefBillDiscount)
        SELECT @InvoiceNo, @LastLine + x.Seq, x.ItemId, -x.Qty, x.UnitPrice, -(x.LineDisc + x.BillShare), -(x.Amount - x.BillShare),
               x.LineDescrip, x.PriceType, x.PriceLinkId, x.UnitCost, x.MktPrice, x.RefLineNum, x.BillShare
        FROM @X x;

        INSERT dbo.zf_tb_InvoicePayment (InvoiceNo, LineNum, PayType, Amount, RefNo, Tendered)
        SELECT @InvoiceNo, LineNum, PayType, Amount, RefNo, Tendered FROM @Payments;

        UPDATE dbo.zf_tb_ZReport SET FromSeq = ISNULL(FromSeq, @Seq), ToSeq = @Seq WHERE ZNo = @ZNo;
    COMMIT;
END
GO

-- Voids a bill that has NOT been uploaded yet and is in the open Z. After upload, do a refund instead.
CREATE PROCEDURE dbo.zf_sp_VoidInvoice
    @InvoiceNo VARCHAR(30)
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE i SET Status = 9
    FROM dbo.zf_tb_Invoice i
    JOIN dbo.zf_tb_ZReport z ON z.ZNo = i.ZNo AND z.Status = 0
    WHERE i.InvoiceNo = @InvoiceNo AND i.Synced = 0 AND i.Status = 1;

    IF @@ROWCOUNT = 0
        THROW 51011, 'Only an unsent bill in the open Z can be voided. Use a refund.', 1;
END
GO

-- Puts the bill on the screen aside (before payment) → @SuspendId. Not an invoice: no number, no Z, no upload.
-- Prices are NOT checked here — zf_sp_SaveInvoice checks them when the recalled bill is paid.
CREATE PROCEDURE dbo.zf_sp_SuspendBill
    @InvType    INT = 1,
    @PriceType  INT = 1,
    @CashierId  VARCHAR(20) = NULL,
    @Discount   DECIMAL(18,2) = 0,
    @Label      NVARCHAR(50) = NULL,
    @Items      dbo.zf_tt_SuspendedItem READONLY,
    @SuspendId  INT = NULL OUTPUT,
    @DiscountPercent DECIMAL(5,2) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @InvType NOT IN (1, 2)
        THROW 51001, 'InvType must be 1 (sale) or 2 (refund).', 1;
    IF @PriceType NOT IN (1, 2) OR EXISTS (SELECT 1 FROM @Items WHERE PriceType NOT IN (1, 2))
        THROW 51009, 'PriceType must be 1 (retail) or 2 (wholesale).', 1;
    IF NOT EXISTS (SELECT 1 FROM @Items)
        THROW 51031, 'There is nothing to suspend: the bill has no items.', 1;
    -- refund lines of a sale (U027 Refund on) are minus lines (Qty, Discount, Amount < 0), like the draft bill;
    -- a refund bill (InvType 2) keeps plus lines (U036)
    IF EXISTS (SELECT 1 FROM @Items WHERE Qty = 0 OR (Qty < 0 AND @InvType = 2))
        THROW 51003, 'Item quantity must not be 0, and must be above 0 on a refund bill (InvType 2).', 1;
    IF NOT EXISTS (SELECT 1 FROM @Items WHERE Qty > 0)
        THROW 51003, 'A bill of only refund lines is suspended as a refund bill (InvType 2).', 1;
    IF EXISTS (SELECT 1 FROM @Items WHERE Amount <> ROUND(Qty * UnitPrice, 2) - Discount)
        THROW 51004, 'Line Amount must equal Qty * UnitPrice - Discount.', 1;
    IF EXISTS (SELECT 1 FROM @Items WHERE ItemId = 0 AND (LTRIM(RTRIM(ISNULL(LineDescrip, N''))) = N'' OR UnitPrice <= 0))
        THROW 51010, 'Other item needs a description and a price above 0.', 1;

    BEGIN TRAN;
        INSERT dbo.zf_tb_SuspendedBill (Label, InvType, PriceType, CashierId, Discount, LineCount, NetAmount, SuspendedAt, Status, DiscountPercent)
        SELECT NULLIF(LTRIM(RTRIM(@Label)), N''), @InvType, @PriceType, @CashierId, @Discount,
               COUNT(*), SUM(Amount) - @Discount, GETDATE(), 1, @DiscountPercent
        FROM @Items;

        SET @SuspendId = SCOPE_IDENTITY();

        INSERT dbo.zf_tb_SuspendedBillItem (SuspendId, LineNum, ItemId, PriceLinkId, PriceType, Qty, UnitPrice, Discount, Amount, LineDescrip)
        SELECT @SuspendId, LineNum, ItemId, PriceLinkId, ISNULL(PriceType, @PriceType), Qty, UnitPrice, Discount, Amount,
               CASE WHEN ItemId = 0 THEN LTRIM(RTRIM(LineDescrip)) END
        FROM @Items;
    COMMIT;
END
GO

-- Bills waiting to be recalled, oldest first (the recall list). FirstItems = a short preview of the lines.
CREATE PROCEDURE dbo.zf_sp_GetSuspendedBills
AS
BEGIN
    SET NOCOUNT ON;
    SELECT b.SuspendId, b.Label, b.InvType, b.PriceType, b.CashierId, b.LineCount, b.NetAmount, b.SuspendedAt,
           STUFF((SELECT TOP 3 N', ' + ISNULL(l.LineDescrip, ISNULL(i.Inv_Descrip, i.Descrip))
                  FROM dbo.zf_tb_SuspendedBillItem l
                  LEFT JOIN dbo.zf_tb_Item i ON i.ItemId = l.ItemId AND l.ItemId <> 0
                  WHERE l.SuspendId = b.SuspendId
                  ORDER BY l.LineNum
                  FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, N'') AS FirstItems
    FROM dbo.zf_tb_SuspendedBill b
    WHERE b.Status = 1
    ORDER BY b.SuspendId;
END
GO

-- Takes a suspended bill back to the billing screen (Status 2) — once only, so it can't be billed twice.
-- 2 result sets: the header, then the lines with the item's CURRENT name, status and prices
-- (ItemFound 0 = the item is gone or inactive: the page drops that line and says so).
CREATE PROCEDURE dbo.zf_sp_RecallSuspendedBill
    @SuspendId INT,
    @CashierId VARCHAR(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    UPDATE dbo.zf_tb_SuspendedBill
    SET Status = 2, ClosedAt = GETDATE(), ClosedBy = @CashierId
    WHERE SuspendId = @SuspendId AND Status = 1;

    IF @@ROWCOUNT = 0
        THROW 51032, 'This suspended bill was already recalled or cancelled.', 1;

    SELECT SuspendId, Label, InvType, PriceType, CashierId, Discount, LineCount, NetAmount, SuspendedAt, DiscountPercent
    FROM dbo.zf_tb_SuspendedBill WHERE SuspendId = @SuspendId;

    SELECT l.LineNum, l.ItemId, l.PriceLinkId, l.PriceType, l.Qty, l.UnitPrice, l.Discount, l.Amount, l.LineDescrip,
           CAST(CASE WHEN l.ItemId = 0 OR i.Status = 1 THEN 1 ELSE 0 END AS BIT) AS ItemFound,
           ISNULL(l.LineDescrip, ISNULL(i.Inv_Descrip, i.Descrip)) AS Name
    FROM dbo.zf_tb_SuspendedBillItem l
    LEFT JOIN dbo.zf_tb_Item i ON i.ItemId = l.ItemId AND l.ItemId <> 0
    WHERE l.SuspendId = @SuspendId
    ORDER BY l.LineNum;
END
GO

-- Looks at a waiting suspended bill without recalling it (preview in the Recall list): the same 2 result sets as
-- zf_sp_RecallSuspendedBill, the lines as they were suspended. Nothing is changed.
CREATE PROCEDURE dbo.zf_sp_GetSuspendedBill
    @SuspendId INT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_SuspendedBill WHERE SuspendId = @SuspendId AND Status = 1)
        THROW 51032, 'This suspended bill was already recalled or cancelled.', 1;

    SELECT SuspendId, Label, InvType, PriceType, CashierId, Discount, LineCount, NetAmount, SuspendedAt, DiscountPercent
    FROM dbo.zf_tb_SuspendedBill WHERE SuspendId = @SuspendId;

    SELECT l.LineNum, l.ItemId, l.PriceLinkId, l.PriceType, l.Qty, l.UnitPrice, l.Discount, l.Amount, l.LineDescrip,
           CAST(CASE WHEN l.ItemId = 0 OR i.Status = 1 THEN 1 ELSE 0 END AS BIT) AS ItemFound,
           ISNULL(l.LineDescrip, ISNULL(i.Inv_Descrip, i.Descrip)) AS Name
    FROM dbo.zf_tb_SuspendedBillItem l
    LEFT JOIN dbo.zf_tb_Item i ON i.ItemId = l.ItemId AND l.ItemId <> 0
    WHERE l.SuspendId = @SuspendId
    ORDER BY l.LineNum;
END
GO

-- Throws a suspended bill away (customer left). Kept as Status 9 for audit.
CREATE PROCEDURE dbo.zf_sp_CancelSuspendedBill
    @SuspendId INT,
    @CashierId VARCHAR(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    UPDATE dbo.zf_tb_SuspendedBill
    SET Status = 9, ClosedAt = GETDATE(), ClosedBy = @CashierId
    WHERE SuspendId = @SuspendId AND Status = 1;

    IF @@ROWCOUNT = 0
        THROW 51032, 'This suspended bill was already recalled or cancelled.', 1;
END
GO

-- Barcode, then RefCode — or one item by @ItemId (picked from zf_sp_SearchItems). Active items only.
-- Scale sticker: when nothing matches and @Code is 10 digits, it is read as 5 digits scale code + 5 digits weight in
-- grams (1000801410 = RefCode 10008, 1.410 kg). Scale items (UnitCode KGS) only; the scale code is the RefCode padded
-- to 5 digits, same rule as the PLU in the scale export (05_BackOffice_Export.sql). Weight 00000 = not found.
-- 2 result sets: the item (with the last known stock, for display; ScaleQty = the sticker weight in kg, else NULL),
-- then its active price links (empty = sell at the normal / quantity price, no price choice).
-- Item discount per unit (zf_fn_UnitDiscount, already cut to cost - the cost itself is not sent to the page):
-- UnitDiscount at RetailPrice, UnitDiscount2/3/4 at PriceLevel2/3/4, and each price link's UnitDiscount at its
-- RetailPrice. Wholesale / open price: the page gives no item discount.
CREATE PROCEDURE dbo.zf_sp_FindItem
    @Code   NVARCHAR(50) = NULL,
    @ItemId INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @ScaleQty DECIMAL(18,3);

    IF @ItemId IS NOT NULL
        SET @ItemId = (SELECT ItemId FROM dbo.zf_tb_Item WHERE ItemId = @ItemId AND Status = 1);   -- NULL if inactive / missing
    ELSE
    BEGIN
        SELECT TOP 1 @ItemId = i.ItemId
        FROM dbo.zf_tb_Item i
        WHERE (i.Barcode = @Code OR i.RefCode = @Code) AND i.Status = 1
        ORDER BY CASE WHEN i.Barcode = @Code THEN 0 ELSE 1 END;

        IF @ItemId IS NULL AND LEN(@Code) = 10 AND @Code NOT LIKE N'%[^0-9]%' AND RIGHT(@Code, 5) <> N'00000'
        BEGIN
            SELECT TOP 1 @ItemId = i.ItemId
            FROM dbo.zf_tb_Item i
            WHERE i.UnitCode = 'KGS' AND i.Status = 1
              AND i.RefCode NOT LIKE N'%[^0-9]%' AND LEN(i.RefCode) BETWEEN 1 AND 5
              AND RIGHT(N'00000' + i.RefCode, 5) = LEFT(@Code, 5)
            ORDER BY i.ItemId;

            IF @ItemId IS NOT NULL
                SET @ScaleQty = CAST(RIGHT(@Code, 5) AS INT) / 1000.0;
        END
    END

    SELECT i.*, s.Qty AS StockQty, @ScaleQty AS ScaleQty,
           dbo.zf_fn_UnitDiscount(i.RetailPrice, i.DiscountPercent, i.DiscountAmount, i.CostPrice) AS UnitDiscount,
           dbo.zf_fn_UnitDiscount(i.PriceLevel2, i.DiscountPercent, i.DiscountAmount, i.CostPrice) AS UnitDiscount2,
           dbo.zf_fn_UnitDiscount(i.PriceLevel3, i.DiscountPercent, i.DiscountAmount, i.CostPrice) AS UnitDiscount3,
           dbo.zf_fn_UnitDiscount(i.PriceLevel4, i.DiscountPercent, i.DiscountAmount, i.CostPrice) AS UnitDiscount4
    FROM dbo.zf_tb_Item i
    LEFT JOIN dbo.zf_tb_StockBalance s ON s.ItemId = i.ItemId
    WHERE i.ItemId = @ItemId;

    -- link cost: the link's own, else the item's (same as zf_fn_BillLineCost)
    SELECT p.PriceLinkId, p.RetailPrice, p.WholesalePrice, p.Remark,
           dbo.zf_fn_UnitDiscount(p.RetailPrice, i.DiscountPercent, i.DiscountAmount,
                                  COALESCE(NULLIF(p.CostPrice, 0), NULLIF(i.CostPrice, 0))) AS UnitDiscount
    FROM dbo.zf_tb_ItemPriceLink p
    JOIN dbo.zf_tb_Item i ON i.ItemId = p.ItemId
    WHERE p.ItemId = @ItemId AND p.Status = 1
    ORDER BY p.RetailPrice;
END
GO

-- Cashier search by name: every word typed must appear in Descrip or Inv_Descrip (any order, any case),
-- e.g. 'sugar 1kg' finds 'SUGAR WHITE 1KG'. Active items only, names starting with the text first.
-- @Codes = 1 (F1 Search dialog, and the scan box after zf_sp_FindItem found no exact barcode / RefCode): RefCode or
-- Barcode containing the text match too. Order: exact RefCode, exact Barcode, RefCode starting with the text,
-- Barcode starting with it, name starting with it, the rest ('1003' → 10030, 10034 …). Never ItemId.
-- Pick a row, then zf_sp_FindItem @ItemId for the full item and its price links.
-- Works on SQL Server 2008 R2 (tills still on 2008): the words are split with a loop, not STRING_SPLIT.
CREATE PROCEDURE dbo.zf_sp_SearchItems
    @Text  NVARCHAR(100),
    @Top   INT = 50,
    @Codes BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    -- LIKE wildcards typed by the cashier are searched for literally (escaping makes @t up to 3x longer)
    DECLARE @t NVARCHAR(300) = LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(@Text, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]')));
    DECLARE @words TABLE (Word NVARCHAR(300) NOT NULL);

    -- split @t on spaces; several spaces in a row = one
    DECLARE @rest NVARCHAR(300) = @t, @p INT, @w NVARCHAR(300);
    WHILE @rest <> N''
    BEGIN
        SET @rest = LTRIM(@rest);
        SET @p = CHARINDEX(N' ', @rest);
        IF @p = 0 SET @p = LEN(@rest) + 1;
        SET @w = LEFT(@rest, @p - 1);
        IF @w <> N'' INSERT @words (Word) VALUES (@w);
        SET @rest = SUBSTRING(@rest, @p + 1, 300);
    END

    IF NOT EXISTS (SELECT 1 FROM @words)
        SET @Top = 0;   -- nothing typed → no rows (same columns, so callers always get one shape)

    SELECT TOP (@Top)
           i.ItemId, i.RefCode, i.Barcode, i.Descrip, i.Inv_Descrip,
           ISNULL(i.RetailPrice, 0) AS RetailPrice, i.WholesalePrice, i.OpenPrice, i.IsSaleLocked, s.Qty AS StockQty,
           CAST(CASE WHEN EXISTS (SELECT 1 FROM dbo.zf_tb_ItemPriceLink p WHERE p.ItemId = i.ItemId AND p.Status = 1)
                     THEN 1 ELSE 0 END AS BIT) AS HasPriceLinks
    FROM dbo.zf_tb_Item i
    LEFT JOIN dbo.zf_tb_StockBalance s ON s.ItemId = i.ItemId
    WHERE i.Status = 1
      AND (   NOT EXISTS (SELECT 1 FROM @words w
                          WHERE ISNULL(i.Descrip, N'') NOT LIKE N'%' + w.Word + N'%'
                            AND ISNULL(i.Inv_Descrip, N'') NOT LIKE N'%' + w.Word + N'%')
           OR (@Codes = 1 AND (i.RefCode LIKE N'%' + @t + N'%' OR i.Barcode LIKE N'%' + @t + N'%')))
    ORDER BY CASE WHEN @Codes = 1 AND i.RefCode = LTRIM(RTRIM(@Text)) THEN 0
                  WHEN @Codes = 1 AND i.Barcode = LTRIM(RTRIM(@Text)) THEN 1
                  WHEN @Codes = 1 AND i.RefCode LIKE @t + N'%' THEN 2
                  WHEN @Codes = 1 AND i.Barcode LIKE @t + N'%' THEN 3
                  WHEN i.Descrip LIKE @t + N'%' OR i.Inv_Descrip LIKE @t + N'%' THEN 4 ELSE 5 END, i.Descrip;
END
GO

-- Specific bills (used to resend the ones the back office reports missing for a Z).
CREATE PROCEDURE dbo.zf_sp_GetInvoicesByNo
    @InvoiceNos dbo.zf_tt_InvoiceNo READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SELECT i.InvoiceNo, i.InvoiceSeq, i.ZNo, i.InvType, i.InvDate, i.CashierId, i.GrossAmount, i.Discount, i.NetAmount, i.Status, i.PriceType,
           i.BackDatedAt, i.BackDateReason   -- back dated bill (U077), NULL = normal
    FROM dbo.zf_tb_Invoice i JOIN @InvoiceNos n ON n.InvoiceNo = i.InvoiceNo ORDER BY i.InvoiceSeq;

    SELECT it.InvoiceNo, it.LineNum, it.ItemId, it.Qty, it.UnitPrice, it.Discount, it.Amount, it.LineDescrip, it.PriceType,
           it.UnitCost   -- back office sales dashboard profit
    FROM dbo.zf_tb_InvoiceItem it JOIN @InvoiceNos n ON n.InvoiceNo = it.InvoiceNo;

    SELECT p.InvoiceNo, p.LineNum, p.PayType, p.Amount, p.RefNo,
           p.CustomerId   -- bank transfer / cheque: the customer picked (U081), NULL = none
    FROM dbo.zf_tb_InvoicePayment p JOIN @InvoiceNos n ON n.InvoiceNo = p.InvoiceNo;
END
GO

-- Oldest unsent bills, in 3 result sets (headers, items, payments) — the body of POST api/Sync/Invoices.
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedInvoices
    @Top INT = 50
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @n dbo.zf_tt_InvoiceNo;
    INSERT @n SELECT TOP (@Top) InvoiceNo FROM dbo.zf_tb_Invoice WHERE Synced = 0 ORDER BY InvoiceSeq;
    EXEC dbo.zf_sp_GetInvoicesByNo @InvoiceNos = @n;
END
GO

-- Call with every InvoiceNo the back office answered for ('Inserted' AND 'Duplicate').
CREATE PROCEDURE dbo.zf_sp_MarkInvoicesSynced
    @InvoiceNos dbo.zf_tt_InvoiceNo READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE i SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_Invoice i JOIN @InvoiceNos n ON n.InvoiceNo = i.InvoiceNo;
END
GO

-- Cashier day end: totals the open Z from the local bills and closes it, dated the day end day (U058). The next bill
-- opens a new Z.
-- @CardSettlement = the card machine settlement total typed by the cashier (U045), NULL = not entered.
CREATE PROCEDURE dbo.zf_sp_CloseZ
    @CashierId      VARCHAR(20) = NULL,
    @CardSettlement DECIMAL(18,2) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ZNo INT;

    BEGIN TRAN;
        SELECT @ZNo = ZNo FROM dbo.zf_tb_ZReport WITH (UPDLOCK, HOLDLOCK) WHERE Status = 0;
        IF @ZNo IS NULL
            THROW 51021, 'There is no open Z to close.', 1;

        DELETE dbo.zf_tb_ZReportItem WHERE ZNo = @ZNo;
        INSERT dbo.zf_tb_ZReportItem (ZNo, ItemId, Qty, Amount)
        SELECT @ZNo, it.ItemId,
               SUM(CASE WHEN i.InvType = 2 THEN -it.Qty ELSE it.Qty END),
               SUM(CASE WHEN i.InvType = 2 THEN -it.Amount ELSE it.Amount END)
        FROM dbo.zf_tb_Invoice i
        JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = i.InvoiceNo
        WHERE i.ZNo = @ZNo AND i.Status <> 9
        GROUP BY it.ItemId;

        -- rules here must match z_sp_ReconcileZReport on the back office
        UPDATE z SET
            ClosedAt     = GETDATE(),
            -- dated by the day end (U058): a Z opened the night before is on the day it is balanced; a day end
            -- before 06:00 counts for the day before, never before the day it opened (same rule as ItemApi ZDay)
            BusinessDate = CASE WHEN CAST(z.OpenedAt AS DATE) > CAST(DATEADD(HOUR, -6, GETDATE()) AS DATE)
                                THEN CAST(z.OpenedAt AS DATE) ELSE CAST(DATEADD(HOUR, -6, GETDATE()) AS DATE) END,
            CashierId    = ISNULL(@CashierId, z.CashierId),
            InvoiceCount = (SELECT COUNT(*) FROM dbo.zf_tb_Invoice WHERE ZNo = @ZNo),
            LineCount    = (SELECT COUNT(*) FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = i.InvoiceNo
                            WHERE i.ZNo = @ZNo AND i.Status <> 9),
            TotalQty     = ISNULL((SELECT SUM(Qty) FROM dbo.zf_tb_ZReportItem WHERE ZNo = @ZNo), 0),
            SalesAmount  = ISNULL((SELECT SUM(NetAmount) FROM dbo.zf_tb_Invoice WHERE ZNo = @ZNo AND Status <> 9 AND InvType = 1), 0),
            RefundAmount = ISNULL((SELECT SUM(NetAmount) FROM dbo.zf_tb_Invoice WHERE ZNo = @ZNo AND Status <> 9 AND InvType = 2), 0),
            CashAmount   = ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType = 1), 0),
            CardAmount   = ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType = 2), 0),
            OtherAmount  = ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType NOT IN (1, 2)), 0),
            -- part of OtherAmount: 5 bank transfer, 6 cheque
            BankAmount   = ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType = 5), 0),
            ChequeAmount = ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType = 6), 0),
            -- discounts given on sales (SalesAmount is after them)
            ItemDiscount = ISNULL((SELECT SUM(it.Discount)
                                   FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = i.InvoiceNo
                                   WHERE i.ZNo = @ZNo AND i.Status <> 9 AND i.InvType = 1), 0),
            BillDiscount = ISNULL((SELECT SUM(Discount) FROM dbo.zf_tb_Invoice WHERE ZNo = @ZNo AND Status <> 9 AND InvType = 1), 0),
            CardSettlement = @CardSettlement,
            Status       = 1
        FROM dbo.zf_tb_ZReport z
        WHERE z.ZNo = @ZNo;

        UPDATE dbo.zf_tb_ZReport SET NetSales = SalesAmount - RefundAmount WHERE ZNo = @ZNo;

        -- drawer cash for the cashier's count (zf_sp_GetCashSummary shows the same while the Z is open)
        UPDATE z SET
            OpeningCash = ISNULL((SELECT SUM(Amount) FROM dbo.zf_tb_CashMovement WHERE ZNo = @ZNo AND Status = 1 AND Kind = 1), 0),
            PaidIn      = ISNULL((SELECT SUM(Amount) FROM dbo.zf_tb_CashMovement WHERE ZNo = @ZNo AND Status = 1 AND Kind = 2), 0),
            PaidOut     = ISNULL((SELECT SUM(Amount) FROM dbo.zf_tb_CashMovement WHERE ZNo = @ZNo AND Status = 1 AND Kind = 3), 0)
        FROM dbo.zf_tb_ZReport z WHERE z.ZNo = @ZNo;
        UPDATE dbo.zf_tb_ZReport SET ExpectedCash = OpeningCash + CashAmount + PaidIn - PaidOut WHERE ZNo = @ZNo;
    COMMIT;

    SELECT * FROM dbo.zf_tb_ZReport WHERE ZNo = @ZNo;
END
GO

-- Header + items of a closed Z = the body of POST api/Sync/ZReport.
-- @ZNo NULL = oldest closed Z not yet reconciled.
CREATE PROCEDURE dbo.zf_sp_GetZForSubmit
    @ZNo INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @ZNo IS NULL
        SELECT TOP 1 @ZNo = ZNo FROM dbo.zf_tb_ZReport WHERE Status IN (1, 2, 4) ORDER BY ZNo;

    SELECT c.TerminalId, z.ZNo, z.BusinessDate, z.CashierId, z.OpenedAt, z.ClosedAt, z.FromSeq, z.ToSeq,
           z.InvoiceCount, z.LineCount, z.TotalQty, z.SalesAmount, z.RefundAmount, z.NetSales,
           z.CashAmount, z.CardAmount, z.OtherAmount, z.BankAmount, z.ChequeAmount, z.CardSettlement, z.Status
    FROM dbo.zf_tb_ZReport z CROSS JOIN dbo.zf_tb_Config c
    WHERE z.ZNo = @ZNo AND z.Status <> 0;

    SELECT ItemId, Qty, Amount FROM dbo.zf_tb_ZReportItem WHERE ZNo = @ZNo;
END
GO

-- Stores the back office answer: 3 reconciled, 4 mismatch (resend missing bills, then submit again).
CREATE PROCEDURE dbo.zf_sp_SetZStatus
    @ZNo    INT,
    @Status INT,
    @Note   VARCHAR(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.zf_tb_ZReport SET Status = @Status, ServerNote = @Note, SubmittedAt = GETDATE()
    WHERE ZNo = @ZNo AND Status <> 0;
END
GO

-- Applies an item/price download. @ServerTime = serverTime from GET api/Sync/Items (next "since").
-- @Full = 1: a full download (no "since" - every item of the back office, active or not). An active till item
-- that is NOT in it was removed from the back office: it is set to Status 0 (kept for old bills, not sold again).
-- An empty full download changes nothing (a back office answering with no items must not switch the till off).
CREATE PROCEDURE dbo.zf_sp_UpsertItems
    @Items       dbo.zf_tt_Item READONLY,
    @ServerTime  DATETIME,
    @Full        BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        UPDATE t SET
            RefCode = s.RefCode, Barcode = s.Barcode, Descrip = s.Descrip, Inv_Descrip = s.Inv_Descrip,
            SinhalaDescrip = s.SinhalaDescrip, OpenPrice = s.OpenPrice, MaxPrice = s.MaxPrice,
            RetailPrice = s.RetailPrice, WholesalePrice = s.WholesalePrice, SpecialPrice = s.SpecialPrice,
            IsSaleLocked = s.IsSaleLocked, NoDiscount = s.NoDiscount,
            DiscountAmount = s.DiscountAmount, DiscountPercent = s.DiscountPercent,
            QtyLevel2 = s.QtyLevel2, PriceLevel2 = s.PriceLevel2, QtyLevel3 = s.QtyLevel3, PriceLevel3 = s.PriceLevel3,
            QtyLevel4 = s.QtyLevel4, PriceLevel4 = s.PriceLevel4, Status = s.Status, UDate = s.UDate,
            CostPrice = s.CostPrice, UnitCode = s.UnitCode
        FROM dbo.zf_tb_Item t JOIN @Items s ON s.ItemId = t.ItemId;

        INSERT dbo.zf_tb_Item (ItemId, RefCode, Barcode, Descrip, Inv_Descrip, SinhalaDescrip, OpenPrice, MaxPrice,
                               RetailPrice, WholesalePrice, SpecialPrice, IsSaleLocked, NoDiscount, DiscountAmount, DiscountPercent,
                               QtyLevel2, PriceLevel2, QtyLevel3, PriceLevel3, QtyLevel4, PriceLevel4, Status, UDate, CostPrice,
                               UnitCode)
        SELECT s.ItemId, s.RefCode, s.Barcode, s.Descrip, s.Inv_Descrip, s.SinhalaDescrip, s.OpenPrice, s.MaxPrice,
               s.RetailPrice, s.WholesalePrice, s.SpecialPrice, s.IsSaleLocked, s.NoDiscount, s.DiscountAmount, s.DiscountPercent,
               s.QtyLevel2, s.PriceLevel2, s.QtyLevel3, s.PriceLevel3, s.QtyLevel4, s.PriceLevel4, s.Status, s.UDate, s.CostPrice,
               s.UnitCode
        FROM @Items s WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Item t WHERE t.ItemId = s.ItemId);

        IF @Full = 1 AND EXISTS (SELECT 1 FROM @Items)
            UPDATE t SET Status = 0, UDate = @ServerTime
            FROM dbo.zf_tb_Item t
            WHERE t.Status <> 0 AND NOT EXISTS (SELECT 1 FROM @Items s WHERE s.ItemId = t.ItemId);

        UPDATE dbo.zf_tb_Config SET LastItemSyncAt = @ServerTime WHERE Id = 1;
    COMMIT;
END
GO

-- Applies a stock download. @ServerTime = serverTime from GET api/Sync/StockBalances.
CREATE PROCEDURE dbo.zf_sp_UpsertStockBalance
    @Rows        dbo.zf_tt_StockBalance READONLY,
    @ServerTime  DATETIME
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        UPDATE t SET Qty = s.Qty, UDate = s.UDate
        FROM dbo.zf_tb_StockBalance t JOIN @Rows s ON s.ItemId = t.ItemId;

        INSERT dbo.zf_tb_StockBalance (ItemId, Qty, UDate)
        SELECT s.ItemId, s.Qty, s.UDate FROM @Rows s
        WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_StockBalance t WHERE t.ItemId = s.ItemId);

        UPDATE dbo.zf_tb_Config SET LastStockSyncAt = @ServerTime WHERE Id = 1;
    COMMIT;
END
GO

-- Applies a price link download. @ServerTime = serverTime from GET api/Sync/PriceLinks.
-- Deleted links arrive with Status 0 and stay as Status 0 (zf_sp_FindItem ignores them).
-- @Full = 1: a full download (no "since" - every ACTIVE link of this location). An active till link that is NOT in it
-- was deleted or removed in the back office: Status 0. An empty full download changes nothing.
CREATE PROCEDURE dbo.zf_sp_UpsertPriceLinks
    @Rows        dbo.zf_tt_PriceLink READONLY,
    @ServerTime  DATETIME,
    @Full        BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        UPDATE t SET ItemId = s.ItemId, RetailPrice = s.RetailPrice, WholesalePrice = s.WholesalePrice,
                     Remark = s.Remark, Status = s.Status, UDate = s.UDate, CostPrice = s.CostPrice
        FROM dbo.zf_tb_ItemPriceLink t JOIN @Rows s ON s.PriceLinkId = t.PriceLinkId;

        INSERT dbo.zf_tb_ItemPriceLink (PriceLinkId, ItemId, RetailPrice, WholesalePrice, Remark, Status, UDate, CostPrice)
        SELECT s.PriceLinkId, s.ItemId, s.RetailPrice, s.WholesalePrice, s.Remark, s.Status, s.UDate, s.CostPrice FROM @Rows s
        WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_ItemPriceLink t WHERE t.PriceLinkId = s.PriceLinkId);

        IF @Full = 1 AND EXISTS (SELECT 1 FROM @Rows)
            UPDATE t SET Status = 0, UDate = @ServerTime
            FROM dbo.zf_tb_ItemPriceLink t
            WHERE t.Status <> 0 AND NOT EXISTS (SELECT 1 FROM @Rows s WHERE s.PriceLinkId = t.PriceLinkId);

        UPDATE dbo.zf_tb_Config SET LastPriceLinkSyncAt = @ServerTime WHERE Id = 1;
    COMMIT;
END
GO

-- Profit view and discount cap for the bill on the screen (TillService POST /bill/profit, supervisor PIN only).
-- Same rule as zf_sp_SaveInvoice (zf_fn_BillLineCost). 2 result sets:
--   lines:  LineNum, UnitCost, Cost, Profit (NULL = cost unknown)
--   totals: Amount, Cost, Profit (known lines only), UnknownCostLines, DiscountBase,
--           LeftOutLines (lines the bill discount is not taken off: NoDiscount items, and items with an item discount
--           unless Till.BillDiscSkipItemDisc is 0 = "All items"), MaxDiscount (= profit, never below 0),
--           MaxDiscountPercent (of DiscountBase, rounded DOWN to 2 decimals)
CREATE PROCEDURE dbo.zf_sp_GetBillProfit
    @Items dbo.zf_tt_InvoiceItem READONLY
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @c TABLE (LineNum INT PRIMARY KEY, Amount DECIMAL(18,2), UnitCost DECIMAL(18,2), Cost DECIMAL(18,2),
                      Profit DECIMAL(18,2), InDiscountBase BIT);
    INSERT @c SELECT LineNum, Amount, UnitCost, Cost, Profit, InDiscountBase FROM dbo.zf_fn_BillLineCost(@Items);

    SELECT LineNum, UnitCost, Cost, Profit FROM @c ORDER BY LineNum;

    DECLARE @Profit DECIMAL(18,2) = ISNULL((SELECT SUM(ISNULL(Profit, 0)) FROM @c), 0),
            @Base   DECIMAL(18,2) = ISNULL((SELECT SUM(Amount) FROM @c WHERE InDiscountBase = 1), 0);
    DECLARE @Max DECIMAL(18,2) = CASE WHEN @Profit > 0 THEN @Profit ELSE 0 END;

    SELECT ISNULL((SELECT SUM(Amount) FROM @c), 0)                    AS Amount,
           ISNULL((SELECT SUM(Cost) FROM @c WHERE Cost IS NOT NULL), 0) AS Cost,
           @Profit                                                     AS Profit,
           (SELECT COUNT(*) FROM @c WHERE UnitCost IS NULL)            AS UnknownCostLines,
           @Base                                                       AS DiscountBase,
           (SELECT COUNT(*) FROM @c WHERE InDiscountBase = 0)          AS LeftOutLines,
           @Max                                                        AS MaxDiscount,
           CAST(CASE WHEN @Base > 0 AND @Max < @Base THEN FLOOR(@Max * 10000 / @Base) / 100
                     WHEN @Base > 0 THEN 100 ELSE 0 END AS DECIMAL(5,2)) AS MaxDiscountPercent;
END
GO

-- Bills of one day (newest first) for the reprint list. Voided bills are listed too (Status 9).
CREATE PROCEDURE dbo.zf_sp_GetInvoicesByDate
    @Date DATE
AS
BEGIN
    SET NOCOUNT ON;
    SELECT i.InvoiceNo, i.InvType, i.InvDate, i.CashierId, i.ZNo, i.NetAmount, i.Discount, i.Status, i.Synced,
           (SELECT COUNT(*) FROM dbo.zf_tb_InvoiceItem it WHERE it.InvoiceNo = i.InvoiceNo) AS LineCount,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.zf_tb_InvoicePayment p WHERE p.InvoiceNo = i.InvoiceNo AND p.PayType = 1), 0) AS CashAmount,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.zf_tb_InvoicePayment p WHERE p.InvoiceNo = i.InvoiceNo AND p.PayType = 2), 0) AS CardAmount,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.zf_tb_InvoicePayment p WHERE p.InvoiceNo = i.InvoiceNo AND p.PayType NOT IN (1, 2)), 0) AS OtherAmount
    FROM dbo.zf_tb_Invoice i
    WHERE i.InvDate >= @Date AND i.InvDate < DATEADD(DAY, 1, @Date)
    ORDER BY i.InvoiceSeq DESC;
END
GO

-- One bill with everything the receipt needs. 3 result sets: header (+ till code), lines (with the item's code
-- and name), payments. 51041 when there is no such bill on this till.
CREATE PROCEDURE dbo.zf_sp_GetInvoiceForPrint
    @InvoiceNo VARCHAR(30)
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Invoice WHERE InvoiceNo = @InvoiceNo)
        THROW 51041, 'Bill not found on this till.', 1;

    SELECT i.InvoiceNo, i.InvoiceSeq, i.ZNo, i.InvType, i.InvDate, i.CashierId, i.GrossAmount, i.Discount,
           i.DiscountPercent, i.NetAmount, i.Status, i.PriceType, i.Synced, c.TerminalCode,
           i.RefInvoiceNo   -- refund against a bill: the sale bill (printed on the refund receipt)
    FROM dbo.zf_tb_Invoice i CROSS JOIN dbo.zf_tb_Config c
    WHERE i.InvoiceNo = @InvoiceNo;

    SELECT it.LineNum, it.ItemId, it.Qty, it.UnitPrice, it.Discount, it.Amount, it.PriceType, it.MktPrice,
           COALESCE(it.LineDescrip, m.Inv_Descrip, m.Descrip, N'Item ' + CAST(it.ItemId AS NVARCHAR(20))) AS Name,
           COALESCE(m.Barcode, m.RefCode, CASE WHEN it.ItemId <> 0 THEN CAST(it.ItemId AS NVARCHAR(20)) END) AS Code
    FROM dbo.zf_tb_InvoiceItem it
    LEFT JOIN dbo.zf_tb_Item m ON m.ItemId = it.ItemId AND it.ItemId <> 0
    WHERE it.InvoiceNo = @InvoiceNo
    ORDER BY it.LineNum;

    SELECT LineNum, PayType, Amount, RefNo, Tendered
    FROM dbo.zf_tb_InvoicePayment WHERE InvoiceNo = @InvoiceNo ORDER BY LineNum;
END
GO

-- A sale bill as the refund screen shows it: what was sold, what was already given back, what is left.
-- 3 result sets: header (CanRefund 0 + Reason when nothing on it can be refunded), lines, the bill's payments.
-- 51041 when there is no such bill on this till — a bill is refunded on the till that made it.
CREATE PROCEDURE dbo.zf_sp_GetInvoiceForRefund
    @InvoiceNo VARCHAR(30)
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Invoice WHERE InvoiceNo = @InvoiceNo)
        THROW 51041, 'Bill not found on this till.', 1;

    -- given back so far, per line of the sale bill: refund bills and exchanges (voided bills do not count)
    DECLARE @Done TABLE (LineNum INT PRIMARY KEY, Qty DECIMAL(18,3));
    INSERT @Done (LineNum, Qty)
    SELECT LineNum, Qty FROM dbo.zf_fn_RefundDone(@InvoiceNo);

    -- only the bill's own items can be refunded (not the minus lines of an exchange on it)
    DECLARE @Left DECIMAL(18,3) = ISNULL((SELECT SUM(it.Qty - ISNULL(d.Qty, 0))
                                          FROM dbo.zf_tb_InvoiceItem it LEFT JOIN @Done d ON d.LineNum = it.LineNum
                                          WHERE it.InvoiceNo = @InvoiceNo AND it.Qty > 0), 0);

    SELECT i.InvoiceNo, i.ZNo, i.InvType, i.InvDate, i.CashierId, i.GrossAmount, i.Discount, i.DiscountPercent,
           i.NetAmount, i.Status, i.PriceType,
           ISNULL((SELECT SUM(r.NetAmount) FROM dbo.zf_tb_Invoice r
                   WHERE r.RefInvoiceNo = i.InvoiceNo AND r.InvType = 2 AND r.Status <> 9), 0)
         + ISNULL((SELECT SUM(-it.Amount) FROM dbo.zf_tb_Invoice r
                   JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = r.InvoiceNo
                   WHERE r.RefInvoiceNo = i.InvoiceNo AND r.InvType = 1 AND r.Status <> 9 AND it.Qty < 0), 0) AS RefundedAmount,
           CAST(CASE WHEN i.InvType = 1 AND i.Status = 1 AND @Left > 0 THEN 1 ELSE 0 END AS BIT) AS CanRefund,
           CASE WHEN i.InvType <> 1 THEN N'This is a refund bill - it cannot be refunded.'
                WHEN i.Status <> 1  THEN N'This bill was voided - it cannot be refunded.'
                WHEN @Left <= 0     THEN N'Everything on this bill was already refunded.' END AS Reason
    FROM dbo.zf_tb_Invoice i
    WHERE i.InvoiceNo = @InvoiceNo;

    SELECT it.LineNum, it.ItemId, it.Qty, it.UnitPrice, it.Discount, it.Amount, it.PriceType,
           COALESCE(it.LineDescrip, m.Inv_Descrip, m.Descrip, N'Item ' + CAST(it.ItemId AS NVARCHAR(20))) AS Name,
           COALESCE(m.Barcode, m.RefCode, CASE WHEN it.ItemId <> 0 THEN CAST(it.ItemId AS NVARCHAR(20)) END) AS Code,
           m.UnitCode,
           CAST(ISNULL(d.Qty, 0) AS DECIMAL(18,3))          AS RefundedQty,
           CAST(it.Qty - ISNULL(d.Qty, 0) AS DECIMAL(18,3)) AS LeftQty
    FROM dbo.zf_tb_InvoiceItem it
    LEFT JOIN @Done d ON d.LineNum = it.LineNum
    LEFT JOIN dbo.zf_tb_Item m ON m.ItemId = it.ItemId AND it.ItemId <> 0
    WHERE it.InvoiceNo = @InvoiceNo AND it.Qty > 0
    ORDER BY it.LineNum;

    SELECT LineNum, PayType, Amount, RefNo
    FROM dbo.zf_tb_InvoicePayment WHERE InvoiceNo = @InvoiceNo ORDER BY LineNum;
END
GO

-- Refund against the original bill. The page sends only WHICH lines and HOW MUCH of each (@Lines); the price,
-- the discounts and the amount come from the sale bill, never from the page.
--   - Only a completed sale bill of THIS till. A line can never give back more than was sold on it minus what
--     earlier refunds of the same bill already gave back (51066) — no PIN lifts that.
--   - Line: the sale's UnitPrice; its line discount in proportion to the quantity (the last part of a line takes
--     what is left of the discount).
--   - Bill discount of the sale: given back in proportion to the refunded line amounts, of the lines it was taken
--     off only (InDiscBase - not NoDiscount items or, with Till.BillDiscSkipItemDisc, item discount lines); the
--     refund that brings the last of the bill back takes what is left, so the refunds of a bill add up to what the
--     customer paid.
--   - Saved by zf_sp_SaveInvoice as a normal refund bill (InvType 2: own number, open Z, upload, stock comes back
--     on the back office) with ONE payment of the whole amount (@PayType / @RefNo), then marked with
--     RefInvoiceNo / RefLineNum. UnitCost and MktPrice are the sale's, so the profit taken back is the profit made.
--   - @CheckOnly 1: nothing is saved — the same checks and amounts, for the screen before the cashier confirms.
-- 2 result sets: totals (InvoiceNo NULL when @CheckOnly), refund lines.
CREATE PROCEDURE dbo.zf_sp_SaveBillRefund
    @RefInvoiceNo VARCHAR(30),
    @CashierId    VARCHAR(20) = NULL,
    @PayType      INT = 1,              -- how the money goes back: 1 cash, 2 card, 3 credit, 4 voucher, 5 bank transfer, 6 cheque
    @RefNo        VARCHAR(30) = NULL,
    @Lines        dbo.zf_tt_RefundLine READONLY,
    @CheckOnly    BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @InvoiceNo VARCHAR(30), @InvType INT, @Status INT, @BillDiscount DECIMAL(18,2), @BillLines DECIMAL(18,2),
            @Sub DECIMAL(18,2), @SubBase DECIMAL(18,2), @Discount DECIMAL(18,2), @Net DECIMAL(18,2), @GivenBack DECIMAL(18,2), @AllBack BIT,
            @Msg NVARCHAR(400);
    DECLARE @Items dbo.zf_tt_InvoiceItem, @Payments dbo.zf_tt_InvoicePayment;
    DECLARE @Map  TABLE (LineNum INT PRIMARY KEY, RefLineNum INT NOT NULL);
    DECLARE @Done TABLE (LineNum INT PRIMARY KEY, Qty DECIMAL(18,3), Discount DECIMAL(18,2));

    IF NOT EXISTS (SELECT 1 FROM @Lines)
        THROW 51061, 'Pick at least one line to refund.', 1;
    IF EXISTS (SELECT 1 FROM @Lines WHERE Qty <= 0)
        THROW 51062, 'Refund quantity must be above 0.', 1;
    IF @PayType NOT IN (1, 2, 3, 4, 5, 6)
        THROW 51067, 'Payment type must be 1 cash, 2 card, 3 credit, 4 voucher, 5 bank transfer or 6 cheque.', 1;

    BEGIN TRAN;
        -- the sale bill stays locked until the refund is saved: two refunds of one bill can't both pass the check
        SELECT @InvType = InvType, @Status = Status, @BillDiscount = Discount
        FROM dbo.zf_tb_Invoice WITH (UPDLOCK, HOLDLOCK) WHERE InvoiceNo = @RefInvoiceNo;

        IF @InvType IS NULL
            THROW 51041, 'Bill not found on this till.', 1;
        IF @InvType <> 1
            THROW 51063, 'This is a refund bill - it cannot be refunded.', 1;
        IF @Status <> 1
            THROW 51064, 'This bill was voided - it cannot be refunded.', 1;
        IF EXISTS (SELECT 1 FROM @Lines l
                   WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_InvoiceItem it
                                     WHERE it.InvoiceNo = @RefInvoiceNo AND it.LineNum = l.RefLineNum AND it.Qty > 0))
            THROW 51065, 'A picked line is not on this bill. Scan the bill again.', 1;

        -- refund bills AND exchanges (items brought back on a later sale) count as given back
        INSERT @Done (LineNum, Qty, Discount)
        SELECT LineNum, Qty, Discount FROM dbo.zf_fn_RefundDone(@RefInvoiceNo);

        -- never more than was sold on the line minus what was already given back
        SELECT TOP 1 @Msg = COALESCE(it.LineDescrip, m.Inv_Descrip, m.Descrip, N'Line ' + CAST(it.LineNum AS NVARCHAR(10)))
               + CASE WHEN it.Qty - ISNULL(d.Qty, 0) <= 0 THEN N' was already refunded in full.'
                      ELSE N': only ' + CONVERT(NVARCHAR(30), CAST(it.Qty - ISNULL(d.Qty, 0) AS DECIMAL(18,3)))
                           + N' left to refund (sold ' + CONVERT(NVARCHAR(30), it.Qty)
                           + N', already refunded ' + CONVERT(NVARCHAR(30), CAST(ISNULL(d.Qty, 0) AS DECIMAL(18,3))) + N').' END
        FROM @Lines l
        JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = @RefInvoiceNo AND it.LineNum = l.RefLineNum
        LEFT JOIN @Done d ON d.LineNum = it.LineNum
        LEFT JOIN dbo.zf_tb_Item m ON m.ItemId = it.ItemId AND it.ItemId <> 0
        WHERE l.Qty > it.Qty - ISNULL(d.Qty, 0)
        ORDER BY l.RefLineNum;
        IF @Msg IS NOT NULL
            THROW 51066, @Msg, 1;

        INSERT @Map (LineNum, RefLineNum)
        SELECT ROW_NUMBER() OVER (ORDER BY RefLineNum), RefLineNum FROM @Lines;

        INSERT @Items (LineNum, ItemId, Qty, UnitPrice, Discount, Amount, LineDescrip, PriceType, PriceLinkId)
        SELECT mp.LineNum, it.ItemId, l.Qty, it.UnitPrice, x.Discount, ROUND(l.Qty * it.UnitPrice, 2) - x.Discount,
               CASE WHEN it.ItemId = 0 THEN it.LineDescrip END, it.PriceType, it.PriceLinkId
        FROM @Map mp
        JOIN @Lines l ON l.RefLineNum = mp.RefLineNum
        JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = @RefInvoiceNo AND it.LineNum = l.RefLineNum
        LEFT JOIN @Done d ON d.LineNum = it.LineNum
        CROSS APPLY (SELECT CAST(CASE WHEN l.Qty < it.Qty - ISNULL(d.Qty, 0) THEN ROUND(it.Discount * l.Qty / it.Qty, 2)
                                      WHEN it.Discount > ISNULL(d.Discount, 0) THEN it.Discount - ISNULL(d.Discount, 0)
                                      ELSE 0 END AS DECIMAL(18,2)) AS Discount) x;

        -- the bill discount comes back only with the lines it was taken off (InDiscBase; NULL = older bill, all lines)
        SELECT @Sub = SUM(i.Amount), @SubBase = SUM(CASE WHEN ISNULL(it.InDiscBase, 1) = 1 THEN i.Amount ELSE 0 END)
        FROM @Items i
        JOIN @Map mp ON mp.LineNum = i.LineNum
        JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = @RefInvoiceNo AND it.LineNum = mp.RefLineNum;
        SELECT @BillLines = SUM(Amount) FROM dbo.zf_tb_InvoiceItem
        WHERE InvoiceNo = @RefInvoiceNo AND Qty > 0 AND ISNULL(InDiscBase, 1) = 1;
        IF ISNULL(@BillLines, 0) <= 0   -- no line in the base (a discount typed as an amount): all lines share it
        BEGIN
            SELECT @BillLines = SUM(Amount) FROM dbo.zf_tb_InvoiceItem WHERE InvoiceNo = @RefInvoiceNo AND Qty > 0;
            SET @SubBase = @Sub;
        END
        SELECT @GivenBack = Amount FROM dbo.zf_fn_RefundBillDiscountBack(@RefInvoiceNo);
        SET @AllBack = CASE WHEN EXISTS (SELECT 1 FROM dbo.zf_tb_InvoiceItem it
                                         LEFT JOIN @Done d ON d.LineNum = it.LineNum
                                         LEFT JOIN @Lines l ON l.RefLineNum = it.LineNum
                                         WHERE it.InvoiceNo = @RefInvoiceNo AND it.Qty > 0
                                           AND it.Qty - ISNULL(d.Qty, 0) - ISNULL(l.Qty, 0) > 0)
                            THEN 0 ELSE 1 END;

        SET @Discount = CASE WHEN @BillDiscount <= 0 OR @BillLines <= 0 THEN 0
                             WHEN @AllBack = 1 THEN @BillDiscount - @GivenBack
                             ELSE ROUND(@BillDiscount * @SubBase / @BillLines, 2) END;
        IF @Discount < 0 SET @Discount = 0;
        IF @Discount > @SubBase SET @Discount = @SubBase;
        SET @Net = @Sub - @Discount;

        IF @CheckOnly = 0
        BEGIN
            INSERT @Payments (LineNum, PayType, Amount, RefNo, Tendered) VALUES (1, @PayType, @Net, @RefNo, NULL);

            EXEC dbo.zf_sp_SaveInvoice @InvType = 2, @PriceType = 1, @CashierId = @CashierId, @Discount = @Discount,
                                       @Items = @Items, @Payments = @Payments, @InvoiceNo = @InvoiceNo OUTPUT;

            UPDATE dbo.zf_tb_Invoice SET RefInvoiceNo = @RefInvoiceNo WHERE InvoiceNo = @InvoiceNo;

            UPDATE r SET RefLineNum = mp.RefLineNum, UnitCost = o.UnitCost, MktPrice = o.MktPrice
            FROM dbo.zf_tb_InvoiceItem r
            JOIN @Map mp ON mp.LineNum = r.LineNum
            JOIN dbo.zf_tb_InvoiceItem o ON o.InvoiceNo = @RefInvoiceNo AND o.LineNum = mp.RefLineNum
            WHERE r.InvoiceNo = @InvoiceNo;
        END
    COMMIT;

    SELECT @InvoiceNo AS InvoiceNo, @RefInvoiceNo AS RefInvoiceNo, @Sub AS LinesAmount, @Discount AS Discount, @Net AS NetAmount;

    SELECT mp.RefLineNum, i.LineNum, i.ItemId,
           COALESCE(i.LineDescrip, m.Inv_Descrip, m.Descrip, N'Item ' + CAST(i.ItemId AS NVARCHAR(20))) AS Name,
           i.Qty, i.UnitPrice, i.Discount, i.Amount
    FROM @Items i
    JOIN @Map mp ON mp.LineNum = i.LineNum
    LEFT JOIN dbo.zf_tb_Item m ON m.ItemId = i.ItemId AND i.ItemId <> 0
    ORDER BY i.LineNum;
END
GO

-- Records a cash drawer opening: @Kind 1 after a bill paid in cash, 2 No Sale, 3 opening cash, 4 paid in, 5 paid out.
-- Rows are never changed.
CREATE PROCEDURE dbo.zf_sp_LogDrawer
    @Kind      INT,
    @InvoiceNo VARCHAR(30) = NULL,
    @CashierId VARCHAR(20) = NULL,
    @Reason    NVARCHAR(100) = NULL,
    @Opened    BIT = 1
AS
BEGIN
    SET NOCOUNT ON;
    IF @Kind NOT BETWEEN 1 AND 5
        THROW 51042, 'Drawer Kind must be 1 bill, 2 No Sale, 3 opening cash, 4 paid in or 5 paid out.', 1;
    INSERT dbo.zf_tb_DrawerLog (Kind, InvoiceNo, CashierId, Reason, Opened)
    VALUES (@Kind, @InvoiceNo, @CashierId, NULLIF(LTRIM(RTRIM(@Reason)), N''), @Opened);
END
GO

-- Opening cash / paid in / paid out (zf_tb_CashMovement) into the open Z — opens a Z when none is open, so the float
-- can be entered before the first bill. Opening cash: one per Z; typed again before the Z's first bill it replaces the
-- old one (Status 9), after a bill it is refused (51051 — use paid in / paid out). Paid out needs a reason.
-- Paid out can't take more cash than the drawer should hold (51054). Returns the new row.
CREATE PROCEDURE dbo.zf_sp_AddCashMovement
    @Kind      INT,
    @Amount    DECIMAL(18,2),
    @Reason    NVARCHAR(100) = NULL,
    @CashierId VARCHAR(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ZNo INT, @MoveId INT, @Msg NVARCHAR(200);
    SET @Reason = NULLIF(LTRIM(RTRIM(@Reason)), N'');

    IF @Kind NOT IN (1, 2, 3)
        THROW 51050, 'Kind must be 1 (opening cash), 2 (paid in) or 3 (paid out).', 1;
    IF @Amount IS NULL OR @Amount <= 0
        THROW 51052, 'Enter an amount above 0.', 1;
    IF @Kind = 3 AND @Reason IS NULL
        THROW 51053, 'Enter a reason for the paid out.', 1;

    BEGIN TRAN;
        EXEC dbo.zf_sp_OpenZ @CashierId = @CashierId, @ZNo = @ZNo OUTPUT, @Silent = 1;

        IF @Kind = 1 AND EXISTS (SELECT 1 FROM dbo.zf_tb_CashMovement WITH (UPDLOCK, HOLDLOCK) WHERE ZNo = @ZNo AND Kind = 1 AND Status = 1)
        BEGIN
            IF EXISTS (SELECT 1 FROM dbo.zf_tb_Invoice WHERE ZNo = @ZNo)
            BEGIN
                SET @Msg = N'Opening cash for Z ' + CAST(@ZNo AS NVARCHAR(10)) + N' is already entered and bills are made. Use Paid In or Paid Out.';
                THROW 51051, @Msg, 1;
            END
            UPDATE dbo.zf_tb_CashMovement SET Status = 9, Synced = 0 WHERE ZNo = @ZNo AND Kind = 1 AND Status = 1;
        END

        IF @Kind = 3
        BEGIN
            DECLARE @InDrawer DECIMAL(18,2) =
                  ISNULL((SELECT SUM(CASE Kind WHEN 3 THEN -Amount ELSE Amount END) FROM dbo.zf_tb_CashMovement
                          WHERE ZNo = @ZNo AND Status = 1), 0)
                + ISNULL((SELECT SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END)
                          FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                          WHERE i.ZNo = @ZNo AND i.Status <> 9 AND p.PayType = 1), 0);
            IF @Amount > @InDrawer
            BEGIN
                SET @Msg = N'Paid out is more than the cash in the drawer (Rs ' + CONVERT(NVARCHAR(30), @InDrawer) + N').';
                THROW 51054, @Msg, 1;
            END
        END

        INSERT dbo.zf_tb_CashMovement (ZNo, Kind, Amount, Reason, CashierId)
        VALUES (@ZNo, @Kind, @Amount, @Reason, @CashierId);
        SET @MoveId = SCOPE_IDENTITY();
    COMMIT;

    SELECT MoveId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt FROM dbo.zf_tb_CashMovement WHERE MoveId = @MoveId;
END
GO

-- Oldest cash movements (opening cash, paid in, paid out) not sent yet - the body of POST api/Sync/CashMovements.
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedCashMovements
    @Top INT = 100
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (@Top) MoveId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt, Status
    FROM dbo.zf_tb_CashMovement WHERE Synced = 0 ORDER BY MoveId;
END
GO

-- A row whose Status changed while it was on its way (opening cash replaced) stays unsent and goes again.
CREATE PROCEDURE dbo.zf_sp_MarkCashMovementsSynced
    @Rows dbo.zf_tt_CashMoveSent READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE m SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_CashMovement m JOIN @Rows r ON r.MoveId = m.MoveId AND r.Status = m.Status;
END
GO

-- Records lines taken off a bill before payment (zf_tb_VoidLog). Returns one row: GroupNo, Lines.
CREATE PROCEDURE dbo.zf_sp_LogVoid
    @Kind      INT,
    @CashierId VARCHAR(20) = NULL,
    @Refund    BIT = 0,
    @Lines     dbo.zf_tt_VoidLine READONLY
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ZNo INT, @GroupNo INT, @Now DATETIME;
    DECLARE @Ids TABLE (VoidId INT NOT NULL);
    IF @Kind NOT IN (1, 2, 3)
        RAISERROR(N'%s', 16, 1, N'Void Kind must be 1 (line), 2 (bill) or 3 (qty made smaller).');
    IF NOT EXISTS (SELECT 1 FROM @Lines)
        RAISERROR(N'%s', 16, 1, N'No lines to log.');
    IF EXISTS (SELECT 1 FROM @Lines WHERE Qty <= 0)
        RAISERROR(N'%s', 16, 1, N'Void qty must be above 0.');

    SET @Now = GETDATE();
    SELECT @ZNo = ZNo FROM dbo.zf_tb_ZReport WHERE Status = 0;

    BEGIN TRAN;
        INSERT dbo.zf_tb_VoidLog (GroupNo, LoggedAt, Kind, ZNo, CashierId, Refund, ItemId, Descrip, Qty, UnitPrice, Amount)
        OUTPUT inserted.VoidId INTO @Ids (VoidId)
        SELECT 0, @Now, @Kind, @ZNo, @CashierId, ISNULL(@Refund, 0), ItemId, LEFT(Descrip, 100), Qty, UnitPrice, Amount
        FROM @Lines ORDER BY LineNum;

        SELECT @GroupNo = MIN(VoidId) FROM @Ids;
        UPDATE v SET GroupNo = @GroupNo FROM dbo.zf_tb_VoidLog v JOIN @Ids i ON i.VoidId = v.VoidId;
    COMMIT;

    SELECT @GroupNo AS GroupNo, (SELECT COUNT(*) FROM @Ids) AS Lines;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0
        BEGIN
            IF XACT_STATE() <> 0 ROLLBACK;
        END
        ELSE
        BEGIN
            WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT;
        END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO

-- Oldest void lines not sent yet (POST api/Sync/TillLog).
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedVoidLog
    @Top INT = 100
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (@Top) VoidId, GroupNo, LoggedAt, Kind, ZNo, CashierId, Refund, ItemId, Descrip, Qty, UnitPrice, Amount
    FROM dbo.zf_tb_VoidLog WHERE Synced = 0 ORDER BY VoidId;
END
GO

CREATE PROCEDURE dbo.zf_sp_MarkVoidLogSynced
    @Ids dbo.zf_tt_LogId READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE v SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_VoidLog v JOIN @Ids i ON i.Id = v.VoidId;
END
GO

-- Oldest drawer openings not sent yet (POST api/Sync/TillLog).
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedDrawerLog
    @Top INT = 100
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (@Top) DrawerLogId, OpenedAt, Kind, InvoiceNo, CashierId, Reason, Opened
    FROM dbo.zf_tb_DrawerLog WHERE Synced = 0 ORDER BY DrawerLogId;
END
GO

CREATE PROCEDURE dbo.zf_sp_MarkDrawerLogSynced
    @Ids dbo.zf_tt_LogId READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE d SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_DrawerLog d JOIN @Ids i ON i.Id = d.DrawerLogId;
END
GO

-- Saves the bill on the screen (whole bill each time: header + every line). Returns one row: Saved, Status.
-- Saved 0 = not saved: the bill is already closed (Status <> 0, e.g. a save that arrived after Pay), or a newer save
-- (higher SaveSeq) is already stored.
CREATE PROCEDURE dbo.zf_sp_SaveDraftBill
    @DraftKey        UNIQUEIDENTIFIER,
    @SaveSeq         INT,
    @CashierId       VARCHAR(20) = NULL,
    @InvType         INT = 1,
    @PriceType       INT = 1,
    @Discount        DECIMAL(18,2) = 0,
    @DiscountPercent DECIMAL(5,2) = NULL,
    @PageState       NVARCHAR(MAX) = NULL,
    @Items           dbo.zf_tt_DraftItem READONLY
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIME, @Status INT, @Seq INT, @Lines INT, @Net DECIMAL(18,2);
    IF NOT EXISTS (SELECT 1 FROM @Items)
        RAISERROR(N'%s', 16, 1, N'A draft bill needs at least one line - close it instead.');
    IF @InvType NOT IN (1, 2) OR @PriceType NOT IN (1, 2)
        RAISERROR(N'%s', 16, 1, N'InvType and PriceType must be 1 or 2.');

    SET @Now = GETDATE();
    SELECT @Lines = COUNT(*), @Net = ISNULL(SUM(Amount), 0) - ISNULL(@Discount, 0) FROM @Items;

    BEGIN TRAN;
        SELECT @Status = Status, @Seq = SaveSeq
        FROM dbo.zf_tb_DraftBill WITH (UPDLOCK, HOLDLOCK) WHERE DraftKey = @DraftKey;

        IF @Status IS NOT NULL AND (@Status <> 0 OR @Seq >= @SaveSeq)
        BEGIN
            COMMIT;
            SELECT CAST(0 AS BIT) AS Saved, @Status AS Status;
            RETURN 0;
        END

        IF @Status IS NULL
        BEGIN
            -- closed bills are kept 7 days (a late save can't open them again), then go
            DELETE FROM dbo.zf_tb_DraftBill WHERE Status <> 0 AND ClosedAt < DATEADD(DAY, -7, @Now);
            INSERT dbo.zf_tb_DraftBill (DraftKey, SaveSeq, Status, CashierId, InvType, PriceType, Discount, DiscountPercent,
                                        LineCount, NetAmount, PageState, StartedAt, SavedAt)
            VALUES (@DraftKey, @SaveSeq, 0, @CashierId, @InvType, @PriceType, ISNULL(@Discount, 0), @DiscountPercent,
                    @Lines, @Net, @PageState, @Now, @Now);
        END
        ELSE
        BEGIN
            UPDATE dbo.zf_tb_DraftBill
            SET SaveSeq = @SaveSeq, CashierId = @CashierId, InvType = @InvType, PriceType = @PriceType,
                Discount = ISNULL(@Discount, 0), DiscountPercent = @DiscountPercent, LineCount = @Lines, NetAmount = @Net,
                PageState = @PageState, SavedAt = @Now
            WHERE DraftKey = @DraftKey;
            DELETE FROM dbo.zf_tb_DraftBillItem WHERE DraftKey = @DraftKey;
        END

        INSERT dbo.zf_tb_DraftBillItem (DraftKey, LineNum, ItemId, PriceLinkId, PriceType, Qty, UnitPrice, Discount, Amount,
                                        LineDescrip, Name)
        SELECT @DraftKey, LineNum, ItemId, PriceLinkId, ISNULL(PriceType, @PriceType), Qty, UnitPrice, Discount, Amount,
               LEFT(LineDescrip, 50), LEFT(Name, 100)
        FROM @Items;
    COMMIT;

    SELECT CAST(1 AS BIT) AS Saved, 0 AS Status;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0
        BEGIN
            IF XACT_STATE() <> 0 ROLLBACK;
        END
        ELSE
        BEGIN
            -- called inside the caller's transaction: give its level back, the caller's CATCH rolls back
            WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT;
        END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO
-- Ends the bill on the screen: @Status 1 paid (@InvoiceNo), 2 suspended (@SuspendId), 3 cleared. TillService calls it
-- in the same transaction as zf_sp_SaveInvoice / zf_sp_SuspendBill. A bill never saved as a draft gets a closed row
-- (so a save still on its way can't open it). An abandoned bill taken back gets its end (sent again).
CREATE PROCEDURE dbo.zf_sp_CloseDraftBill
    @DraftKey  UNIQUEIDENTIFIER,
    @Status    INT,
    @InvoiceNo VARCHAR(30) = NULL,
    @SuspendId INT = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIME;
    IF @Status NOT IN (1, 2, 3)
        RAISERROR(N'%s', 16, 1, N'Draft Status must be 1 (paid), 2 (suspended) or 3 (cleared).');
    SET @Now = GETDATE();

    BEGIN TRAN;
        UPDATE dbo.zf_tb_DraftBill WITH (UPDLOCK, HOLDLOCK)
        SET Status = @Status, ClosedAt = @Now, InvoiceNo = @InvoiceNo, SuspendId = @SuspendId
        WHERE DraftKey = @DraftKey AND Status = 0;

        IF @@ROWCOUNT > 0
        BEGIN
            DELETE FROM dbo.zf_tb_DraftBillItem WHERE DraftKey = @DraftKey;
            UPDATE dbo.zf_tb_AbandonedBill
            SET FinalStatus = @Status, FinalAt = @Now, InvoiceNo = @InvoiceNo, SuspendId = @SuspendId, Synced = 0
            WHERE DraftKey = @DraftKey AND FinalStatus IS NULL;
        END
        ELSE IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_DraftBill WHERE DraftKey = @DraftKey)
            INSERT dbo.zf_tb_DraftBill (DraftKey, SaveSeq, Status, InvType, PriceType, Discount, LineCount, NetAmount,
                                        StartedAt, SavedAt, ClosedAt, InvoiceNo, SuspendId)
            VALUES (@DraftKey, 0, @Status, 1, 1, 0, 0, 0, @Now, @Now, @Now, @InvoiceNo, @SuspendId);
    COMMIT;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0
        BEGIN
            IF XACT_STATE() <> 0 ROLLBACK;
        END
        ELSE
        BEGIN
            -- called inside the caller's transaction: give its level back, the caller's CATCH rolls back
            WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT;
        END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO
-- Bills left open on this till (the billing page asks when it starts), newest first. FirstItems = a short preview.
CREATE PROCEDURE dbo.zf_sp_GetOpenDraftBills
AS
BEGIN
    SET NOCOUNT ON;
    SELECT d.DraftKey, d.CashierId, d.InvType, d.PriceType, d.LineCount, d.NetAmount, d.StartedAt, d.SavedAt, d.Recovered,
           STUFF((SELECT TOP 3 N', ' + ISNULL(l.Name, ISNULL(l.LineDescrip, N'Item ' + CAST(l.ItemId AS NVARCHAR(10))))
                  FROM dbo.zf_tb_DraftBillItem l
                  WHERE l.DraftKey = d.DraftKey
                  ORDER BY l.LineNum
                  FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, N'') AS FirstItems
    FROM dbo.zf_tb_DraftBill d
    WHERE d.Status = 0 AND d.LineCount > 0
    ORDER BY d.SavedAt DESC;
END
GO
-- Copies an open draft into zf_tb_AbandonedBill (+ its lines) as it is now. Called by zf_sp_RecoverDraftBill and
-- zf_sp_DiscardDraftBill inside their transaction. Returns the new AbandonId in @AbandonId.
CREATE PROCEDURE dbo.zf_sp_LogAbandonedBill
    @DraftKey  UNIQUEIDENTIFIER,
    @FoundBy   VARCHAR(20) = NULL,
    @Outcome   INT,
    @Reason    NVARCHAR(100) = NULL,
    @AbandonId INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Now DATETIME, @ZNo INT;
    SET @Now = GETDATE();
    SELECT @ZNo = ZNo FROM dbo.zf_tb_ZReport WHERE Status = 0;

    INSERT dbo.zf_tb_AbandonedBill (DraftKey, ZNo, CashierId, InvType, LineCount, NetAmount, StartedAt, LastSavedAt,
                                    FoundAt, FoundBy, Outcome, Reason, FinalStatus, FinalAt)
    SELECT DraftKey, @ZNo, CashierId, InvType, LineCount, NetAmount, StartedAt, SavedAt,
           @Now, @FoundBy, @Outcome, LEFT(@Reason, 100),
           CASE WHEN @Outcome = 2 THEN 8 END, CASE WHEN @Outcome = 2 THEN @Now END
    FROM dbo.zf_tb_DraftBill WHERE DraftKey = @DraftKey;
    SET @AbandonId = SCOPE_IDENTITY();

    INSERT dbo.zf_tb_AbandonedBillItem (AbandonId, LineNum, ItemId, Descrip, Qty, UnitPrice, Discount, Amount)
    SELECT @AbandonId, LineNum, ItemId, ISNULL(Name, LineDescrip), Qty, UnitPrice, Discount, Amount
    FROM dbo.zf_tb_DraftBillItem WHERE DraftKey = @DraftKey;
END
GO
-- Takes a bill found open after a restart back to the screen: it is logged as abandoned (Outcome 1) and stays open
-- (same DraftKey, the page goes on saving it). 2 result sets like zf_sp_RecallSuspendedBill: the header (with
-- SaveSeq and PageState), then the lines with ItemFound / the item's current name.
CREATE PROCEDURE dbo.zf_sp_RecoverDraftBill
    @DraftKey  UNIQUEIDENTIFIER,
    @CashierId VARCHAR(20) = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @AbandonId INT;
    BEGIN TRAN;
        UPDATE dbo.zf_tb_DraftBill WITH (UPDLOCK, HOLDLOCK)
        SET Recovered = Recovered + 1
        WHERE DraftKey = @DraftKey AND Status = 0 AND LineCount > 0;
        IF @@ROWCOUNT = 0
            RAISERROR(N'%s', 16, 1, N'This bill is no longer open - it was already taken back, paid or thrown away.');

        EXEC dbo.zf_sp_LogAbandonedBill @DraftKey, @CashierId, 1, NULL, @AbandonId OUTPUT;
    COMMIT;

    SELECT DraftKey, SaveSeq, CashierId, InvType, PriceType, Discount, DiscountPercent, LineCount, NetAmount,
           StartedAt, SavedAt, PageState, @AbandonId AS AbandonId
    FROM dbo.zf_tb_DraftBill WHERE DraftKey = @DraftKey;

    SELECT l.LineNum, l.ItemId, l.PriceLinkId, l.PriceType, l.Qty, l.UnitPrice, l.Discount, l.Amount, l.LineDescrip,
           CAST(CASE WHEN l.ItemId = 0 OR i.Status = 1 THEN 1 ELSE 0 END AS BIT) AS ItemFound,
           ISNULL(l.Name, ISNULL(l.LineDescrip, ISNULL(i.Inv_Descrip, i.Descrip))) AS Name
    FROM dbo.zf_tb_DraftBillItem l
    LEFT JOIN dbo.zf_tb_Item i ON i.ItemId = l.ItemId AND l.ItemId <> 0
    WHERE l.DraftKey = @DraftKey
    ORDER BY l.LineNum;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0
        BEGIN
            IF XACT_STATE() <> 0 ROLLBACK;
        END
        ELSE
        BEGIN
            -- called inside the caller's transaction: give its level back, the caller's CATCH rolls back
            WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT;
        END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO
-- Throws away a bill found open after a restart (supervisor PIN in TillService): logged as abandoned (Outcome 2,
-- FinalStatus 8) with the reason, the draft is closed (Status 8). Returns one row: AbandonId.
CREATE PROCEDURE dbo.zf_sp_DiscardDraftBill
    @DraftKey  UNIQUEIDENTIFIER,
    @CashierId VARCHAR(20) = NULL,
    @Reason    NVARCHAR(100) = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @AbandonId INT;
    BEGIN TRAN;
        IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_DraftBill WITH (UPDLOCK, HOLDLOCK) WHERE DraftKey = @DraftKey AND Status = 0)
            RAISERROR(N'%s', 16, 1, N'This bill is no longer open - it was already taken back, paid or thrown away.');

        EXEC dbo.zf_sp_LogAbandonedBill @DraftKey, @CashierId, 2, @Reason, @AbandonId OUTPUT;

        UPDATE dbo.zf_tb_DraftBill SET Status = 8, ClosedAt = GETDATE() WHERE DraftKey = @DraftKey;
        DELETE FROM dbo.zf_tb_DraftBillItem WHERE DraftKey = @DraftKey;
    COMMIT;

    SELECT @AbandonId AS AbandonId;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0
        BEGIN
            IF XACT_STATE() <> 0 ROLLBACK;
        END
        ELSE
        BEGIN
            -- called inside the caller's transaction: give its level back, the caller's CATCH rolls back
            WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT;
        END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO
-- Oldest abandoned bills not sent yet (POST api/Sync/AbandonedBills). 2 result sets: the bills, then their lines.
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedAbandonedBills
    @Top INT = 50
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Ids TABLE (AbandonId INT NOT NULL PRIMARY KEY);
    INSERT @Ids (AbandonId)
    SELECT TOP (@Top) AbandonId FROM dbo.zf_tb_AbandonedBill WHERE Synced = 0 ORDER BY AbandonId;

    SELECT a.AbandonId, a.DraftKey, a.ZNo, a.CashierId, a.InvType, a.LineCount, a.NetAmount, a.StartedAt, a.LastSavedAt,
           a.FoundAt, a.FoundBy, a.Outcome, a.Reason, a.FinalStatus, a.FinalAt, a.InvoiceNo, a.SuspendId
    FROM dbo.zf_tb_AbandonedBill a JOIN @Ids i ON i.AbandonId = a.AbandonId
    ORDER BY a.AbandonId;

    SELECT l.AbandonId, l.LineNum, l.ItemId, l.Descrip, l.Qty, l.UnitPrice, l.Discount, l.Amount
    FROM dbo.zf_tb_AbandonedBillItem l JOIN @Ids i ON i.AbandonId = l.AbandonId
    ORDER BY l.AbandonId, l.LineNum;
END
GO
-- A row whose FinalStatus changed while it was on its way (the bill was paid meanwhile) stays unsent and goes again.
CREATE PROCEDURE dbo.zf_sp_MarkAbandonedBillsSynced
    @Rows dbo.zf_tt_AbandonSent READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE a SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_AbandonedBill a
    JOIN @Rows r ON r.AbandonId = a.AbandonId AND ISNULL(r.FinalStatus, -1) = ISNULL(a.FinalStatus, -1);
END
GO

-- Drawer cash of the open Z (same rules as zf_sp_CloseZ). 2 result sets: the totals (no rows when no Z is open),
-- then the Z's movements (replaced opening cash included, Status 9).
CREATE PROCEDURE dbo.zf_sp_GetCashSummary
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ZNo INT = (SELECT MAX(ZNo) FROM dbo.zf_tb_ZReport WHERE Status = 0);

    SELECT z.ZNo, z.OpenedAt, t.OpeningCash, t.HasOpeningCash, t.PaidIn, t.PaidOut, c.CashSales,
           t.OpeningCash + c.CashSales + t.PaidIn - t.PaidOut AS ExpectedCash
    FROM dbo.zf_tb_ZReport z
    CROSS APPLY (SELECT ISNULL(SUM(CASE WHEN Kind = 1 THEN Amount END), 0) AS OpeningCash,
                        CAST(ISNULL(MAX(CASE WHEN Kind = 1 THEN 1 ELSE 0 END), 0) AS BIT) AS HasOpeningCash,
                        ISNULL(SUM(CASE WHEN Kind = 2 THEN Amount END), 0) AS PaidIn,
                        ISNULL(SUM(CASE WHEN Kind = 3 THEN Amount END), 0) AS PaidOut
                 FROM dbo.zf_tb_CashMovement WHERE ZNo = z.ZNo AND Status = 1) t
    CROSS APPLY (SELECT ISNULL(SUM(CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END), 0) AS CashSales
                 FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                 WHERE i.ZNo = z.ZNo AND i.Status <> 9 AND p.PayType = 1) c
    WHERE z.ZNo = @ZNo;

    SELECT MoveId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt, Status
    FROM dbo.zf_tb_CashMovement WHERE ZNo = @ZNo ORDER BY MoveId;
END
GO

-- X report: the totals of the OPEN Z as zf_sp_CloseZ would store them right now - read only, nothing is closed or
-- changed. Same columns as the zf_sp_CloseZ answer (ClosedAt NULL, Status 0); no rows when no Z is open.
-- The rules here must match zf_sp_CloseZ.
CREATE PROCEDURE dbo.zf_sp_GetXReport
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ZNo INT = (SELECT MAX(ZNo) FROM dbo.zf_tb_ZReport WHERE Status = 0);

    SELECT z.ZNo, z.BusinessDate, z.CashierId, z.OpenedAt, CAST(NULL AS DATETIME) AS ClosedAt, z.FromSeq, z.ToSeq,
           b.InvoiceCount, l.LineCount, l.TotalQty, b.SalesAmount, b.RefundAmount,
           b.SalesAmount - b.RefundAmount AS NetSales,
           p.CashAmount, p.CardAmount, p.OtherAmount, p.BankAmount, p.ChequeAmount, m.OpeningCash, m.PaidIn, m.PaidOut,
           m.OpeningCash + p.CashAmount + m.PaidIn - m.PaidOut AS ExpectedCash, z.Status,
           l.ItemDiscount, b.BillDiscount
    FROM dbo.zf_tb_ZReport z
    CROSS APPLY (SELECT COUNT(*) AS InvoiceCount,
                        ISNULL(SUM(CASE WHEN Status <> 9 AND InvType = 1 THEN NetAmount END), 0) AS SalesAmount,
                        ISNULL(SUM(CASE WHEN Status <> 9 AND InvType = 2 THEN NetAmount END), 0) AS RefundAmount,
                        ISNULL(SUM(CASE WHEN Status <> 9 AND InvType = 1 THEN Discount END), 0) AS BillDiscount
                 FROM dbo.zf_tb_Invoice WHERE ZNo = z.ZNo) b
    CROSS APPLY (SELECT COUNT(*) AS LineCount,
                        ISNULL(SUM(CASE WHEN i.InvType = 2 THEN -it.Qty ELSE it.Qty END), 0) AS TotalQty,
                        ISNULL(SUM(CASE WHEN i.InvType = 1 THEN it.Discount END), 0) AS ItemDiscount
                 FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoiceItem it ON it.InvoiceNo = i.InvoiceNo
                 WHERE i.ZNo = z.ZNo AND i.Status <> 9) l
    CROSS APPLY (SELECT ISNULL(SUM(CASE WHEN x.PayType = 1 THEN x.Amount END), 0) AS CashAmount,
                        ISNULL(SUM(CASE WHEN x.PayType = 2 THEN x.Amount END), 0) AS CardAmount,
                        ISNULL(SUM(CASE WHEN x.PayType NOT IN (1, 2) THEN x.Amount END), 0) AS OtherAmount,
                        ISNULL(SUM(CASE WHEN x.PayType = 5 THEN x.Amount END), 0) AS BankAmount,
                        ISNULL(SUM(CASE WHEN x.PayType = 6 THEN x.Amount END), 0) AS ChequeAmount
                 FROM (SELECT p.PayType, CASE WHEN i.InvType = 2 THEN -p.Amount ELSE p.Amount END AS Amount
                       FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
                       WHERE i.ZNo = z.ZNo AND i.Status <> 9) x) p
    CROSS APPLY (SELECT ISNULL(SUM(CASE WHEN Kind = 1 THEN Amount END), 0) AS OpeningCash,
                        ISNULL(SUM(CASE WHEN Kind = 2 THEN Amount END), 0) AS PaidIn,
                        ISNULL(SUM(CASE WHEN Kind = 3 THEN Amount END), 0) AS PaidOut
                 FROM dbo.zf_tb_CashMovement WHERE ZNo = z.ZNo AND Status = 1) m
    WHERE z.ZNo = @ZNo;
END
GO

IF OBJECT_ID(N'dbo.zf_sp_GetCashBack', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetCashBack;
GO
-- Cash back (U039 / U040) of one Z: the cash paid out on sale bills that came to less than 0 (their CASH payment is
-- minus). CashBack is plus (the money that went out); it is part of the cash sales (CashAmount / CashSales) already.
-- Shown on the drawer summary, X report and Z slip as "- Cash back on bills" - not a paid out.
CREATE PROCEDURE dbo.zf_sp_GetCashBack
    @ZNo INT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT ISNULL(SUM(-p.Amount), 0) AS CashBack, COUNT(DISTINCT i.InvoiceNo) AS CashBackBills
    FROM dbo.zf_tb_Invoice i JOIN dbo.zf_tb_InvoicePayment p ON p.InvoiceNo = i.InvoiceNo
    WHERE i.ZNo = @ZNo AND i.Status <> 9 AND i.InvType = 1 AND p.PayType = 1 AND p.Amount < 0;
END
GO

/* ---------------------------------------------------------------------------
   Cashier sign-in (2026-10-09, Docs/StockSystem.md §6.12)
   Users downloaded from the back office (api/Sync/Cashiers, needs Sync:TerminalKey) so a cashier can sign in while the
   till is offline. TillService checks the password against PasswordHash (PBKDF2, made by ItemApi); SQL never sees a
   password. CanUseTill 0 (disabled, or role "Back office") → sign-in refused, no hash kept. Self-contained section:
   its own types and procs are dropped and recreated here.
   Supervisor PIN (2026-10-29, U028): PinHash = the PIN of a cashier admin (Users page); TillService checks the PIN
   typed at the till against these instead of Till:SupervisorPin. AskPin 0 = no PIN asked while that user is signed in.
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.zf_tb_Cashier', 'U') IS NULL
CREATE TABLE dbo.zf_tb_Cashier (
    UserId        INT           NOT NULL CONSTRAINT PK_zf_tb_Cashier PRIMARY KEY,
    LoginName     VARCHAR(50)   NOT NULL,
    UserName      NVARCHAR(100) NULL,
    RoleId        INT           NULL,             -- 1 Admin, 3 Cashier (2 Back office never has CanUseTill)
    CanUseTill    BIT           NOT NULL,
    PasswordHash  VARCHAR(255)  NULL,
    UpdatedDate   DATETIME      NULL              -- back office time of the last change
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_zf_tb_Cashier_Login')
    CREATE UNIQUE INDEX UX_zf_tb_Cashier_Login ON dbo.zf_tb_Cashier (LoginName);
GO
IF COL_LENGTH('dbo.zf_tb_Config', 'LastCashierSyncAt') IS NULL
    ALTER TABLE dbo.zf_tb_Config ADD LastCashierSyncAt DATETIME NULL;   -- SERVER time of the last cashier download
GO
IF COL_LENGTH('dbo.zf_tb_Cashier', 'PinHash') IS NULL
    ALTER TABLE dbo.zf_tb_Cashier ADD PinHash VARCHAR(255) NULL;   -- supervisor PIN (cashier admin), PBKDF2 made by ItemApi
IF COL_LENGTH('dbo.zf_tb_Cashier', 'AskPin') IS NULL
    ALTER TABLE dbo.zf_tb_Cashier ADD AskPin BIT NOT NULL CONSTRAINT DF_zf_tb_Cashier_AskPin DEFAULT (1);
GO

IF OBJECT_ID('dbo.zf_sp_UpsertCashiers', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_UpsertCashiers;
IF OBJECT_ID('dbo.zf_sp_GetCashier', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetCashier;
IF OBJECT_ID('dbo.zf_sp_GetSupervisorPins', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSupervisorPins;
GO
IF TYPE_ID('dbo.zf_tt_Cashier') IS NOT NULL DROP TYPE dbo.zf_tt_Cashier;
IF TYPE_ID('dbo.zf_tt_CashierPin') IS NOT NULL DROP TYPE dbo.zf_tt_CashierPin;
GO
CREATE TYPE dbo.zf_tt_CashierPin AS TABLE (
    UserId   INT          NOT NULL PRIMARY KEY,
    PinHash  VARCHAR(255) NULL,
    AskPin   BIT          NOT NULL
);
GO
CREATE TYPE dbo.zf_tt_Cashier AS TABLE (
    UserId        INT           NOT NULL PRIMARY KEY,
    LoginName     VARCHAR(50)   NOT NULL,
    UserName      NVARCHAR(100) NULL,
    RoleId        INT           NULL,
    CanUseTill    BIT           NOT NULL,
    PasswordHash  VARCHAR(255)  NULL,
    UpdatedDate   DATETIME      NULL
);
GO

-- @Pins: the PIN and AskPin of the downloaded users (the old TillService does not send it - then they stay as they
-- are). A user who may not use the till keeps no hash and no PIN.
CREATE PROCEDURE dbo.zf_sp_UpsertCashiers
    @Rows        dbo.zf_tt_Cashier READONLY,
    @ServerTime  DATETIME,
    @Pins        dbo.zf_tt_CashierPin READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        -- a login name that moved to another user id (rare) — drop the old row first so the unique index holds
        DELETE t FROM dbo.zf_tb_Cashier t
        JOIN @Rows s ON s.LoginName = t.LoginName AND s.UserId <> t.UserId;

        UPDATE t SET LoginName = s.LoginName, UserName = s.UserName, RoleId = s.RoleId, CanUseTill = s.CanUseTill,
                     PasswordHash = CASE WHEN s.CanUseTill = 1 THEN s.PasswordHash END, UpdatedDate = s.UpdatedDate
        FROM dbo.zf_tb_Cashier t JOIN @Rows s ON s.UserId = t.UserId;

        INSERT dbo.zf_tb_Cashier (UserId, LoginName, UserName, RoleId, CanUseTill, PasswordHash, UpdatedDate)
        SELECT s.UserId, s.LoginName, s.UserName, s.RoleId, s.CanUseTill,
               CASE WHEN s.CanUseTill = 1 THEN s.PasswordHash END, s.UpdatedDate
        FROM @Rows s
        WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Cashier t WHERE t.UserId = s.UserId);

        UPDATE t SET PinHash = p.PinHash, AskPin = p.AskPin
        FROM dbo.zf_tb_Cashier t JOIN @Pins p ON p.UserId = t.UserId;

        UPDATE t SET PinHash = NULL
        FROM dbo.zf_tb_Cashier t JOIN @Rows s ON s.UserId = t.UserId
        WHERE t.CanUseTill = 0 AND t.PinHash IS NOT NULL;

        UPDATE dbo.zf_tb_Config SET LastCashierSyncAt = @ServerTime WHERE Id = 1;
    COMMIT;
END
GO

-- One user by login name (any case), for sign-in. Second result set: how many users may sign in on this till
-- (0 = the cashier list was never downloaded — connect to the back office and press Reload).
CREATE PROCEDURE dbo.zf_sp_GetCashier
    @LoginName VARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT UserId, LoginName, UserName, RoleId, CanUseTill, PasswordHash, AskPin
    FROM dbo.zf_tb_Cashier WHERE LoginName = LTRIM(RTRIM(@LoginName));

    SELECT COUNT(*) AS TillUsers FROM dbo.zf_tb_Cashier WHERE CanUseTill = 1;
END
GO

-- The cashier admins: till users with a supervisor PIN (TillService checks the PIN typed against these hashes).
CREATE PROCEDURE dbo.zf_sp_GetSupervisorPins
AS
BEGIN
    SET NOCOUNT ON;
    SELECT UserId, LoginName, PinHash
    FROM dbo.zf_tb_Cashier
    WHERE CanUseTill = 1 AND PinHash IS NOT NULL;
END
GO

/* ---------------------------------------------------------------------------
   Settings (2026-10-27, Docs/StockSystem.md 6.28)
   General and per-user settings set on the back office (Settings page, z_tb_Setting / z_tb_UserSetting), downloaded
   by TillService (api/Sync/Settings) and kept in zf_tb_Setting / zf_tb_UserSetting (section 1). The whole list comes
   down every time and replaces the copy, so a value reset on the back office goes here too. Self-contained section:
   its own types and procs are dropped and recreated here.
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.zf_sp_SaveSettings', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveSettings;
IF OBJECT_ID('dbo.zf_sp_GetSettings', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSettings;
GO
IF TYPE_ID('dbo.zf_tt_Setting') IS NOT NULL DROP TYPE dbo.zf_tt_Setting;
GO
-- LoginName NULL = the general value, else that user's own value
CREATE TYPE dbo.zf_tt_Setting AS TABLE (
    LoginName  VARCHAR(50)   NULL,
    SettingKey VARCHAR(50)   NOT NULL,
    Value      NVARCHAR(200) NULL
);
GO

-- Replaces the till's copy with the downloaded list (general values and every user's own values).
CREATE PROCEDURE dbo.zf_sp_SaveSettings
    @Rows dbo.zf_tt_Setting READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        DELETE dbo.zf_tb_Setting;
        DELETE dbo.zf_tb_UserSetting;

        INSERT dbo.zf_tb_Setting (SettingKey, Value)
        SELECT SettingKey, MAX(Value) FROM @Rows WHERE LoginName IS NULL GROUP BY SettingKey;

        INSERT dbo.zf_tb_UserSetting (LoginName, SettingKey, Value)
        SELECT LoginName, SettingKey, MAX(Value) FROM @Rows
        WHERE LoginName IS NOT NULL AND Value IS NOT NULL
        GROUP BY LoginName, SettingKey;
    COMMIT;
END
GO

-- The settings for one user (@LoginName NULL = the general values): the user's own value, else the general one.
-- Columns: SettingKey, Value, Own (1 = the user's own value).
CREATE PROCEDURE dbo.zf_sp_GetSettings
    @LoginName VARCHAR(50) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT s.SettingKey, COALESCE(u.Value, s.Value) AS Value,
           CAST(CASE WHEN u.Value IS NULL THEN 0 ELSE 1 END AS BIT) AS Own
    FROM dbo.zf_tb_Setting s
    LEFT JOIN dbo.zf_tb_UserSetting u ON u.SettingKey = s.SettingKey AND u.LoginName = LTRIM(RTRIM(@LoginName))
    ORDER BY s.SettingKey;
END
GO

/* ---------------------------------------------------------------------------
   Card machine (ECR) (2026-10-27, Docs/StockSystem.md 6.29)
   PAX A910 on the till PC, driven by TillService (PaxA910Ecr). Every card charge is written here BEFORE the bill:
   an approved card payment is never lost (the bill save failed, a power cut) and never charged twice (the next Pay of
   the same bill uses it; a retry sends the same EcrRef, so the machine's last transaction shows a payment the
   customer already made). Self-contained section: its own type and procs are dropped and recreated here.
   Status: 0 at the machine, 1 approved, 2 not approved (declined / cancelled / machine error), 3 approved for
   another amount (void it on the machine), 4 no answer (may be paid - ask the machine), 5 voided on the machine
   (marked by a supervisor). A 1 without InvoiceNo, a 3, a 4 and an old 0 need a look (zf_sp_GetCardPayments).
   --------------------------------------------------------------------------- */
IF OBJECT_ID('dbo.zf_tb_CardPayment', 'U') IS NULL
CREATE TABLE dbo.zf_tb_CardPayment (
    CardPayId     INT              IDENTITY(1,1) NOT NULL CONSTRAINT PK_zf_tb_CardPayment PRIMARY KEY,
    EcrRef        VARCHAR(32)      NULL,       -- sent to the machine: 3-digit terminal + 9-digit CardPayId
    BillKey       UNIQUEIDENTIFIER NOT NULL,   -- the bill on the screen (its draft key)
    CashierId     VARCHAR(20)      NULL,
    Amount        DECIMAL(18,2)    NOT NULL,
    Status        INT              NOT NULL,
    Attempts      INT              NOT NULL CONSTRAINT DF_zf_tb_CardPayment_Attempts DEFAULT (1),
    Message       NVARCHAR(400)    NULL,
    ResponseCode  VARCHAR(10)      NULL,
    ApprovalCode  VARCHAR(20)      NULL,
    TermInvoiceNo VARCHAR(20)      NULL,       -- the machine's invoice number (to void on the machine)
    BatchNo       VARCHAR(20)      NULL,
    Tid           VARCHAR(20)      NULL,
    Mid           VARCHAR(30)      NULL,
    CardNo        VARCHAR(20)      NULL,       -- masked, e.g. 411111XXXXXX1234
    CardType      VARCHAR(20)      NULL,
    CardHolder    NVARCHAR(50)     NULL,
    EntryMode     VARCHAR(20)      NULL,
    FromLast      BIT              NOT NULL CONSTRAINT DF_zf_tb_CardPayment_FromLast DEFAULT (0),
    StartedAt     DATETIME         NOT NULL CONSTRAINT DF_zf_tb_CardPayment_StartedAt DEFAULT (GETDATE()),
    EndedAt       DATETIME         NULL,
    InvoiceNo     VARCHAR(30)      NULL,       -- the bill it is on
    PayLineNum    INT              NULL,
    UsedAt        DATETIME         NULL,
    VoidedBy      VARCHAR(20)      NULL,
    VoidReason    NVARCHAR(100)    NULL,
    VoidedAt      DATETIME         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_CardPayment_Bill' AND object_id = OBJECT_ID('dbo.zf_tb_CardPayment'))
    CREATE INDEX IX_zf_tb_CardPayment_Bill ON dbo.zf_tb_CardPayment (BillKey);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_CardPayment_Status' AND object_id = OBJECT_ID('dbo.zf_tb_CardPayment'))
    CREATE INDEX IX_zf_tb_CardPayment_Status ON dbo.zf_tb_CardPayment (Status, InvoiceNo);
GO

IF OBJECT_ID('dbo.zf_sp_StartCardPayment', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_StartCardPayment;
IF OBJECT_ID('dbo.zf_sp_EndCardPayment', 'P')       IS NOT NULL DROP PROCEDURE dbo.zf_sp_EndCardPayment;
IF OBJECT_ID('dbo.zf_sp_UseCardPayments', 'P')      IS NOT NULL DROP PROCEDURE dbo.zf_sp_UseCardPayments;
IF OBJECT_ID('dbo.zf_sp_GetCardPayments', 'P')      IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetCardPayments;
IF OBJECT_ID('dbo.zf_sp_SetCardPaymentVoided', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_SetCardPaymentVoided;
GO
IF TYPE_ID('dbo.zf_tt_CardPayUse') IS NOT NULL DROP TYPE dbo.zf_tt_CardPayUse;
GO
-- card payments going on a bill (zf_sp_UseCardPayments): which one, on which payment line, for how much
CREATE TYPE dbo.zf_tt_CardPayUse AS TABLE (
    CardPayId INT           NOT NULL PRIMARY KEY,
    LineNum   INT           NOT NULL,
    Amount    DECIMAL(18,2) NOT NULL
);
GO

-- One card payment (@CardPayId), or the ones that need a look (@ToCheck 1: approved but on no bill, approved for
-- another amount, no answer, at the machine for more than 5 minutes), or one day's (@Date, by StartedAt). Newest first.
CREATE PROCEDURE dbo.zf_sp_GetCardPayments
    @CardPayId INT  = NULL,
    @ToCheck   BIT  = 0,
    @Date      DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SELECT CardPayId, EcrRef, BillKey, CashierId, Amount, Status, Attempts, Message, ResponseCode, ApprovalCode,
           TermInvoiceNo, BatchNo, Tid, Mid, CardNo, CardType, CardHolder, EntryMode, FromLast, StartedAt, EndedAt,
           InvoiceNo, PayLineNum, UsedAt, VoidedBy, VoidReason, VoidedAt
    FROM dbo.zf_tb_CardPayment
    WHERE (@CardPayId IS NOT NULL AND CardPayId = @CardPayId)
       OR (@CardPayId IS NULL AND @ToCheck = 1
           AND InvoiceNo IS NULL
           AND (Status IN (1, 3, 4) OR (Status = 0 AND StartedAt < DATEADD(MINUTE, -5, GETDATE()))))
       OR (@CardPayId IS NULL AND @ToCheck = 0 AND @Date IS NOT NULL
           AND StartedAt >= @Date AND StartedAt < DATEADD(DAY, 1, @Date))
    ORDER BY CardPayId DESC;
END
GO

-- Before the machine is asked to charge @Amount for the bill @BillKey. Returns the row to use:
--   Status 1 = this bill already has an approved card payment of @Amount not on a bill yet - use it, do NOT charge;
--   Status 0 = charge it with its EcrRef. The last try of the same amount that was not approved / had no answer is
--              used again (same EcrRef: if the customer paid after all, the machine's last transaction shows it).
-- An approved one of ANOTHER amount still waiting for this bill -> 51082 (never two charges on one bill by mistake).
CREATE PROCEDURE dbo.zf_sp_StartCardPayment
    @BillKey   UNIQUEIDENTIFIER,
    @CashierId VARCHAR(20) = NULL,
    @Amount    DECIMAL(18,2)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Id INT, @Other DECIMAL(18,2), @TermId INT, @Msg NVARCHAR(400);
    IF @Amount <= 0 OR @Amount > 999999.99
        THROW 51081, 'Card amount must be above 0 and below 1,000,000.', 1;

    BEGIN TRAN;
        SELECT TOP 1 @Id = CardPayId, @Other = Amount
        FROM dbo.zf_tb_CardPayment WITH (UPDLOCK, HOLDLOCK)
        WHERE BillKey = @BillKey AND Status = 1 AND InvoiceNo IS NULL
        ORDER BY CardPayId;
        IF @Id IS NOT NULL AND @Other <> @Amount
        BEGIN
            SET @Msg = N'A card payment of Rs ' + CONVERT(NVARCHAR(30), @Other) + N' is already approved for this bill. '
                     + N'Pay Rs ' + CONVERT(NVARCHAR(30), @Other) + N' by card, or void it on the card machine and mark it '
                     + N'voided (Menu > Card machine).';
            THROW 51082, @Msg, 1;
        END

        IF @Id IS NULL
        BEGIN
            SELECT TOP 1 @Id = CardPayId
            FROM dbo.zf_tb_CardPayment WITH (UPDLOCK, HOLDLOCK)
            WHERE BillKey = @BillKey AND Amount = @Amount AND InvoiceNo IS NULL AND Status IN (0, 2, 4)
            ORDER BY CardPayId DESC;

            IF @Id IS NOT NULL
                UPDATE dbo.zf_tb_CardPayment
                SET Status = 0, Attempts = Attempts + 1, StartedAt = GETDATE(), EndedAt = NULL, Message = NULL,
                    CashierId = ISNULL(@CashierId, CashierId)
                WHERE CardPayId = @Id;
            ELSE
            BEGIN
                SELECT @TermId = TerminalId FROM dbo.zf_tb_Config WHERE Id = 1;
                INSERT dbo.zf_tb_CardPayment (BillKey, CashierId, Amount, Status) VALUES (@BillKey, @CashierId, @Amount, 0);
                SET @Id = SCOPE_IDENTITY();
                UPDATE dbo.zf_tb_CardPayment
                SET EcrRef = RIGHT('000' + CAST(ISNULL(@TermId, 0) % 1000 AS VARCHAR(10)), 3)
                           + RIGHT('000000000' + CAST(@Id AS VARCHAR(10)), 9)
                WHERE CardPayId = @Id;
            END
        END
    COMMIT;

    EXEC dbo.zf_sp_GetCardPayments @CardPayId = @Id;
END
GO

-- The machine's answer. Only a row at the machine (0) or with no answer yet (4) changes. Returns the row.
CREATE PROCEDURE dbo.zf_sp_EndCardPayment
    @CardPayId     INT,
    @Status        INT,
    @Message       NVARCHAR(400) = NULL,
    @ResponseCode  VARCHAR(10)   = NULL,
    @ApprovalCode  VARCHAR(20)   = NULL,
    @TermInvoiceNo VARCHAR(20)   = NULL,
    @BatchNo       VARCHAR(20)   = NULL,
    @Tid           VARCHAR(20)   = NULL,
    @Mid           VARCHAR(30)   = NULL,
    @CardNo        VARCHAR(20)   = NULL,
    @CardType      VARCHAR(20)   = NULL,
    @CardHolder    NVARCHAR(50)  = NULL,
    @EntryMode     VARCHAR(20)   = NULL,
    @FromLast      BIT           = 0
AS
BEGIN
    SET NOCOUNT ON;
    IF @Status NOT IN (1, 2, 3, 4)
        THROW 51084, 'Card payment end Status must be 1 to 4.', 1;
    UPDATE dbo.zf_tb_CardPayment
    SET Status = @Status, Message = @Message, ResponseCode = @ResponseCode, ApprovalCode = @ApprovalCode,
        TermInvoiceNo = @TermInvoiceNo, BatchNo = @BatchNo, Tid = @Tid, Mid = @Mid, CardNo = @CardNo,
        CardType = @CardType, CardHolder = @CardHolder, EntryMode = @EntryMode, FromLast = @FromLast, EndedAt = GETDATE()
    WHERE CardPayId = @CardPayId AND Status IN (0, 4);

    EXEC dbo.zf_sp_GetCardPayments @CardPayId = @CardPayId;
END
GO

-- Called by TillService in the SAME transaction as zf_sp_SaveInvoice: the approved card payments go on the bill.
-- Each must be approved, not on a bill yet, for the amount of its card payment line (51083 otherwise).
CREATE PROCEDURE dbo.zf_sp_UseCardPayments
    @InvoiceNo VARCHAR(30),
    @Rows      dbo.zf_tt_CardPayUse READONLY
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM @Rows r
               WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_CardPayment c WITH (UPDLOCK, HOLDLOCK)
                                 WHERE c.CardPayId = r.CardPayId AND c.Status = 1 AND c.InvoiceNo IS NULL AND c.Amount = r.Amount)
                  OR NOT EXISTS (SELECT 1 FROM dbo.zf_tb_InvoicePayment p
                                 WHERE p.InvoiceNo = @InvoiceNo AND p.LineNum = r.LineNum AND p.PayType = 2 AND p.Amount = r.Amount))
        THROW 51083, 'The card payment is not approved, is already on a bill, or its amount differs - pay by card again.', 1;

    UPDATE c SET InvoiceNo = @InvoiceNo, PayLineNum = r.LineNum, UsedAt = GETDATE()
    FROM dbo.zf_tb_CardPayment c
    JOIN @Rows r ON r.CardPayId = c.CardPayId;
END
GO

-- A supervisor says the payment was voided on the machine (or never went through). Only one not on a bill.
CREATE PROCEDURE dbo.zf_sp_SetCardPaymentVoided
    @CardPayId INT,
    @VoidedBy  VARCHAR(20) = NULL,
    @Reason    NVARCHAR(100)
AS
BEGIN
    SET NOCOUNT ON;
    IF LTRIM(RTRIM(ISNULL(@Reason, N''))) = N''
        THROW 51085, 'Give a reason.', 1;
    UPDATE dbo.zf_tb_CardPayment
    SET Status = 5, VoidedBy = @VoidedBy, VoidReason = LTRIM(RTRIM(@Reason)), VoidedAt = GETDATE()
    WHERE CardPayId = @CardPayId AND InvoiceNo IS NULL AND Status <> 5;
    IF @@ROWCOUNT = 0
        THROW 51086, 'This card payment is on a bill or was already marked voided.', 1;
END
GO

/* ---------------------------------------------------------------------------
   Supplier payments from the till (2026-10-29, Docs/StockSystem.md 6.32, U032)
   The back office (Supplier Ledger page) asks a till to pay a supplier in cash; the till downloads the request, the
   cashier pays it as a Paid Out, and it goes up so the back office books the PAYMENT and settles the bills.
   Self-contained section: its own types and procs are dropped and recreated here.
   --------------------------------------------------------------------------- */
-- 1. table
-- The till's copy of the supplier payments the back office asked it to pay (z_tb_TillPayRequest, waiting, for this
-- till or any till), replaced on every download. Paid = a Paid Out (zf_tb_CashMovement Kind 3) was made for it;
-- sent up (POST api/Sync/TillPayRequests), the back office books the PAYMENT on the supplier's ledger.
IF OBJECT_ID(N'dbo.zf_tb_PayRequest', 'U') IS NULL
CREATE TABLE dbo.zf_tb_PayRequest (
    RequestId    INT            NOT NULL CONSTRAINT PK_zf_tb_PayRequest PRIMARY KEY,   -- z_tb_TillPayRequest.RequestId
    SuppName     NVARCHAR(200)  NULL,
    Amount       DECIMAL(18,2)  NOT NULL,
    Remark       NVARCHAR(100)  NOT NULL,      -- the paid out reason
    CreatedAt    DATETIME       NULL,          -- back office time it was made
    Status       INT            NOT NULL CONSTRAINT DF_zf_tb_PayRequest_Status DEFAULT (0),   -- 0 waiting, 1 paid here
    MoveId       INT            NULL,          -- the paid out
    PaidAt       DATETIME       NULL,
    CashierId    VARCHAR(20)    NULL,
    Synced       BIT            NOT NULL CONSTRAINT DF_zf_tb_PayRequest_Synced DEFAULT (0),
    DownloadedAt DATETIME       NOT NULL CONSTRAINT DF_zf_tb_PayRequest_DownloadedAt DEFAULT (GETDATE())
);
GO

-- 2. types (dropped with their procs)
IF OBJECT_ID(N'dbo.zf_sp_SavePayRequests', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_SavePayRequests;
IF OBJECT_ID(N'dbo.zf_sp_GetPayRequests', 'P')         IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetPayRequests;
IF OBJECT_ID(N'dbo.zf_sp_PayPayRequest', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_PayPayRequest;
IF OBJECT_ID(N'dbo.zf_sp_GetUnsyncedPayRequests', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedPayRequests;
IF OBJECT_ID(N'dbo.zf_sp_MarkPayRequestsSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkPayRequestsSynced;
GO
IF TYPE_ID(N'dbo.zf_tt_PayRequest') IS NOT NULL DROP TYPE dbo.zf_tt_PayRequest;
IF TYPE_ID(N'dbo.zf_tt_PayRequestId') IS NOT NULL DROP TYPE dbo.zf_tt_PayRequestId;
GO
CREATE TYPE dbo.zf_tt_PayRequest AS TABLE (
    RequestId INT           NOT NULL PRIMARY KEY,
    SuppName  NVARCHAR(200) NULL,
    Amount    DECIMAL(18,2) NOT NULL,
    Remark    NVARCHAR(100) NOT NULL,
    CreatedAt DATETIME      NULL
);
GO
CREATE TYPE dbo.zf_tt_PayRequestId AS TABLE (
    RequestId INT NOT NULL PRIMARY KEY
);
GO

-- 3. procedures
-- The downloaded list (the waiting ones of the back office): new ones come in, a waiting one no longer in the list
-- (taken back, or paid at another till) goes. One paid here stays until it is sent up.
CREATE PROCEDURE dbo.zf_sp_SavePayRequests
    @Rows dbo.zf_tt_PayRequest READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        DELETE p FROM dbo.zf_tb_PayRequest p
        WHERE p.Status = 0 AND NOT EXISTS (SELECT 1 FROM @Rows r WHERE r.RequestId = p.RequestId);
        UPDATE p SET SuppName = r.SuppName, Amount = r.Amount, Remark = r.Remark, CreatedAt = r.CreatedAt
        FROM dbo.zf_tb_PayRequest p JOIN @Rows r ON r.RequestId = p.RequestId
        WHERE p.Status = 0;
        INSERT dbo.zf_tb_PayRequest (RequestId, SuppName, Amount, Remark, CreatedAt)
        SELECT r.RequestId, r.SuppName, r.Amount, r.Remark, r.CreatedAt FROM @Rows r
        WHERE NOT EXISTS (SELECT 1 FROM dbo.zf_tb_PayRequest p WHERE p.RequestId = r.RequestId);
    COMMIT;
END
GO

-- To pay now (the billing page's "Supplier payments").
CREATE PROCEDURE dbo.zf_sp_GetPayRequests
AS
BEGIN
    SET NOCOUNT ON;
    SELECT RequestId, SuppName, Amount, Remark, CreatedAt FROM dbo.zf_tb_PayRequest WHERE Status = 0 ORDER BY RequestId;
END
GO

-- Pays a request: a Paid Out of its amount and reason (zf_sp_AddCashMovement - the drawer check, the open Z) and the
-- request marked paid, in one transaction. Returns the paid out like zf_sp_AddCashMovement.
CREATE PROCEDURE dbo.zf_sp_PayPayRequest
    @RequestId INT,
    @CashierId VARCHAR(20) = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Amount DECIMAL(18,2), @Remark NVARCHAR(100);
    DECLARE @m TABLE (MoveId INT, ZNo INT, Kind INT, Amount DECIMAL(18,2), Reason NVARCHAR(100), CashierId VARCHAR(20), CreatedAt DATETIME);

    BEGIN TRAN;
        SELECT @Amount = Amount, @Remark = Remark FROM dbo.zf_tb_PayRequest WITH (UPDLOCK, HOLDLOCK)
        WHERE RequestId = @RequestId AND Status = 0;
        IF @Amount IS NULL RAISERROR(N'%s', 16, 1, N'This supplier payment is already paid, or the back office took it back.');

        INSERT @m EXEC dbo.zf_sp_AddCashMovement @Kind = 3, @Amount = @Amount, @Reason = @Remark, @CashierId = @CashierId;

        UPDATE p SET Status = 1, MoveId = m.MoveId, PaidAt = m.CreatedAt, CashierId = @CashierId, Synced = 0
        FROM dbo.zf_tb_PayRequest p CROSS JOIN @m m
        WHERE p.RequestId = @RequestId;
    COMMIT;
    SELECT MoveId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt FROM @m;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0 BEGIN IF XACT_STATE() <> 0 ROLLBACK; END
        ELSE BEGIN WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT; END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO

-- Paid here, not sent up yet - the body of POST api/Sync/TillPayRequests.
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedPayRequests
AS
BEGIN
    SET NOCOUNT ON;
    SELECT p.RequestId, p.MoveId, m.ZNo, m.Amount, p.CashierId, p.PaidAt
    FROM dbo.zf_tb_PayRequest p
    JOIN dbo.zf_tb_CashMovement m ON m.MoveId = p.MoveId
    WHERE p.Status = 1 AND p.Synced = 0
    ORDER BY p.PaidAt;
END
GO

-- Sent up: the back office booked them. They are dropped at the next download (no longer waiting there).
CREATE PROCEDURE dbo.zf_sp_MarkPayRequestsSynced
    @Ids dbo.zf_tt_PayRequestId READONLY
AS
BEGIN
    SET NOCOUNT ON;
    DELETE p FROM dbo.zf_tb_PayRequest p JOIN @Ids i ON i.RequestId = p.RequestId WHERE p.Status = 1;
END
GO

/* ---------------------------------------------------------------------------
   Loyalty points (2026-11-02, Docs/StockSystem.md 6.33, U038)
   The cashier puts a member (phone number) on a bill. The back office keeps the members and the balance; this till
   keeps, per bill with a member, the points it earned / used, and sends them up (POST api/Loyalty/Bills).
   Points used on a bill are taken off on the back office BEFORE the bill is saved (TillService); they are a payment
   of the bill: zf_tb_InvoicePayment PayType 8 (POINTS).
   Settings come down with the others (zf_tb_Setting): Loyalty.Enabled, Loyalty.EarnAmount, ...
   Self-contained section: its own procs are dropped and recreated here.
   --------------------------------------------------------------------------- */
-- 1. tables
IF OBJECT_ID(N'dbo.zf_tb_LoyaltyBill', 'U') IS NULL
CREATE TABLE dbo.zf_tb_LoyaltyBill (
    InvoiceNo      VARCHAR(30)      NOT NULL CONSTRAINT PK_zf_tb_LoyaltyBill PRIMARY KEY,
    Phone          VARCHAR(15)      NOT NULL,
    MemberName     NVARCHAR(100)    NULL,
    InvType        INT              NOT NULL,   -- 1 sale, 2 refund
    BillAmount     DECIMAL(18,2)    NOT NULL,   -- what the points were worked out on (sale: net less the points part)
    PointsEarned   INT              NOT NULL,   -- + earned (sale), - taken back (refund)
    PointsRedeemed INT              NOT NULL,   -- used to pay this bill
    RedeemAmount   DECIMAL(18,2)    NOT NULL,   -- rupees they paid (= the PayType 8 payment)
    RedeemKey      UNIQUEIDENTIFIER NULL,       -- the back office redeem (z_tb_LoyaltyTxn.RedeemKey)
    BalanceBefore  INT              NULL,       -- the member's points when the bill was paid (NULL = not known, offline)
    CreatedAt      DATETIME         NOT NULL CONSTRAINT DF_zf_tb_LoyaltyBill_CreatedAt DEFAULT (GETDATE()),
    Synced         BIT              NOT NULL CONSTRAINT DF_zf_tb_LoyaltyBill_Synced DEFAULT (0),
    SyncedAt       DATETIME         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_LoyaltyBill_Synced')
    CREATE INDEX IX_zf_tb_LoyaltyBill_Synced ON dbo.zf_tb_LoyaltyBill (Synced, CreatedAt);
GO
-- the member stays on a suspended bill
IF COL_LENGTH('dbo.zf_tb_SuspendedBill', 'LoyaltyPhone') IS NULL
    ALTER TABLE dbo.zf_tb_SuspendedBill ADD LoyaltyPhone VARCHAR(15) NULL, LoyaltyName NVARCHAR(100) NULL;
GO

-- 2. procedures
IF OBJECT_ID(N'dbo.zf_sp_SaveLoyaltyBill', 'P')         IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveLoyaltyBill;
IF OBJECT_ID(N'dbo.zf_sp_GetLoyaltyBill', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetLoyaltyBill;
IF OBJECT_ID(N'dbo.zf_sp_GetUnsyncedLoyaltyBills', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedLoyaltyBills;
IF OBJECT_ID(N'dbo.zf_sp_MarkLoyaltyBillsSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkLoyaltyBillsSynced;
IF OBJECT_ID(N'dbo.zf_sp_SetSuspendedLoyalty', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_SetSuspendedLoyalty;
IF OBJECT_ID(N'dbo.zf_sp_GetSuspendedLoyalty', 'P')     IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSuspendedLoyalty;
GO

-- The member of a bill just saved (TillService, in the bill's transaction). Points earned = FLOOR(the net less the
-- part paid with points / Loyalty.EarnAmount); a refund bill takes them back (minus). A refund of a bill without a
-- phone gets the phone of the bill refunded. Loyalty off -> nothing earned (a redeem made before is still kept).
-- No phone -> nothing. Saved again -> unchanged. -> the row
CREATE PROCEDURE dbo.zf_sp_SaveLoyaltyBill
    @InvoiceNo      VARCHAR(30),
    @Phone          VARCHAR(15) = NULL,
    @MemberName     NVARCHAR(100) = NULL,
    @PointsRedeemed INT = 0,
    @RedeemAmount   DECIMAL(18,2) = 0,
    @RedeemKey      UNIQUEIDENTIFIER = NULL,
    @BalanceBefore  INT = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @InvType INT, @Net DECIMAL(18,2), @Ref VARCHAR(30), @Paid DECIMAL(18,2), @Base DECIMAL(18,2), @Earn DECIMAL(18,2),
            @On BIT, @Points INT;

    SELECT @InvType = InvType, @Net = NetAmount, @Ref = RefInvoiceNo FROM dbo.zf_tb_Invoice WHERE InvoiceNo = @InvoiceNo;
    IF @InvType IS NULL
        RAISERROR(N'%s', 16, 1, N'Bill not found on this till.');

    SET @Phone = NULLIF(LTRIM(RTRIM(@Phone)), '');
    IF @Phone IS NULL AND @InvType = 2 AND @Ref IS NOT NULL
        SELECT @Phone = Phone, @MemberName = ISNULL(@MemberName, MemberName) FROM dbo.zf_tb_LoyaltyBill WHERE InvoiceNo = @Ref;

    IF @Phone IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_LoyaltyBill WHERE InvoiceNo = @InvoiceNo)
    BEGIN
        SET @On = CASE WHEN EXISTS (SELECT 1 FROM dbo.zf_tb_Setting WHERE SettingKey = 'Loyalty.Enabled' AND Value = N'1') THEN 1 ELSE 0 END;
        SELECT @Earn = CASE WHEN Value LIKE N'%[0-9]%' AND Value NOT LIKE N'%[^0-9.]%' THEN CAST(Value AS DECIMAL(18,2)) END
        FROM dbo.zf_tb_Setting WHERE SettingKey = 'Loyalty.EarnAmount';

        SELECT @Paid = ISNULL(SUM(Amount), 0) FROM dbo.zf_tb_InvoicePayment WHERE InvoiceNo = @InvoiceNo AND PayType = 8;
        SET @Base = CASE WHEN @InvType = 2 THEN @Net ELSE @Net - @Paid END;
        SET @Points = CASE WHEN @On = 1 AND @Earn > 0 AND @Base > 0 THEN FLOOR(@Base / @Earn) ELSE 0 END;
        IF @InvType = 2 SET @Points = -@Points;

        INSERT dbo.zf_tb_LoyaltyBill (InvoiceNo, Phone, MemberName, InvType, BillAmount, PointsEarned, PointsRedeemed, RedeemAmount,
                                      RedeemKey, BalanceBefore)
        VALUES (@InvoiceNo, @Phone, NULLIF(LTRIM(RTRIM(@MemberName)), N''), @InvType, CASE WHEN @Base > 0 THEN @Base ELSE 0 END,
                @Points, ISNULL(@PointsRedeemed, 0), ISNULL(@RedeemAmount, 0), @RedeemKey, @BalanceBefore);
    END

    SELECT InvoiceNo, Phone, MemberName, InvType, BillAmount, PointsEarned, PointsRedeemed, RedeemAmount, RedeemKey, BalanceBefore
    FROM dbo.zf_tb_LoyaltyBill WHERE InvoiceNo = @InvoiceNo;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0 BEGIN IF XACT_STATE() <> 0 ROLLBACK; END
        ELSE BEGIN WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT; END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO

-- the member of one bill (receipt, bill copy); no row = no member
CREATE PROCEDURE dbo.zf_sp_GetLoyaltyBill
    @InvoiceNo VARCHAR(30)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT InvoiceNo, Phone, MemberName, InvType, BillAmount, PointsEarned, PointsRedeemed, RedeemAmount, RedeemKey, BalanceBefore
    FROM dbo.zf_tb_LoyaltyBill WHERE InvoiceNo = @InvoiceNo;
END
GO

-- not sent up yet, oldest first (with the bill's Status: a voided bill gives its redeem back)
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedLoyaltyBills
    @Top INT = 50
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (@Top) l.InvoiceNo, l.Phone, l.InvType, i.Status, l.BillAmount, l.PointsEarned, l.PointsRedeemed, l.RedeemAmount,
           l.RedeemKey, i.CashierId, i.InvDate
    FROM dbo.zf_tb_LoyaltyBill l
    JOIN dbo.zf_tb_Invoice i ON i.InvoiceNo = l.InvoiceNo
    WHERE l.Synced = 0
    ORDER BY l.CreatedAt, l.InvoiceNo;
END
GO

CREATE PROCEDURE dbo.zf_sp_MarkLoyaltyBillsSynced
    @InvoiceNos dbo.zf_tt_InvoiceNo READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE l SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_LoyaltyBill l JOIN @InvoiceNos n ON n.InvoiceNo = l.InvoiceNo;
END
GO

-- the member of a bill being suspended (TillService, in the suspend's transaction)
CREATE PROCEDURE dbo.zf_sp_SetSuspendedLoyalty
    @SuspendId INT,
    @Phone     VARCHAR(15),
    @Name      NVARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.zf_tb_SuspendedBill SET LoyaltyPhone = NULLIF(LTRIM(RTRIM(@Phone)), ''), LoyaltyName = NULLIF(LTRIM(RTRIM(@Name)), N'')
    WHERE SuspendId = @SuspendId;
END
GO

CREATE PROCEDURE dbo.zf_sp_GetSuspendedLoyalty
    @SuspendId INT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT LoyaltyPhone, LoyaltyName FROM dbo.zf_tb_SuspendedBill WHERE SuspendId = @SuspendId;
END
GO

/* ---------------------------------------------------------------------------
   Customer wallet (2026-11-11, U059)
   The wallet part of a bill is its PayType 9 (WALLET) payment: + paid from the member's wallet, - change kept in it.
   The back office keeps the balance and does it BEFORE the bill is saved (TillService, api/Wallet/Bill, key
   WalletKey); this till keeps, per bill, the key and the amount, and sends them up (POST api/Wallet/Bills).
   Settings come down with the others (zf_tb_Setting): Wallet.Enabled, Wallet.MaxKeep, Wallet.MaxBalance,
   Wallet.MinusLimit. Self-contained section: its own procs are dropped and recreated here.
   --------------------------------------------------------------------------- */
-- 1. tables
IF OBJECT_ID(N'dbo.zf_tb_WalletBill', 'U') IS NULL
CREATE TABLE dbo.zf_tb_WalletBill (
    InvoiceNo     VARCHAR(30)      NOT NULL CONSTRAINT PK_zf_tb_WalletBill PRIMARY KEY,
    Phone         VARCHAR(15)      NOT NULL,
    MemberName    NVARCHAR(100)    NULL,
    Amount        DECIMAL(18,2)    NOT NULL,   -- = the bill's PayType 9 payments: + paid from the wallet, - change kept
    WalletKey     UNIQUEIDENTIFIER NOT NULL,   -- the back office txn (z_tb_WalletTxn.WalletKey)
    BalanceBefore DECIMAL(18,2)    NULL,       -- the wallet before this bill (printed: balance after = before - Amount)
    CreatedAt     DATETIME         NOT NULL CONSTRAINT DF_zf_tb_WalletBill_CreatedAt DEFAULT (GETDATE()),
    Synced        BIT              NOT NULL CONSTRAINT DF_zf_tb_WalletBill_Synced DEFAULT (0),
    SyncedAt      DATETIME         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_zf_tb_WalletBill_Synced')
    CREATE INDEX IX_zf_tb_WalletBill_Synced ON dbo.zf_tb_WalletBill (Synced, CreatedAt);
GO

-- 2. procedures
IF OBJECT_ID(N'dbo.zf_sp_SaveWalletBill', 'P')         IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveWalletBill;
IF OBJECT_ID(N'dbo.zf_sp_GetWalletBill', 'P')          IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetWalletBill;
IF OBJECT_ID(N'dbo.zf_sp_GetUnsyncedWalletBills', 'P') IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedWalletBills;
IF OBJECT_ID(N'dbo.zf_sp_MarkWalletBillsSynced', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkWalletBillsSynced;
GO

-- The wallet part of a bill just saved (TillService, in the bill's transaction). Amount = the bill's PayType 9
-- payments; it must be the amount the back office did (@Amount) and not 0. Saved again -> unchanged. -> the row
CREATE PROCEDURE dbo.zf_sp_SaveWalletBill
    @InvoiceNo     VARCHAR(30),
    @Phone         VARCHAR(15),
    @MemberName    NVARCHAR(100) = NULL,
    @Amount        DECIMAL(18,2),
    @WalletKey     UNIQUEIDENTIFIER,
    @BalanceBefore DECIMAL(18,2) = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Paid DECIMAL(18,2);
    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Invoice WHERE InvoiceNo = @InvoiceNo)
        RAISERROR(N'%s', 16, 1, N'Bill not found on this till.');
    SET @Phone = NULLIF(LTRIM(RTRIM(@Phone)), '');
    IF @Phone IS NULL OR @WalletKey IS NULL
        RAISERROR(N'%s', 16, 1, N'The wallet needs the member''s phone and the wallet key.');

    IF NOT EXISTS (SELECT 1 FROM dbo.zf_tb_WalletBill WHERE InvoiceNo = @InvoiceNo)
    BEGIN
        SELECT @Paid = ISNULL(SUM(Amount), 0) FROM dbo.zf_tb_InvoicePayment WHERE InvoiceNo = @InvoiceNo AND PayType = 9;
        IF @Paid = 0 OR @Paid <> @Amount
            RAISERROR(N'%s', 16, 1, N'The wallet payment of the bill does not match the wallet amount - pay again.');
        INSERT dbo.zf_tb_WalletBill (InvoiceNo, Phone, MemberName, Amount, WalletKey, BalanceBefore)
        VALUES (@InvoiceNo, @Phone, NULLIF(LTRIM(RTRIM(@MemberName)), N''), @Paid, @WalletKey, @BalanceBefore);
    END

    SELECT InvoiceNo, Phone, MemberName, Amount, WalletKey, BalanceBefore
    FROM dbo.zf_tb_WalletBill WHERE InvoiceNo = @InvoiceNo;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0 BEGIN IF XACT_STATE() <> 0 ROLLBACK; END
        ELSE BEGIN WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT; END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO

-- the wallet part of one bill (receipt, bill copy); no row = none
CREATE PROCEDURE dbo.zf_sp_GetWalletBill
    @InvoiceNo VARCHAR(30)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT InvoiceNo, Phone, MemberName, Amount, WalletKey, BalanceBefore
    FROM dbo.zf_tb_WalletBill WHERE InvoiceNo = @InvoiceNo;
END
GO

-- not sent up yet, oldest first (with the bill's Status: a voided bill gives its wallet part back)
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedWalletBills
    @Top INT = 50
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (@Top) w.InvoiceNo, w.WalletKey, i.Status
    FROM dbo.zf_tb_WalletBill w
    JOIN dbo.zf_tb_Invoice i ON i.InvoiceNo = w.InvoiceNo
    WHERE w.Synced = 0
    ORDER BY w.CreatedAt, w.InvoiceNo;
END
GO

CREATE PROCEDURE dbo.zf_sp_MarkWalletBillsSynced
    @InvoiceNos dbo.zf_tt_InvoiceNo READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE w SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_WalletBill w JOIN @InvoiceNos n ON n.InvoiceNo = w.InvoiceNo;
END
GO


/* ---------------------------------------------------------------------------
   Salary advance from the till (2026-12-18, Docs/StockSystem.md 6.41, U088)
   A Paid Out for an employee: the names come down from the back office, the advance goes up into Salary > Advances.
   Self-contained section: its own types and procs are dropped and recreated here.
   --------------------------------------------------------------------------- */
-- 1. tables
-- The back office's active employees (id and name only), replaced on every download.
IF OBJECT_ID(N'dbo.zf_tb_SalaryEmployee', 'U') IS NULL
CREATE TABLE dbo.zf_tb_SalaryEmployee (
    EmployeeId   INT           NOT NULL CONSTRAINT PK_zf_tb_SalaryEmployee PRIMARY KEY,   -- z_tb_SalaryEmployee
    EmployeeName NVARCHAR(150) NOT NULL,
    DownloadedAt DATETIME      NOT NULL CONSTRAINT DF_zf_tb_SalaryEmployee_DownloadedAt DEFAULT (GETDATE())
);
GO
-- A paid out that was a salary advance. MoveId = zf_tb_CashMovement (the cash is counted there, not here).
IF OBJECT_ID(N'dbo.zf_tb_SalaryAdvance', 'U') IS NULL
CREATE TABLE dbo.zf_tb_SalaryAdvance (
    MoveId       INT           NOT NULL CONSTRAINT PK_zf_tb_SalaryAdvance PRIMARY KEY,
    EmployeeId   INT           NOT NULL,
    EmployeeName NVARCHAR(150) NOT NULL,
    Amount       DECIMAL(18,2) NOT NULL,
    CashierId    VARCHAR(20)   NULL,
    CreatedAt    DATETIME      NOT NULL,
    Synced       BIT           NOT NULL CONSTRAINT DF_zf_tb_SalaryAdvance_Synced DEFAULT (0),
    SyncedAt     DATETIME      NULL
);
GO

-- 2. types (dropped with their procs)
IF OBJECT_ID(N'dbo.zf_sp_SaveSalaryEmployees', 'P')        IS NOT NULL DROP PROCEDURE dbo.zf_sp_SaveSalaryEmployees;
IF OBJECT_ID(N'dbo.zf_sp_GetSalaryEmployees', 'P')         IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetSalaryEmployees;
IF OBJECT_ID(N'dbo.zf_sp_AddSalaryAdvance', 'P')           IS NOT NULL DROP PROCEDURE dbo.zf_sp_AddSalaryAdvance;
IF OBJECT_ID(N'dbo.zf_sp_GetUnsyncedSalaryAdvances', 'P')  IS NOT NULL DROP PROCEDURE dbo.zf_sp_GetUnsyncedSalaryAdvances;
IF OBJECT_ID(N'dbo.zf_sp_MarkSalaryAdvancesSynced', 'P')   IS NOT NULL DROP PROCEDURE dbo.zf_sp_MarkSalaryAdvancesSynced;
GO
IF TYPE_ID(N'dbo.zf_tt_SalaryEmployee') IS NOT NULL DROP TYPE dbo.zf_tt_SalaryEmployee;
IF TYPE_ID(N'dbo.zf_tt_SalaryMoveId') IS NOT NULL DROP TYPE dbo.zf_tt_SalaryMoveId;
GO
CREATE TYPE dbo.zf_tt_SalaryEmployee AS TABLE (
    EmployeeId   INT           NOT NULL PRIMARY KEY,
    EmployeeName NVARCHAR(150) NOT NULL
);
GO
CREATE TYPE dbo.zf_tt_SalaryMoveId AS TABLE (
    MoveId INT NOT NULL PRIMARY KEY
);
GO

-- 3. procedures
CREATE PROCEDURE dbo.zf_sp_SaveSalaryEmployees
    @Rows dbo.zf_tt_SalaryEmployee READONLY
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRAN;
        DELETE dbo.zf_tb_SalaryEmployee;
        INSERT dbo.zf_tb_SalaryEmployee (EmployeeId, EmployeeName) SELECT EmployeeId, EmployeeName FROM @Rows;
    COMMIT;
END
GO
CREATE PROCEDURE dbo.zf_sp_GetSalaryEmployees
AS
BEGIN
    SET NOCOUNT ON;
    SELECT EmployeeId, EmployeeName FROM dbo.zf_tb_SalaryEmployee ORDER BY EmployeeName, EmployeeId;
END
GO
-- A salary advance: a Paid Out (same checks as any paid out: cash in the drawer) with the reason
-- "Salary advance - <name>", and the advance to send up. Answers the paid out, like zf_sp_AddCashMovement.
CREATE PROCEDURE dbo.zf_sp_AddSalaryAdvance
    @EmployeeId INT,
    @Amount     DECIMAL(18,2),
    @CashierId  VARCHAR(20) = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @Name NVARCHAR(150), @Reason NVARCHAR(100);
    DECLARE @m TABLE (MoveId INT, ZNo INT, Kind INT, Amount DECIMAL(18,2), Reason NVARCHAR(100), CashierId VARCHAR(20), CreatedAt DATETIME);

    SELECT @Name = EmployeeName FROM dbo.zf_tb_SalaryEmployee WHERE EmployeeId = @EmployeeId;
    IF @Name IS NULL RAISERROR(N'%s', 16, 1, N'Employee not found - press Reload and try again.');
    SET @Reason = LEFT(N'Salary advance - ' + @Name, 100);

    BEGIN TRAN;
        INSERT @m EXEC dbo.zf_sp_AddCashMovement @Kind = 3, @Amount = @Amount, @Reason = @Reason, @CashierId = @CashierId;

        INSERT dbo.zf_tb_SalaryAdvance (MoveId, EmployeeId, EmployeeName, Amount, CashierId, CreatedAt)
        SELECT MoveId, @EmployeeId, @Name, Amount, CashierId, CreatedAt FROM @m;
    COMMIT;
    SELECT MoveId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt FROM @m;
    END TRY
    BEGIN CATCH
        DECLARE @z_msg NVARCHAR(2048); SET @z_msg = ERROR_MESSAGE();
        IF @z_tc = 0 BEGIN IF XACT_STATE() <> 0 ROLLBACK; END
        ELSE BEGIN WHILE @@TRANCOUNT > @z_tc AND XACT_STATE() = 1 COMMIT; END
        RAISERROR(N'%s', 16, 1, @z_msg);
        RETURN 1;
    END CATCH
END
GO
CREATE PROCEDURE dbo.zf_sp_GetUnsyncedSalaryAdvances
AS
BEGIN
    SET NOCOUNT ON;
    SELECT MoveId, EmployeeId, Amount, CashierId, CreatedAt FROM dbo.zf_tb_SalaryAdvance WHERE Synced = 0 ORDER BY MoveId;
END
GO
CREATE PROCEDURE dbo.zf_sp_MarkSalaryAdvancesSynced
    @Ids dbo.zf_tt_SalaryMoveId READONLY
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE a SET Synced = 1, SyncedAt = GETDATE()
    FROM dbo.zf_tb_SalaryAdvance a JOIN @Ids i ON i.MoveId = a.MoveId;
END
GO
