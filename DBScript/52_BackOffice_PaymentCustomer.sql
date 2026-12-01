/* =============================================================================
   52_BackOffice_PaymentCustomer.sql   (2026-12-01)  - full script, same as Updates/U081_BackOffice_PaymentCustomer.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the customers already saved are kept). Needs U074 and U076.

   The customer of a bank transfer / cheque is kept by CustomerId, beside the slip / cheque number:
     - z_tb_SalesPayment + CustomerId (NULL = none picked; old bills are not changed)
     - z_tb_BankChequeRefEdit + OldCustomerId / NewCustomerId (a customer changed on the report is logged)
     - new type z_tt_SalesPaymentCustomer; z_sp_SyncSalesInvoices + @PayCustomers: saved in the same transaction as
       the bill. Nothing else in it is changed. The old ItemApi does not send it and keeps working.
     - z_sp_BankChequeSetRef + @SetCustomer / @CustomerId: correct the customer on the report
     - z_sp_DayReportBankCheque + CustomerId / CustomerName (joined to z_tb_Customer)
   WhatsApp bills (new ItemApi): the bill's CustomerId is used; no CustomerId = by the short name as before (U076).

   Order: this script, the new ItemApi and the back office UI; then on each till U081_Till_PaymentCustomer.sql,
   the new TillService and billing page. Run it when no till is uploading, or a till just sends its bills again.
   Run:  sqlcmd -S <server> -d easyway -E -I -b -i <this file>
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO
IF OBJECT_ID(N'dbo.z_tb_SalesPayment', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_BankChequeRefEdit', 'U') IS NULL
   OR OBJECT_ID(N'dbo.z_sp_SyncSalesInvoices', 'P') IS NULL OR COL_LENGTH('dbo.z_tb_Customer', 'ShortName') IS NULL
BEGIN
    RAISERROR('This is not the back office database, or U074 / U076 was not run - run them first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. columns
IF COL_LENGTH('dbo.z_tb_SalesPayment', 'CustomerId') IS NULL
    ALTER TABLE dbo.z_tb_SalesPayment ADD CustomerId INT NULL;             -- z_tb_Customer, bank transfer / cheque only
GO
IF COL_LENGTH('dbo.z_tb_BankChequeRefEdit', 'OldCustomerId') IS NULL
    ALTER TABLE dbo.z_tb_BankChequeRefEdit ADD OldCustomerId INT NULL;
GO
IF COL_LENGTH('dbo.z_tb_BankChequeRefEdit', 'NewCustomerId') IS NULL
    ALTER TABLE dbo.z_tb_BankChequeRefEdit ADD NewCustomerId INT NULL;
GO

-- 2. bill upload (the proc uses the type, so it goes first). All or nothing: a till never finds the proc missing.
SET XACT_ABORT ON;
BEGIN TRAN;
GO
IF OBJECT_ID(N'dbo.z_sp_SyncSalesInvoices', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_SyncSalesInvoices;
IF TYPE_ID(N'dbo.z_tt_SalesPaymentCustomer') IS NOT NULL DROP TYPE dbo.z_tt_SalesPaymentCustomer;
GO
-- column order must match the DataTable built in AppDbContext.StockLedger.cs
CREATE TYPE dbo.z_tt_SalesPaymentCustomer AS TABLE (
    InvoiceNo  VARCHAR(30) NOT NULL,
    LineNum    INT         NOT NULL,
    CustomerId INT         NOT NULL,
    PRIMARY KEY (InvoiceNo, LineNum)
);
GO
-- Uploads a batch of invoices from ONE till. Invoices already on the server are skipped
-- (Result = 'Duplicate'), so a till can resend after a lost reply. Returns one row per invoice sent.
CREATE PROCEDURE dbo.z_sp_SyncSalesInvoices
    @TerminalId  INT,
    @Invoices    dbo.z_tt_SalesInvoice READONLY,
    @Items       dbo.z_tt_SalesInvoiceItem READONLY,
    @Payments    dbo.z_tt_SalesPayment READONLY,
    -- U081: the customer picked for a bank transfer / cheque line; not sent by an older ItemApi (= empty)
    @PayCustomers dbo.z_tt_SalesPaymentCustomer READONLY
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @LocationId INT, @TerminalCode VARCHAR(10), @Moves dbo.z_tt_StockMovement, @z INT;
    DECLARE @new TABLE (InvoiceNo VARCHAR(30) PRIMARY KEY);
    DECLARE @map TABLE (InvoiceId INT, InvoiceNo VARCHAR(30) PRIMARY KEY);

    SELECT @LocationId = LocationId, @TerminalCode = TerminalCode
    FROM dbo.z_tb_Terminal WHERE TerminalId = @TerminalId AND Status = 1;

    IF @LocationId IS NULL
        RAISERROR(N'%s', 16, 1, N'Terminal is not registered or is disabled.');
    IF EXISTS (SELECT 1 FROM @Invoices WHERE InvoiceNo NOT LIKE @TerminalCode + '-%')
        RAISERROR(N'%s', 16, 1, N'Invoice number does not belong to this terminal.');
    IF EXISTS (SELECT 1 FROM @Invoices WHERE InvType NOT IN (1, 2) OR Status NOT IN (1, 9) OR PriceType NOT IN (1, 2))
        RAISERROR(N'%s', 16, 1, N'Invalid InvType, Status or PriceType.');
    IF EXISTS (SELECT 1 FROM @Items WHERE PriceType NOT IN (1, 2))
        RAISERROR(N'%s', 16, 1, N'Invalid line PriceType.');

    BEGIN TRAN;
        INSERT @new
        SELECT i.InvoiceNo FROM @Invoices i
        WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_SalesInvoice s WITH (UPDLOCK, HOLDLOCK) WHERE s.InvoiceNo = i.InvoiceNo);

        INSERT dbo.z_tb_SalesInvoice
            (InvoiceNo, TerminalId, LocationId, ZNo, InvoiceSeq, InvType, InvDate, CashierId, GrossAmount, Discount, NetAmount, Status, PriceType)
        OUTPUT inserted.InvoiceId, inserted.InvoiceNo INTO @map
        SELECT i.InvoiceNo, @TerminalId, @LocationId, i.ZNo, i.InvoiceSeq, i.InvType, i.InvDate, i.CashierId,
               i.GrossAmount, i.Discount, i.NetAmount, i.Status, i.PriceType
        FROM @Invoices i JOIN @new n ON n.InvoiceNo = i.InvoiceNo;

        INSERT dbo.z_tb_SalesInvoiceItem (InvoiceId, LineNum, ItemId, Qty, UnitPrice, CostPrice, Discount, Amount, LineDescrip, PriceType, TillUnitCost)
        SELECT m.InvoiceId, it.LineNum, it.ItemId, it.Qty, it.UnitPrice, b.AvgCost, it.Discount, it.Amount,
               CASE WHEN it.ItemId = 0 THEN it.LineDescrip END,
               ISNULL(it.PriceType, inv.PriceType), it.UnitCost
        FROM @Items it
        JOIN @map m ON m.InvoiceNo = it.InvoiceNo
        JOIN @Invoices inv ON inv.InvoiceNo = it.InvoiceNo
        LEFT JOIN dbo.z_tb_StockBalance b ON b.LocationId = @LocationId AND b.ItemId = it.ItemId;

        -- a customer id that is not here is left out (never stops the bill)
        INSERT dbo.z_tb_SalesPayment (InvoiceId, LineNum, PayType, Amount, RefNo, CustomerId)
        SELECT m.InvoiceId, p.LineNum, p.PayType, p.Amount, p.RefNo, c.CustomerId
        FROM @Payments p JOIN @map m ON m.InvoiceNo = p.InvoiceNo
        LEFT JOIN @PayCustomers pc ON pc.InvoiceNo = p.InvoiceNo AND pc.LineNum = p.LineNum AND p.PayType IN (5, 6)
        LEFT JOIN dbo.z_tb_Customer c ON c.CustomerId = pc.CustomerId;

        -- stock: sale -Qty (TxnType 3), refund +Qty (TxnType 4); cancelled invoices don't move stock;
        -- "other item" lines (ItemId 0) are not in the item list, so they have no stock
        INSERT @Moves (TxnType, DocNo, DocLineNo, ItemId, Qty, CostPrice, SellPrice, TerminalId, ZNo, TxnDate)
        SELECT CASE WHEN i.InvType = 2 THEN 4 ELSE 3 END,
               i.InvoiceNo, it.LineNum, it.ItemId,
               CASE WHEN i.InvType = 2 THEN it.Qty ELSE -it.Qty END,
               b.AvgCost, it.UnitPrice, @TerminalId, i.ZNo, i.InvDate
        FROM @Invoices i
        JOIN @new n ON n.InvoiceNo = i.InvoiceNo
        JOIN @Items it ON it.InvoiceNo = i.InvoiceNo
        LEFT JOIN dbo.z_tb_StockBalance b ON b.LocationId = @LocationId AND b.ItemId = it.ItemId
        WHERE i.Status <> 9 AND it.ItemId <> 0;

        EXEC dbo.z_sp_PostStockMovements @LocationId = @LocationId, @Moves = @Moves;

        UPDATE dbo.z_tb_Terminal SET LastSyncAt = GETDATE() WHERE TerminalId = @TerminalId;
    COMMIT;

    -- late invoices for a Z that was a mismatch: check that Z again
    DECLARE zc CURSOR LOCAL FAST_FORWARD FOR
        SELECT DISTINCT z.ZNo
        FROM dbo.z_tb_ZReport z
        JOIN @Invoices i ON i.ZNo = z.ZNo
        JOIN @new n ON n.InvoiceNo = i.InvoiceNo
        WHERE z.TerminalId = @TerminalId AND z.Status = 4;
    OPEN zc;
    FETCH NEXT FROM zc INTO @z;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        EXEC dbo.z_sp_ReconcileZReport @TerminalId = @TerminalId, @ZNo = @z, @Silent = 1;
        FETCH NEXT FROM zc INTO @z;
    END
    CLOSE zc;
    DEALLOCATE zc;

    SELECT i.InvoiceNo, CASE WHEN n.InvoiceNo IS NULL THEN 'Duplicate' ELSE 'Inserted' END AS Result
    FROM @Invoices i
    LEFT JOIN @new n ON n.InvoiceNo = i.InvoiceNo;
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
-- a failed step above: the old proc comes back
IF @@TRANCOUNT > 0
BEGIN
    IF OBJECT_ID(N'dbo.z_sp_SyncSalesInvoices', 'P') IS NULL
    BEGIN
        ROLLBACK;
        RAISERROR('z_sp_SyncSalesInvoices was not updated - the old one is kept. Run the script again.', 16, 1);
        SET NOEXEC ON;
    END
    ELSE COMMIT;
END
SET XACT_ABORT OFF;
GO

-- 3. the report
IF OBJECT_ID(N'dbo.z_sp_BankChequeSetRef', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeSetRef;
GO
-- Bank transfer & cheque report: change the reference / cheque no of one payment line (bank transfer 5 / cheque 6
-- of a bill of @LocationId, not voided). Empty = no reference. The change is logged. Returns Changed (0 = same as before).
-- U081: @SetCustomer 1 = also the customer of the line (@CustomerId NULL = none); 0 (older ItemApi) = customer kept.
CREATE PROCEDURE dbo.z_sp_BankChequeSetRef
    @InvoiceId  INT,
    @LineNum    INT,
    @RefNo      VARCHAR(30) = NULL,
    @UserId     INT         = NULL,
    @LocationId INT         = 1,
    @SetCustomer BIT        = 0,
    @CustomerId INT         = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @old VARCHAR(30), @oldCust INT, @n INT;
    SET @RefNo = NULLIF(LTRIM(RTRIM(@RefNo)), '');
    SET @n = 0;

    BEGIN TRAN;
    SELECT @old = p.RefNo, @oldCust = p.CustomerId
    FROM dbo.z_tb_SalesPayment p WITH (UPDLOCK, HOLDLOCK)
    JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = p.InvoiceId
    WHERE p.InvoiceId = @InvoiceId AND p.LineNum = @LineNum AND p.PayType IN (5, 6)
      AND s.Status <> 9 AND s.LocationId = @LocationId;
    IF @@ROWCOUNT = 0
        RAISERROR(N'%s', 16, 1, N'This line is not a bank transfer / cheque of a bill here (or the bill was voided).');

    IF ISNULL(@SetCustomer, 0) = 0 SET @CustomerId = @oldCust;
    -- a deleted customer may stay on the line, but cannot be picked
    IF @CustomerId IS NOT NULL AND ISNULL(@oldCust, 0) <> @CustomerId
       AND NOT EXISTS (SELECT 1 FROM dbo.z_tb_Customer WHERE CustomerId = @CustomerId AND Status = 1)
        RAISERROR(N'%s', 16, 1, N'This customer was not found or was deleted. Pick another one.');

    IF ISNULL(@old, '') <> ISNULL(@RefNo, '') OR ISNULL(@oldCust, 0) <> ISNULL(@CustomerId, 0)
    BEGIN
        UPDATE dbo.z_tb_SalesPayment SET RefNo = @RefNo, CustomerId = @CustomerId
        WHERE InvoiceId = @InvoiceId AND LineNum = @LineNum;
        INSERT dbo.z_tb_BankChequeRefEdit (InvoiceId, LineNum, OldRefNo, NewRefNo, UserId, OldCustomerId, NewCustomerId)
        VALUES (@InvoiceId, @LineNum, @old, @RefNo, @UserId, @oldCust, @CustomerId);
        SET @n = 1;
    END
    COMMIT;

    SELECT @n AS Changed;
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

IF OBJECT_ID(N'dbo.z_sp_DayReportBankCheque', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_DayReportBankCheque;
GO
-- Bank transfer (5) and cheque (6) payments of the bills dated @From..@To (both included), oldest first (U042).
-- Voided bills (Status 9) left out; refund bills (InvType 2) negative, like the till Z. @PayType NULL = both.
-- U060: + the received status (z_tb_BankChequeStatus); @Status NULL = all, 0 = pending only, 1 = received only.
-- U081: + CustomerId, CustomerName (the customer of the line, also when deleted since; NULL = none picked). A change of
-- the customer only is not an edit of the reference.
-- U074: + OrigRefNo (the till's reference before the first edit), RefEditedBy, RefEditedAt (NULL = never edited).
CREATE PROCEDURE dbo.z_sp_DayReportBankCheque
    @From DATE, @To DATE, @LocationId INT = 1, @TerminalId INT = NULL, @PayType INT = NULL, @Status INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @F DATETIME, @T DATETIME;
    SET @F = @From;
    SET @T = DATEADD(DAY, 1, CAST(@To AS DATETIME));

    SELECT s.InvoiceId, s.InvoiceNo, s.TerminalId, t.TerminalCode, s.ZNo, s.InvType, s.InvDate, s.CashierId,
           u.UserName AS CashierName, s.NetAmount, p.LineNum, p.PayType,
           CASE WHEN s.InvType = 2 THEN -p.Amount ELSE p.Amount END AS Amount,
           p.RefNo,
           CAST(CASE WHEN b.InvoiceId IS NULL THEN 0 ELSE 1 END AS BIT) AS Received,
           CAST(b.ReceivedDate AS DATETIME) AS ReceivedDate, b.Note AS ReceivedNote,
           ISNULL(mu.UserName, mu.LoginName) AS ReceivedBy, b.MarkedAt,
           fe.OldRefNo AS OrigRefNo, ISNULL(eu.UserName, eu.LoginName) AS RefEditedBy, le.EditedAt AS RefEditedAt,
           p.CustomerId, c.Name AS CustomerName
    FROM dbo.z_tb_SalesInvoice s
    JOIN dbo.z_tb_SalesPayment p ON p.InvoiceId = s.InvoiceId
    JOIN dbo.z_tb_Terminal t ON t.TerminalId = s.TerminalId
    LEFT JOIN dbo.z_tb_User u ON u.LoginName = s.CashierId
    LEFT JOIN dbo.z_tb_BankChequeStatus b ON b.InvoiceId = p.InvoiceId AND b.LineNum = p.LineNum
    LEFT JOIN dbo.z_tb_User mu ON mu.UserId = b.UserId
    LEFT JOIN dbo.z_tb_Customer c ON c.CustomerId = p.CustomerId
    OUTER APPLY (SELECT TOP 1 e.OldRefNo FROM dbo.z_tb_BankChequeRefEdit e
                 WHERE e.InvoiceId = p.InvoiceId AND e.LineNum = p.LineNum
                   AND ISNULL(e.OldRefNo, '') <> ISNULL(e.NewRefNo, '') ORDER BY e.EditId) fe
    OUTER APPLY (SELECT TOP 1 e.UserId, e.EditedAt FROM dbo.z_tb_BankChequeRefEdit e
                 WHERE e.InvoiceId = p.InvoiceId AND e.LineNum = p.LineNum
                   AND ISNULL(e.OldRefNo, '') <> ISNULL(e.NewRefNo, '') ORDER BY e.EditId DESC) le
    LEFT JOIN dbo.z_tb_User eu ON eu.UserId = le.UserId
    WHERE s.InvDate >= @F AND s.InvDate < @T AND s.LocationId = @LocationId AND s.Status <> 9
      AND p.PayType IN (5, 6)
      AND (@PayType IS NULL OR p.PayType = @PayType)
      AND (@TerminalId IS NULL OR s.TerminalId = @TerminalId)
      AND (@Status IS NULL OR (@Status = 0 AND b.InvoiceId IS NULL) OR (@Status = 1 AND b.InvoiceId IS NOT NULL))
    ORDER BY s.InvDate, s.InvoiceId, p.LineNum;
END
GO
SET NOEXEC OFF;
GO
PRINT 'U081 back office: customer of a bank transfer / cheque (z_tb_SalesPayment.CustomerId).';
GO
