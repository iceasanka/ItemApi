/* =============================================================================
   53_BackOffice_CustomerPayments.sql   (2026-12-01)  - full script, same as Updates/U082_BackOffice_CustomerPayments.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the payments already saved are kept). Needs U081 (back office).

   Bank transfer & cheque report > Customer balances: a customer (e.g. HQ) pays part of the TOTAL of the bills.
     Balance = the customer's pending bills (refund bills minus) - the money on account
     - z_tb_BankChequeReceipt: a payment of a customer (cheque / transfer, ref, date, amount) + Adjust = a small
       difference closed (note needed). CreditChange = Amount + Adjust - the bills it marked received;
       SUM(CreditChange) of the active payments = the money on account (never below 0).
     - z_tb_BankChequeReceiptLine: the WHOLE bill lines a payment marked received. A bill is never part paid: money
       that does not cover the next bill stays on account and comes off the total.
     - z_fn_BankChequePending: the pending lines with their customer: the one saved on the line (U081), else the
       active customer whose short name is the reference (same rule as the WhatsApp bills, U076)
     - z_sp_BankChequeReceive: saves a payment, then marks bills received, oldest first (gets its customer saved on the
       line, logged in z_tb_BankChequeRefEdit, so a later change of a short name does not move it)
     - z_sp_BankChequeCancelReceipt: undo (the row is kept, Status 9): its bills are pending again
     - z_sp_BankChequeBalances, z_sp_BankChequeAccountBills, z_sp_BankChequeReceipts: the lists
     - z_sp_BankChequeSetStatus (office and till): refuses a line marked by a payment - cancel the payment instead
     - z_sp_BankChequeSetRef: the customer of such a line cannot be changed (the reference can)
     - z_sp_DayReportBankCheque: + ReceiptId (the payment that marked the line received)
   Bills, sales, profit and Z reports are not changed: this is only what was received for the bills.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i <this file>
   Then: the new ItemApi and back office UI. The old ItemApi keeps working after it. No till change.
   First use: bills that were paid before this must be marked received, else they count in the customer's balance.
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
IF OBJECT_ID(N'dbo.z_tb_BankChequeStatus', 'U') IS NULL OR COL_LENGTH('dbo.z_tb_BankChequeRefEdit', 'NewCustomerId') IS NULL
   OR COL_LENGTH('dbo.z_tb_SalesPayment', 'CustomerId') IS NULL
BEGIN
    RAISERROR('This is not the back office database, or U081 was not run - run it first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. tables
IF OBJECT_ID(N'dbo.z_tb_BankChequeReceipt', 'U') IS NULL
CREATE TABLE dbo.z_tb_BankChequeReceipt (
    ReceiptId    INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_z_tb_BankChequeReceipt PRIMARY KEY,
    LocationId   INT           NOT NULL,
    CustomerId   INT           NOT NULL,   -- z_tb_Customer
    PayType      INT           NOT NULL,   -- how this money came: 5 bank transfer, 6 cheque (the bills can be either)
    RefNo        VARCHAR(50)   NULL,
    ReceivedDate DATE          NOT NULL,
    Amount       DECIMAL(18,2) NOT NULL,   -- money received (0 = only a difference closed / money on account used)
    Adjust       DECIMAL(18,2) NOT NULL,   -- difference closed, not money
    CreditChange DECIMAL(18,2) NOT NULL,   -- Amount + Adjust - its bills: + kept on account, - taken from it
    Note         NVARCHAR(200) NULL,
    UserId       INT           NULL,
    CreatedAt    DATETIME      NOT NULL CONSTRAINT DF_z_tb_BankChequeReceipt_CreatedAt DEFAULT (GETDATE()),
    Status       INT           NOT NULL CONSTRAINT DF_z_tb_BankChequeReceipt_Status DEFAULT (1),   -- 1 active, 9 cancelled
    CancelUserId INT           NULL,
    CancelledAt  DATETIME      NULL,
    CancelReason NVARCHAR(200) NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_z_tb_BankChequeReceipt_Customer' AND object_id = OBJECT_ID(N'dbo.z_tb_BankChequeReceipt'))
CREATE INDEX IX_z_tb_BankChequeReceipt_Customer ON dbo.z_tb_BankChequeReceipt (CustomerId, Status) INCLUDE (LocationId, CreditChange);
GO
IF OBJECT_ID(N'dbo.z_tb_BankChequeReceiptLine', 'U') IS NULL
CREATE TABLE dbo.z_tb_BankChequeReceiptLine (
    ReceiptId INT           NOT NULL CONSTRAINT FK_z_tb_BankChequeReceiptLine_Receipt REFERENCES dbo.z_tb_BankChequeReceipt (ReceiptId),
    InvoiceId INT           NOT NULL,      -- + LineNum = the z_tb_SalesPayment line
    LineNum   INT           NOT NULL,
    Amount    DECIMAL(18,2) NOT NULL,      -- the whole line; minus on a refund bill
    CONSTRAINT PK_z_tb_BankChequeReceiptLine PRIMARY KEY (ReceiptId, InvoiceId, LineNum)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_z_tb_BankChequeReceiptLine_Line' AND object_id = OBJECT_ID(N'dbo.z_tb_BankChequeReceiptLine'))
CREATE INDEX IX_z_tb_BankChequeReceiptLine_Line ON dbo.z_tb_BankChequeReceiptLine (InvoiceId, LineNum);
GO

-- 2. the pending lines and their customer
IF OBJECT_ID(N'dbo.z_fn_BankChequePending', 'IF') IS NOT NULL DROP FUNCTION dbo.z_fn_BankChequePending;
GO
-- Pending bank transfer / cheque lines (not voided) of all dates; Amount minus on a refund bill. CustomerId = saved on
-- the line (U081), else the active customer with the reference as a short name ("HQ, HEAD OFFICE" = 2 names), else NULL.
CREATE FUNCTION dbo.z_fn_BankChequePending (@LocationId INT)
RETURNS TABLE
AS
RETURN
    SELECT p.InvoiceId, p.LineNum, s.InvoiceNo, s.InvType, s.InvDate, p.PayType, p.RefNo,
           CASE WHEN s.InvType = 2 THEN -p.Amount ELSE p.Amount END AS Amount,
           p.CustomerId AS SavedCustomerId,
           ISNULL(p.CustomerId, m.CustomerId) AS CustomerId
    FROM dbo.z_tb_SalesPayment p
    JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = p.InvoiceId
    OUTER APPLY (SELECT TOP 1 c.CustomerId FROM dbo.z_tb_Customer c
                 WHERE p.CustomerId IS NULL AND c.Status = 1 AND LTRIM(RTRIM(p.RefNo)) <> '' AND CHARINDEX(',', p.RefNo) = 0
                   AND CHARINDEX(',' + LTRIM(RTRIM(p.RefNo)) + ',', ',' + REPLACE(c.ShortName, ', ', ',') + ',') > 0
                 ORDER BY c.CustomerId) m
    WHERE p.PayType IN (5, 6) AND s.Status <> 9 AND s.LocationId = @LocationId AND p.Amount <> 0
      AND NOT EXISTS (SELECT 1 FROM dbo.z_tb_BankChequeStatus b WHERE b.InvoiceId = p.InvoiceId AND b.LineNum = p.LineNum);
GO

-- 3. save a payment
IF OBJECT_ID(N'dbo.z_sp_BankChequeReceive', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeReceive;
GO
-- A payment of the customer's total: @Amount received and / or @Adjust (a difference closed, @Note needed, never more
-- than the balance left). Money on account + this + the refund bills then mark WHOLE bills received, oldest first, and
-- stop at the first one not covered (or dated after @ReceivedDate); the rest stays on account. Amount 0 and Adjust 0 =
-- only use the money on account. @ExpectedBalance = the balance the user saw: changed since (also the same save sent
-- twice) = refused.
CREATE PROCEDURE dbo.z_sp_BankChequeReceive
    @CustomerId      INT,
    @PayType         INT,
    @RefNo           VARCHAR(50)   = NULL,
    @ReceivedDate    DATE,
    @Amount          DECIMAL(18,2) = 0,
    @Adjust          DECIMAL(18,2) = 0,
    @Note            NVARCHAR(200) = NULL,
    @ExpectedBalance DECIMAL(18,2),
    @UserId          INT           = NULL,
    @LocationId      INT           = 1
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @rc INT, @credit DECIMAL(18,2), @total DECIMAL(18,2), @pool DECIMAL(18,2), @billed DECIMAL(18,2),
            @id INT, @stop INT, @n INT, @msg NVARCHAR(400);
    DECLARE @l TABLE (Seq INT IDENTITY(1,1) PRIMARY KEY, InvoiceId INT, LineNum INT, InvDate DATETIME,
                      Amount DECIMAL(18,2), RefNo VARCHAR(30), SavedCustomerId INT);

    SET @RefNo = NULLIF(LTRIM(RTRIM(@RefNo)), '');
    SET @Note = NULLIF(LTRIM(RTRIM(@Note)), N'');
    SET @Amount = ISNULL(@Amount, 0);
    SET @Adjust = ISNULL(@Adjust, 0);

    IF @PayType IS NULL OR @PayType NOT IN (5, 6)
        RAISERROR(N'%s', 16, 1, N'Pick cheque or bank transfer.');
    IF @Amount < 0 OR @Adjust < 0
        RAISERROR(N'%s', 16, 1, N'An amount cannot be less than 0.');
    IF @Amount > 0 AND @PayType = 6 AND @RefNo IS NULL
        RAISERROR(N'%s', 16, 1, N'Enter the cheque no.');
    IF @ReceivedDate IS NULL OR @ReceivedDate > CAST(GETDATE() AS DATE)
        RAISERROR(N'%s', 16, 1, N'Pick the received date (not in the future).');
    IF @Adjust > 0 AND @Note IS NULL
        RAISERROR(N'%s', 16, 1, N'Write in the note why the difference is closed.');
    IF NOT EXISTS (SELECT 1 FROM dbo.z_tb_Customer WHERE CustomerId = @CustomerId AND Status = 1)
        RAISERROR(N'%s', 16, 1, N'This customer was not found or was deleted. Pick another one.');

    BEGIN TRAN;
    -- one at a time with z_sp_BankChequeSetStatus, z_sp_BankChequeSetRef and z_sp_BankChequeCancelReceipt
    EXEC @rc = sp_getapplock @Resource = N'z_BankChequeReceipt', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @rc < 0
        RAISERROR(N'%s', 16, 1, N'Another user is saving a payment - try again.');

    INSERT @l (InvoiceId, LineNum, InvDate, Amount, RefNo, SavedCustomerId)
    SELECT InvoiceId, LineNum, InvDate, Amount, RefNo, SavedCustomerId
    FROM dbo.z_fn_BankChequePending(@LocationId) WHERE CustomerId = @CustomerId
    ORDER BY InvDate, InvoiceId, LineNum;

    SELECT @total = ISNULL(SUM(Amount), 0) FROM @l;
    SELECT @credit = ISNULL(SUM(CreditChange), 0) FROM dbo.z_tb_BankChequeReceipt
    WHERE CustomerId = @CustomerId AND LocationId = @LocationId AND Status = 1;

    IF @ExpectedBalance IS NULL OR @total - @credit <> @ExpectedBalance
        RAISERROR(N'%s', 16, 1, N'The balance has changed since the page was loaded. Nothing was saved - check the new balance and save again.');
    IF @Adjust > 0 AND @Amount + @Adjust > @total - @credit
        RAISERROR(N'%s', 16, 1, N'The difference to close is more than the balance left.');

    IF @Amount > 0 AND @PayType = 6
    BEGIN
        SELECT @id = MIN(ReceiptId) FROM dbo.z_tb_BankChequeReceipt
        WHERE LocationId = @LocationId AND Status = 1 AND CustomerId = @CustomerId AND PayType = 6 AND RefNo = @RefNo
          AND Amount = @Amount AND ReceivedDate = @ReceivedDate;
        IF @id IS NOT NULL
        BEGIN
            SET @msg = N'This cheque is already saved (payment ' + CAST(@id AS NVARCHAR(10)) + N').';
            RAISERROR(N'%s', 16, 1, @msg);
        END
    END

    -- what can be marked: bills up to the received date; the refund bills add to the money
    DELETE @l WHERE CAST(InvDate AS DATE) > @ReceivedDate;
    SELECT @pool = @credit + @Amount + @Adjust + ISNULL(-SUM(Amount), 0) FROM @l WHERE Amount < 0;
    SELECT @stop = MIN(a.Seq) FROM @l a
    WHERE a.Amount > 0 AND (SELECT SUM(x.Amount) FROM @l x WHERE x.Amount > 0 AND x.Seq <= a.Seq) > @pool;
    DELETE @l WHERE Amount > 0 AND Seq >= @stop;   -- @stop NULL = all are covered

    SELECT @n = COUNT(*), @billed = ISNULL(SUM(Amount), 0) FROM @l;
    IF @Amount = 0 AND @Adjust = 0 AND @n = 0
        RAISERROR(N'%s', 16, 1, N'Enter the amount received (the money on account does not cover the next bill).');

    INSERT dbo.z_tb_BankChequeReceipt (LocationId, CustomerId, PayType, RefNo, ReceivedDate, Amount, Adjust, CreditChange, Note, UserId)
    VALUES (@LocationId, @CustomerId, @PayType, @RefNo, @ReceivedDate, @Amount, @Adjust, @Amount + @Adjust - @billed, @Note, @UserId);
    SET @id = SCOPE_IDENTITY();

    INSERT dbo.z_tb_BankChequeReceiptLine (ReceiptId, InvoiceId, LineNum, Amount)
    SELECT @id, InvoiceId, LineNum, Amount FROM @l;

    INSERT dbo.z_tb_BankChequeStatus (InvoiceId, LineNum, ReceivedDate, Note, UserId)
    SELECT InvoiceId, LineNum, @ReceivedDate,
           LEFT(N'Payment ' + CAST(@id AS NVARCHAR(10)) + ISNULL(N' - ' + @RefNo, N'') + ISNULL(N' - ' + @Note, N''), 200), @UserId
    FROM @l;

    -- found by the reference: the customer is saved on the line
    INSERT dbo.z_tb_BankChequeRefEdit (InvoiceId, LineNum, OldRefNo, NewRefNo, UserId, OldCustomerId, NewCustomerId)
    SELECT InvoiceId, LineNum, RefNo, RefNo, @UserId, NULL, @CustomerId FROM @l WHERE SavedCustomerId IS NULL;
    UPDATE p SET CustomerId = @CustomerId
    FROM dbo.z_tb_SalesPayment p JOIN @l l ON l.InvoiceId = p.InvoiceId AND l.LineNum = p.LineNum
    WHERE l.SavedCustomerId IS NULL;
    COMMIT;

    SELECT @id AS ReceiptId, @n AS Bills, @credit + @Amount + @Adjust - @billed AS OnAccount,
           @total - @credit - @Amount - @Adjust AS Balance;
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

-- 4. cancel a payment
IF OBJECT_ID(N'dbo.z_sp_BankChequeCancelReceipt', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeCancelReceipt;
GO
-- Entered by mistake / a returned cheque: its bills are pending again and its money is off the account. The row is
-- kept (Status 9). Refused when a later payment already used its money on account: cancel that one first.
CREATE PROCEDURE dbo.z_sp_BankChequeCancelReceipt
    @ReceiptId  INT,
    @Reason     NVARCHAR(200),
    @UserId     INT = NULL,
    @LocationId INT = 1
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @rc INT, @cust INT, @change DECIMAL(18,2), @credit DECIMAL(18,2);
    SET @Reason = NULLIF(LTRIM(RTRIM(@Reason)), N'');
    IF @Reason IS NULL
        RAISERROR(N'%s', 16, 1, N'Write why the payment is cancelled.');

    BEGIN TRAN;
    EXEC @rc = sp_getapplock @Resource = N'z_BankChequeReceipt', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @rc < 0
        RAISERROR(N'%s', 16, 1, N'Another user is saving a payment - try again.');

    SELECT @cust = CustomerId, @change = CreditChange
    FROM dbo.z_tb_BankChequeReceipt WHERE ReceiptId = @ReceiptId AND LocationId = @LocationId AND Status = 1;
    IF @cust IS NULL
        RAISERROR(N'%s', 16, 1, N'This payment was not found or is already cancelled.');

    SELECT @credit = ISNULL(SUM(CreditChange), 0) FROM dbo.z_tb_BankChequeReceipt
    WHERE CustomerId = @cust AND LocationId = @LocationId AND Status = 1;
    IF @credit - @change < 0
        RAISERROR(N'%s', 16, 1, N'A later payment used the money this one left on account - cancel the later payment first.');

    UPDATE dbo.z_tb_BankChequeReceipt
    SET Status = 9, CancelUserId = @UserId, CancelledAt = GETDATE(), CancelReason = @Reason
    WHERE ReceiptId = @ReceiptId;

    DELETE b FROM dbo.z_tb_BankChequeStatus b
    JOIN dbo.z_tb_BankChequeReceiptLine rl ON rl.InvoiceId = b.InvoiceId AND rl.LineNum = b.LineNum
    WHERE rl.ReceiptId = @ReceiptId;
    COMMIT;

    SELECT 1 AS Changed;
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

-- 5. lists
IF OBJECT_ID(N'dbo.z_sp_BankChequeBalances', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeBalances;
GO
-- every customer with pending bills, money on account or a payment before. Balance minus = paid more than the bills.
CREATE PROCEDURE dbo.z_sp_BankChequeBalances
    @LocationId INT = 1
AS
BEGIN
    SET NOCOUNT ON;
    SELECT c.CustomerId, c.Name AS CustomerName, c.ShortName, CAST(CASE WHEN c.Status = 1 THEN 1 ELSE 0 END AS BIT) AS Active,
           ISNULL(b.Bills, 0) AS Bills, ISNULL(b.Total, 0) AS BillsTotal, ISNULL(r.Credit, 0) AS OnAccount,
           ISNULL(b.Total, 0) - ISNULL(r.Credit, 0) AS Balance
    FROM dbo.z_tb_Customer c
    LEFT JOIN (SELECT CustomerId, COUNT(*) AS Bills, SUM(Amount) AS Total
               FROM dbo.z_fn_BankChequePending(@LocationId) GROUP BY CustomerId) b ON b.CustomerId = c.CustomerId
    LEFT JOIN (SELECT CustomerId, SUM(CreditChange) AS Credit FROM dbo.z_tb_BankChequeReceipt
               WHERE LocationId = @LocationId AND Status = 1 GROUP BY CustomerId) r ON r.CustomerId = c.CustomerId
    WHERE b.CustomerId IS NOT NULL OR r.CustomerId IS NOT NULL
    ORDER BY c.Name;
END
GO
IF OBJECT_ID(N'dbo.z_sp_BankChequeAccountBills', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeAccountBills;
GO
-- the customer's pending lines in the order they are marked (oldest first)
CREATE PROCEDURE dbo.z_sp_BankChequeAccountBills
    @CustomerId INT, @LocationId INT = 1
AS
BEGIN
    SET NOCOUNT ON;
    SELECT InvoiceId, LineNum, InvoiceNo, InvType, InvDate, PayType, RefNo, Amount
    FROM dbo.z_fn_BankChequePending(@LocationId) WHERE CustomerId = @CustomerId
    ORDER BY InvDate, InvoiceId, LineNum;
END
GO
IF OBJECT_ID(N'dbo.z_sp_BankChequeReceipts', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeReceipts;
GO
-- the customer's newest @Top payments (cancelled too), one row per bill line; a payment that marked no bill = one row
CREATE PROCEDURE dbo.z_sp_BankChequeReceipts
    @CustomerId INT, @LocationId INT = 1, @Top INT = 100
AS
BEGIN
    SET NOCOUNT ON;
    SELECT r.ReceiptId, r.PayType, r.RefNo, CAST(r.ReceivedDate AS DATETIME) AS ReceivedDate, r.Amount, r.Adjust, r.CreditChange,
           r.Note, ISNULL(u.UserName, u.LoginName) AS UserName, r.CreatedAt, r.Status,
           ISNULL(cu.UserName, cu.LoginName) AS CancelledBy, r.CancelledAt, r.CancelReason,
           s.InvoiceNo, s.InvDate, rl.Amount AS BillAmount
    FROM (SELECT TOP (@Top) * FROM dbo.z_tb_BankChequeReceipt
          WHERE CustomerId = @CustomerId AND LocationId = @LocationId ORDER BY ReceiptId DESC) r
    LEFT JOIN dbo.z_tb_BankChequeReceiptLine rl ON rl.ReceiptId = r.ReceiptId
    LEFT JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = rl.InvoiceId
    LEFT JOIN dbo.z_tb_User u ON u.UserId = r.UserId
    LEFT JOIN dbo.z_tb_User cu ON cu.UserId = r.CancelUserId
    ORDER BY r.ReceiptId DESC, s.InvDate, rl.InvoiceId, rl.LineNum;
END
GO

-- 6. the procs that were there before
IF OBJECT_ID(N'dbo.z_sp_BankChequeSetStatus', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeSetStatus;
GO
-- Bank transfer & cheque report: the ticked payment lines -> received (@Received 1, on @ReceivedDate with @Note;
-- already received = date / note changed) or back to pending (@Received 0, the row removed).
-- Only bank transfer (5) / cheque (6) lines of bills of @LocationId that are not voided. Returns Changed.
-- U082: a line marked by a customer payment is refused (office and till) - that payment is cancelled instead.
CREATE PROCEDURE dbo.z_sp_BankChequeSetStatus
    @Received     BIT,
    @ReceivedDate DATE          = NULL,
    @Note         NVARCHAR(200) = NULL,
    @UserId       INT           = NULL,
    @LocationId   INT           = 1,
    @Keys         dbo.z_tt_BankChequeKey READONLY
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @n INT, @rc INT, @msg NVARCHAR(400);
    IF NOT EXISTS (SELECT 1 FROM @Keys)
        RAISERROR(N'%s', 16, 1, N'Tick at least one bank transfer or cheque.');
    IF EXISTS (SELECT 1 FROM @Keys k
               WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_SalesPayment p
                                 JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = p.InvoiceId
                                 WHERE p.InvoiceId = k.InvoiceId AND p.LineNum = k.LineNum AND p.PayType IN (5, 6)
                                   AND s.Status <> 9 AND s.LocationId = @LocationId))
        RAISERROR(N'%s', 16, 1, N'A ticked line is not a bank transfer / cheque of a bill here (or the bill was voided).');
    IF @Received = 1
    BEGIN
        IF @ReceivedDate IS NULL
            RAISERROR(N'%s', 16, 1, N'Pick the date it was received.');
        IF @ReceivedDate > CAST(GETDATE() AS DATE)
            RAISERROR(N'%s', 16, 1, N'The received date cannot be in the future.');
        IF EXISTS (SELECT 1 FROM @Keys k JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = k.InvoiceId
                   WHERE CAST(s.InvDate AS DATE) > @ReceivedDate)
            RAISERROR(N'%s', 16, 1, N'The received date is before the bill date of a ticked line.');
    END

    BEGIN TRAN;
    EXEC @rc = sp_getapplock @Resource = N'z_BankChequeReceipt', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @rc < 0
        RAISERROR(N'%s', 16, 1, N'Another user is saving a payment - try again.');
    SELECT TOP 1 @msg = N'Bill ' + s.InvoiceNo + N' was marked by customer payment ' + CAST(r.ReceiptId AS NVARCHAR(10))
                      + N'. To change it, cancel that payment (back office > Bank & cheque report > Customer balances).'
    FROM @Keys k
    JOIN dbo.z_tb_BankChequeReceiptLine rl ON rl.InvoiceId = k.InvoiceId AND rl.LineNum = k.LineNum
    JOIN dbo.z_tb_BankChequeReceipt r ON r.ReceiptId = rl.ReceiptId AND r.Status = 1
    JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = k.InvoiceId;
    IF @msg IS NOT NULL
        RAISERROR(N'%s', 16, 1, @msg);

    IF @Received = 1
    BEGIN
        UPDATE b SET ReceivedDate = @ReceivedDate, Note = NULLIF(LTRIM(RTRIM(@Note)), N''), UserId = @UserId, MarkedAt = GETDATE()
        FROM dbo.z_tb_BankChequeStatus b WITH (UPDLOCK, HOLDLOCK)
        JOIN @Keys k ON k.InvoiceId = b.InvoiceId AND k.LineNum = b.LineNum;
        SET @n = @@ROWCOUNT;

        INSERT dbo.z_tb_BankChequeStatus (InvoiceId, LineNum, ReceivedDate, Note, UserId)
        SELECT k.InvoiceId, k.LineNum, @ReceivedDate, NULLIF(LTRIM(RTRIM(@Note)), N''), @UserId
        FROM @Keys k
        WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_BankChequeStatus b WHERE b.InvoiceId = k.InvoiceId AND b.LineNum = k.LineNum);
        SET @n = @n + @@ROWCOUNT;
    END
    ELSE
    BEGIN
        DELETE b FROM dbo.z_tb_BankChequeStatus b
        JOIN @Keys k ON k.InvoiceId = b.InvoiceId AND k.LineNum = b.LineNum;
        SET @n = @@ROWCOUNT;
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
IF OBJECT_ID(N'dbo.z_sp_BankChequeSetRef', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeSetRef;
GO
-- Bank transfer & cheque report: change the reference / cheque no of one payment line (bank transfer 5 / cheque 6
-- of a bill of @LocationId, not voided). Empty = no reference. The change is logged. Returns Changed (0 = same as before).
-- U081: @SetCustomer 1 = also the customer of the line (@CustomerId NULL = none); 0 (older ItemApi) = customer kept.
-- U082: the customer of a line marked by a customer payment cannot be changed (the reference can).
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

    DECLARE @old VARCHAR(30), @oldCust INT, @n INT, @rc INT;
    SET @RefNo = NULLIF(LTRIM(RTRIM(@RefNo)), '');
    SET @n = 0;

    BEGIN TRAN;
    EXEC @rc = sp_getapplock @Resource = N'z_BankChequeReceipt', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @rc < 0
        RAISERROR(N'%s', 16, 1, N'Another user is saving a payment - try again.');
    SELECT @old = p.RefNo, @oldCust = p.CustomerId
    FROM dbo.z_tb_SalesPayment p WITH (UPDLOCK, HOLDLOCK)
    JOIN dbo.z_tb_SalesInvoice s ON s.InvoiceId = p.InvoiceId
    WHERE p.InvoiceId = @InvoiceId AND p.LineNum = @LineNum AND p.PayType IN (5, 6)
      AND s.Status <> 9 AND s.LocationId = @LocationId;
    IF @@ROWCOUNT = 0
        RAISERROR(N'%s', 16, 1, N'This line is not a bank transfer / cheque of a bill here (or the bill was voided).');

    IF ISNULL(@SetCustomer, 0) = 0 SET @CustomerId = @oldCust;
    IF ISNULL(@oldCust, 0) <> ISNULL(@CustomerId, 0)
       AND EXISTS (SELECT 1 FROM dbo.z_tb_BankChequeReceiptLine rl
                   JOIN dbo.z_tb_BankChequeReceipt r ON r.ReceiptId = rl.ReceiptId AND r.Status = 1
                   WHERE rl.InvoiceId = @InvoiceId AND rl.LineNum = @LineNum)
        RAISERROR(N'%s', 16, 1, N'This bill was marked by a customer payment - cancel that payment before changing the customer.');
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
-- U082: + ReceiptId (the customer payment that marked the line received; NULL = marked by hand / pending).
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
           p.CustomerId, c.Name AS CustomerName, rc.ReceiptId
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
    OUTER APPLY (SELECT TOP 1 r.ReceiptId FROM dbo.z_tb_BankChequeReceiptLine rl
                 JOIN dbo.z_tb_BankChequeReceipt r ON r.ReceiptId = rl.ReceiptId AND r.Status = 1
                 WHERE rl.InvoiceId = p.InvoiceId AND rl.LineNum = p.LineNum ORDER BY r.ReceiptId DESC) rc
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
PRINT 'U082 back office: customer payments and balances (z_tb_BankChequeReceipt).';
GO
