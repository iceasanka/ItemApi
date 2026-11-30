/* =============================================================================
   48_BackOffice_BackDatedBills.sql   (2026-11-27)  - full script, same as Updates/U077_BackOffice_BackDatedBills.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the value set by an admin and the back dated bills kept are not changed).
   Needs U023 (settings) and U056 (z_fn_DayZs, day reports by business date).

   Back dated bill (till db U077_Till_BackDatedBill.sql): a sale made on an earlier day (given on credit, the till was
   down ...) that is billed and paid now. On the till: Menu > Add > Back dated bill - supervisor PIN, the day and a
   reason. The bill's date (InvDate) is that day, so sales reports and the stock ledger put the sale on that day; it is
   in the till's open Z, so its cash counts in TODAY's drawer, X report and day end (Day Reports show it on today's Z).
     - setting Till.BackDateDays (group Till, general, number, default 0 = OFF): how many days back a bill may be dated.
       0 = the till has no Back dated bill (and refuses one). The tills get it with the next settings download.
     - new table z_tb_SalesInvoiceBackDate: one row a back dated bill - when it was really billed (EnteredAt, till
       time), the reason, the cashier. Saved by z_sp_SyncBackDatedBill (ItemApi, POST api/Sync/Invoices).
     - z_sp_DayReportBills re-created with BackDatedAt / BackDateReason (Day Reports > Bills shows "Back dated").
   Same as the full script: 48_BackOffice_BackDatedBills.sql (z_sp_DayReportBills also in 35_BackOffice_DayReportBusinessDate.sql).

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U077_BackOffice_BackDatedBills.sql
   Then: the new ItemApi (it reads the new Day Reports columns - run this script FIRST) and the back office UI,
         then the till script + new TillService + billing page on each till. Then set the days on Settings > Till.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_SalesInvoice', 'U') IS NULL
   OR OBJECT_ID(N'dbo.z_fn_DayZs') IS NULL
BEGIN
    RAISERROR('z_tb_Setting / z_tb_SalesInvoice / z_fn_DayZs not found - run U023 and U056 first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. the setting (label, help and default set again on every run; the chosen value is kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('Till.BackDateDays', N'Till', N'Back dated bill: days back',
  N'0 = off. Above 0: Menu > Add > Back dated bill on every till (supervisor PIN and a reason) - a sale made earlier, billed and paid now, dated up to this many whole days back. Its cash counts in today''s day end.',
  1, 'number', NULL, N'0', 50);
UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;
INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO

-- 2. the back dated bills (InvDate of z_tb_SalesInvoice = the day picked on the till)
IF OBJECT_ID(N'dbo.z_tb_SalesInvoiceBackDate', 'U') IS NULL
CREATE TABLE dbo.z_tb_SalesInvoiceBackDate (
    InvoiceId  INT           NOT NULL CONSTRAINT PK_z_tb_SalesInvoiceBackDate PRIMARY KEY
                             CONSTRAINT FK_z_tb_SalesInvoiceBackDate_Invoice REFERENCES dbo.z_tb_SalesInvoice (InvoiceId),
    EnteredAt  DATETIME      NOT NULL,   -- when it was really billed (till time)
    Reason     NVARCHAR(100) NULL,
    CDate      DATETIME      NOT NULL CONSTRAINT DF_z_tb_SalesInvoiceBackDate_CDate DEFAULT (GETDATE())
);
GO

-- 3. procedures
IF OBJECT_ID(N'dbo.z_sp_SyncBackDatedBill', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_SyncBackDatedBill;
GO
-- A back dated bill of a till, after its upload (z_sp_SyncSalesInvoices): kept once (a resend is skipped).
-- Nothing when the bill is not on the back office (it comes again with the next upload).
CREATE PROCEDURE dbo.z_sp_SyncBackDatedBill
    @TerminalId INT,
    @InvoiceNo  VARCHAR(30),
    @EnteredAt  DATETIME,
    @Reason     NVARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId INT;
    SELECT @InvoiceId = InvoiceId FROM dbo.z_tb_SalesInvoice WHERE InvoiceNo = @InvoiceNo AND TerminalId = @TerminalId;
    IF @InvoiceId IS NULL OR @EnteredAt IS NULL RETURN;
    IF NOT EXISTS (SELECT 1 FROM dbo.z_tb_SalesInvoiceBackDate WHERE InvoiceId = @InvoiceId)
        INSERT dbo.z_tb_SalesInvoiceBackDate (InvoiceId, EnteredAt, Reason)
        VALUES (@InvoiceId, @EnteredAt, NULLIF(LTRIM(RTRIM(@Reason)), N''));
END
GO

IF OBJECT_ID(N'dbo.z_sp_DayReportBills', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_DayReportBills;
GO
CREATE PROCEDURE dbo.z_sp_DayReportBills
    @Date DATE, @LocationId INT = 1, @TerminalId INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    -- the day = the Zs whose business date is @Date (U056) - a Z balanced after midnight stays on its start day
    DECLARE @Z TABLE (TerminalId INT NOT NULL, ZNo INT NOT NULL, FromAt DATETIME NULL, ToAt DATETIME NULL,
                      PRIMARY KEY (TerminalId, ZNo));
    INSERT @Z (TerminalId, ZNo, FromAt, ToAt) SELECT TerminalId, ZNo, FromAt, ToAt FROM dbo.z_fn_DayZs(@Date, @LocationId, @TerminalId);

    SELECT s.InvoiceId, s.InvoiceNo, s.TerminalId, t.TerminalCode, s.ZNo, s.InvType, s.InvDate, s.CashierId,
           u.UserName AS CashierName, s.GrossAmount, s.Discount, s.NetAmount, s.Status, s.PriceType,
           (SELECT COUNT(*) FROM dbo.z_tb_SalesInvoiceItem it WHERE it.InvoiceId = s.InvoiceId) AS Lines,
           ISNULL((SELECT SUM(it.Discount) FROM dbo.z_tb_SalesInvoiceItem it WHERE it.InvoiceId = s.InvoiceId), 0) AS ItemDiscount,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.z_tb_SalesPayment p WHERE p.InvoiceId = s.InvoiceId AND p.PayType = 1), 0) AS Cash,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.z_tb_SalesPayment p WHERE p.InvoiceId = s.InvoiceId AND p.PayType = 2), 0) AS Card,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.z_tb_SalesPayment p WHERE p.InvoiceId = s.InvoiceId AND p.PayType = 5), 0) AS Bank,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.z_tb_SalesPayment p WHERE p.InvoiceId = s.InvoiceId AND p.PayType = 6), 0) AS Cheque,
           ISNULL((SELECT SUM(p.Amount) FROM dbo.z_tb_SalesPayment p WHERE p.InvoiceId = s.InvoiceId AND p.PayType NOT IN (1, 2, 5, 6)), 0) AS OtherPay,
           (SELECT TOP 1 p.RefNo FROM dbo.z_tb_SalesPayment p
            WHERE p.InvoiceId = s.InvoiceId AND p.PayType IN (5, 6) AND LTRIM(RTRIM(ISNULL(p.RefNo, ''))) <> ''
            ORDER BY p.LineNum) AS PayRef,
           CASE WHEN s.Status <> 9 THEN CAST(sg.Sign * pr.CostSum AS DECIMAL(18,2)) END AS Cost,
           CASE WHEN s.Status <> 9 THEN CAST(sg.Sign * (pr.CostedAmount * (1 - sg.DiscShare) - pr.CostSum) AS DECIMAL(18,2)) END AS Profit,
           CASE WHEN s.Status <> 9 THEN ISNULL(pr.UncostedLines, 0) ELSE 0 END AS UncostedLines,
           -- back dated bill (U077): when it was really billed and why; NULL = a normal bill
           bd.EnteredAt AS BackDatedAt, bd.Reason AS BackDateReason
    FROM dbo.z_tb_SalesInvoice s
    JOIN dbo.z_tb_Terminal t ON t.TerminalId = s.TerminalId
    LEFT JOIN dbo.z_tb_User u ON u.LoginName = s.CashierId
    LEFT JOIN dbo.z_tb_SalesInvoiceBackDate bd ON bd.InvoiceId = s.InvoiceId
    CROSS APPLY (SELECT CASE WHEN s.InvType = 2 THEN -1 ELSE 1 END AS Sign,
                        CASE WHEN s.NetAmount + s.Discount = 0 THEN CAST(0 AS DECIMAL(18,8))
                             ELSE CAST(s.Discount AS DECIMAL(18,8)) / (s.NetAmount + s.Discount) END AS DiscShare) sg
    -- line totals only (an aggregate cannot mix the bill's columns with the line's); sign and bill discount above
    OUTER APPLY (SELECT SUM(it.Qty * c.UnitCost) AS CostSum,
                        SUM(CASE WHEN c.UnitCost IS NOT NULL THEN it.Amount END) AS CostedAmount,
                        SUM(CASE WHEN c.UnitCost IS NULL THEN 1 ELSE 0 END) AS UncostedLines
                 FROM dbo.z_tb_SalesInvoiceItem it
                 LEFT JOIN dbo.z_tb_ItemDet d ON d.ItemId = it.ItemId AND d.LocationId = s.LocationId AND it.ItemId <> 0
                 CROSS APPLY (SELECT COALESCE(NULLIF(it.TillUnitCost, 0), NULLIF(it.CostPrice, 0), NULLIF(d.CostPrice, 0)) AS UnitCost) c
                 WHERE it.InvoiceId = s.InvoiceId) pr
    WHERE s.LocationId = @LocationId AND EXISTS (SELECT 1 FROM @Z z WHERE z.TerminalId = s.TerminalId AND z.ZNo = s.ZNo)
      AND (@TerminalId IS NULL OR s.TerminalId = @TerminalId)
    ORDER BY s.InvDate DESC, s.InvoiceId DESC;
END
GO
SET NOEXEC OFF;
GO
PRINT 'U077_BackOffice_BackDatedBills done: Till.BackDateDays, z_tb_SalesInvoiceBackDate, z_sp_SyncBackDatedBill, z_sp_DayReportBills.';
GO
