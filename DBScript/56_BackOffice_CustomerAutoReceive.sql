/* =============================================================================
   56_BackOffice_CustomerAutoReceive.sql   (2026-12-17)
   Full script for a back office db (easyway), run after 55_BackOffice_RemoteAccess.sql. SQL Server 2008 R2 and newer.
   Safe to run again.

   What changes (Customers page > "Mark bank transfer / cheque bills received automatically"):
     For own use (Home, shop consumption ...) no money comes, so those bills should not stay Pending in the Bank
     transfer & cheque report.
     - z_tb_Customer + AutoReceive BIT (default 0 = off, everything as before)
     - z_tb_SalesPayment + AutoReceivedAt: when the line was marked by this (each line only once, so a line set back
       to pending by hand stays pending)
     - new proc z_sp_BankChequeAutoReceive: marks received the pending bank transfer / cheque lines of those customers
       (received on the bill date, note "Auto - <customer>"). ItemApi calls it before it reads the report, the till's
       list and the customer balances - nothing changes in the till upload or the existing procs.
   Bills, sales, profit and Z reports are not changed.
   Needs 53_ (customer payments). Same as the update script: Updates\U086_BackOffice_CustomerAutoReceive.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i 56_BackOffice_CustomerAutoReceive.sql
   Then: the new ItemApi of 2026-12-17 (it reads the new customer column - run this script FIRST) and the back office
   UI. No till change. The old ItemApi keeps working after it.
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
IF OBJECT_ID(N'dbo.z_fn_BankChequePending', 'IF') IS NULL OR OBJECT_ID(N'dbo.z_tb_BankChequeStatus', 'U') IS NULL
BEGIN
    RAISERROR('This is not the back office database, or U082 was not run - run it first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

IF COL_LENGTH('dbo.z_tb_Customer', 'AutoReceive') IS NULL
    ALTER TABLE dbo.z_tb_Customer ADD AutoReceive BIT NOT NULL CONSTRAINT DF_z_tb_Customer_AutoReceive DEFAULT (0);
GO
IF COL_LENGTH('dbo.z_tb_SalesPayment', 'AutoReceivedAt') IS NULL
    ALTER TABLE dbo.z_tb_SalesPayment ADD AutoReceivedAt DATETIME NULL;
GO

IF OBJECT_ID(N'dbo.z_sp_BankChequeAutoReceive', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_BankChequeAutoReceive;
GO
-- Marks received the pending bank transfer / cheque lines (refund bills too, all dates) of the customers with
-- AutoReceive on: received on the bill date, note "Auto - <customer>", no user. The customer of a line is the one of
-- z_fn_BankChequePending (picked at the till, else the reference = a short name). Each line only once
-- (z_tb_SalesPayment.AutoReceivedAt). The till sends @TerminalId instead of @LocationId. No result set.
CREATE PROCEDURE dbo.z_sp_BankChequeAutoReceive
    @LocationId INT = NULL,
    @TerminalId INT = NULL
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @rc INT;
    DECLARE @l TABLE (InvoiceId INT NOT NULL, LineNum INT NOT NULL, InvDate DATETIME NOT NULL, Name NVARCHAR(100),
                      PRIMARY KEY (InvoiceId, LineNum));

    IF @LocationId IS NULL
        SELECT @LocationId = LocationId FROM dbo.z_tb_Terminal WHERE TerminalId = @TerminalId;
    IF NOT EXISTS (SELECT 1 FROM dbo.z_tb_Customer WHERE Status = 1 AND AutoReceive = 1)
        RETURN 0;

    BEGIN TRAN;
    -- one at a time with the payments and the received marks; busy = the next read does it
    EXEC @rc = sp_getapplock @Resource = N'z_BankChequeReceipt', @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 5000;
    IF @rc >= 0
    BEGIN
        INSERT @l (InvoiceId, LineNum, InvDate, Name)
        SELECT f.InvoiceId, f.LineNum, f.InvDate, c.Name
        FROM dbo.z_fn_BankChequePending(@LocationId) f
        JOIN dbo.z_tb_Customer c ON c.CustomerId = f.CustomerId AND c.Status = 1 AND c.AutoReceive = 1
        JOIN dbo.z_tb_SalesPayment p ON p.InvoiceId = f.InvoiceId AND p.LineNum = f.LineNum
        WHERE p.AutoReceivedAt IS NULL;

        INSERT dbo.z_tb_BankChequeStatus (InvoiceId, LineNum, ReceivedDate, Note, UserId)
        SELECT InvoiceId, LineNum, CAST(InvDate AS DATE), LEFT(N'Auto - ' + ISNULL(Name, N''), 200), NULL
        FROM @l;

        UPDATE p SET AutoReceivedAt = GETDATE()
        FROM dbo.z_tb_SalesPayment p JOIN @l l ON l.InvoiceId = p.InvoiceId AND l.LineNum = p.LineNum;
    END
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
SET NOEXEC OFF;
GO
PRINT '56 back office: bank transfer / cheque bills of own-use customers marked received (z_tb_Customer.AutoReceive).';
GO
