/* =============================================================================
   57_BackOffice_CashMoveDelete.sql   (2026-12-17)
   Full script for a back office db (easyway), run after 56_BackOffice_CustomerAutoReceive.sql. SQL Server 2008 R2 and newer.
   Safe to run again.

   What changes (Reports > Paid in / Paid out > delete a row, with a password):
     - new table z_tb_CashMovementDeleted: every deleted paid in / paid out, with who and when (nothing is lost)
     - new proc z_sp_CashMoveDelete: moves one paid in / paid out there, so every report leaves it out. Opening cash
       cannot be deleted; a paid out whose supplier PAYMENT is still in the supplier ledger cannot either.
     - z_sp_SyncCashMovements re-created: a till that sends a deleted row again does not bring it back
   The till's own database is not changed (its X / Z slips stay as printed).
   Needs 21_ and 26_. Same as the update script: Updates\U087_BackOffice_CashMoveDelete.sql.
   Run this again if 21_ is ever run again.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i 57_BackOffice_CashMoveDelete.sql
   Then: the new ItemApi of 2026-12-17 with CashMoves:DeletePassword in appsettings.Local.json, and the back office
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
IF OBJECT_ID(N'dbo.z_tb_CashMovement', 'U') IS NULL OR OBJECT_ID(N'dbo.z_sp_SyncCashMovements', 'P') IS NULL
   OR OBJECT_ID(N'dbo.z_tb_TillPayReceipt', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_SupplierLedger', 'U') IS NULL
BEGIN
    RAISERROR('This is not the back office database, or U018 / U032 was not run - run them first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

IF OBJECT_ID(N'dbo.z_tb_CashMovementDeleted', 'U') IS NULL
CREATE TABLE dbo.z_tb_CashMovementDeleted (
    DeleteId    INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_z_tb_CashMovementDeleted PRIMARY KEY,
    TerminalId  INT           NOT NULL,   -- the columns of z_tb_CashMovement, as the row was
    MoveId      INT           NOT NULL,
    LocationId  INT           NOT NULL,
    ZNo         INT           NOT NULL,
    Kind        INT           NOT NULL,
    Amount      DECIMAL(18,2) NOT NULL,
    Reason      NVARCHAR(100) NULL,
    CashierId   VARCHAR(20)   NULL,
    CreatedAt   DATETIME      NOT NULL,
    Status      INT           NOT NULL,
    ReceivedAt  DATETIME      NOT NULL,
    DeletedBy   INT           NULL,       -- z_tb_User who deleted it
    DeletedAt   DATETIME      NOT NULL CONSTRAINT DF_z_tb_CashMovementDeleted_DeletedAt DEFAULT (GETDATE())
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_z_tb_CashMovementDeleted_Move' AND object_id = OBJECT_ID(N'dbo.z_tb_CashMovementDeleted'))
CREATE INDEX IX_z_tb_CashMovementDeleted_Move ON dbo.z_tb_CashMovementDeleted (TerminalId, MoveId);
GO

IF OBJECT_ID(N'dbo.z_sp_CashMoveDelete', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_CashMoveDelete;
GO
-- Reports > Paid in / Paid out: delete one paid in (2) / paid out (3). The row is moved to z_tb_CashMovementDeleted.
-- A paid out that paid a supplier's till payment is refused while that PAYMENT is in the supplier ledger. No result set.
CREATE PROCEDURE dbo.z_sp_CashMoveDelete
    @TerminalId INT,
    @MoveId     INT,
    @UserId     INT = NULL,
    @LocationId INT = 1
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Kind INT, @PayId INT, @Ref NVARCHAR(100), @Supp NVARCHAR(200), @msg NVARCHAR(400);

    BEGIN TRAN;
    SELECT @Kind = Kind FROM dbo.z_tb_CashMovement WITH (UPDLOCK, HOLDLOCK)
    WHERE TerminalId = @TerminalId AND MoveId = @MoveId AND LocationId = @LocationId;
    IF @Kind IS NULL
        RAISERROR(N'%s', 16, 1, N'This entry was not found - it may be deleted already. Refresh the page.');
    IF @Kind NOT IN (2, 3)
        RAISERROR(N'%s', 16, 1, N'Only a paid in or a paid out can be deleted.');

    IF @Kind = 3
        SELECT TOP 1 @PayId = l.LedgerId, @Ref = l.ReferenceId, @Supp = su.SuppName
        FROM (SELECT PaymentLedgerId FROM dbo.z_tb_TillPayReceipt
              WHERE TerminalId = @TerminalId AND MoveId = @MoveId
              UNION ALL
              SELECT PaymentLedgerId FROM dbo.z_tb_TillPayRequest
              WHERE PaidTerminalId = @TerminalId AND PaidMoveId = @MoveId) p
        JOIN dbo.z_tb_SupplierLedger l ON l.LedgerId = p.PaymentLedgerId
        LEFT JOIN dbo.z_tb_Supplier su ON su.SuppId = l.SuppId;
    IF @PayId IS NOT NULL
    BEGIN
        SET @msg = N'This paid out paid ' + ISNULL(@Supp, N'a supplier') + N' (payment ' + ISNULL(@Ref, N'-')
                 + N'). Delete that payment in the Supplier Ledger first.';
        RAISERROR(N'%s', 16, 1, @msg);
    END

    INSERT dbo.z_tb_CashMovementDeleted (TerminalId, MoveId, LocationId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt, Status, ReceivedAt, DeletedBy)
    SELECT TerminalId, MoveId, LocationId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt, Status, ReceivedAt, @UserId
    FROM dbo.z_tb_CashMovement WHERE TerminalId = @TerminalId AND MoveId = @MoveId;
    DELETE dbo.z_tb_CashMovement WHERE TerminalId = @TerminalId AND MoveId = @MoveId;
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

IF OBJECT_ID(N'dbo.z_sp_SyncCashMovements', 'P') IS NOT NULL DROP PROCEDURE dbo.z_sp_SyncCashMovements;
GO
-- The till upload of opening cash / paid in / paid out (U018). U087: a row deleted on the back office is not saved
-- again (same till, MoveId and till time - a reset till db that uses the MoveId again is a new row).
CREATE PROCEDURE dbo.z_sp_SyncCashMovements
    @TerminalId INT,
    @Rows       dbo.z_tt_CashMovement READONLY
AS
BEGIN
    DECLARE @z_tc INT; SET @z_tc = @@TRANCOUNT;   -- SQL 2008 R2 error handling (RAISERROR in TRY/CATCH)
    BEGIN TRY
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @LocationId INT;
    SELECT @LocationId = LocationId FROM dbo.z_tb_Terminal WHERE TerminalId = @TerminalId AND Status = 1;
    IF @LocationId IS NULL
        RAISERROR(N'%s', 16, 1, N'Terminal is not registered or is disabled.');
    IF EXISTS (SELECT 1 FROM @Rows WHERE Kind NOT IN (1, 2, 3) OR Status NOT IN (1, 9) OR Amount <= 0)
        RAISERROR(N'%s', 16, 1, N'Invalid cash movement (Kind 1-3, Status 1 or 9, Amount above 0).');

    BEGIN TRAN;
        UPDATE m SET ZNo = r.ZNo, Kind = r.Kind, Amount = r.Amount, Reason = r.Reason, CashierId = r.CashierId,
                     CreatedAt = r.CreatedAt, Status = r.Status, ReceivedAt = GETDATE()
        FROM dbo.z_tb_CashMovement m WITH (UPDLOCK, HOLDLOCK)
        JOIN @Rows r ON r.MoveId = m.MoveId
        WHERE m.TerminalId = @TerminalId;

        INSERT dbo.z_tb_CashMovement (TerminalId, MoveId, LocationId, ZNo, Kind, Amount, Reason, CashierId, CreatedAt, Status)
        SELECT @TerminalId, r.MoveId, @LocationId, r.ZNo, r.Kind, r.Amount, r.Reason, r.CashierId, r.CreatedAt, r.Status
        FROM @Rows r
        WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_CashMovement m WHERE m.TerminalId = @TerminalId AND m.MoveId = r.MoveId)
          AND NOT EXISTS (SELECT 1 FROM dbo.z_tb_CashMovementDeleted d
                          WHERE d.TerminalId = @TerminalId AND d.MoveId = r.MoveId
                            AND d.CreatedAt BETWEEN DATEADD(SECOND, -1, r.CreatedAt) AND DATEADD(SECOND, 1, r.CreatedAt));
    COMMIT;

    SELECT COUNT(*) AS Received FROM @Rows;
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
PRINT '57 back office: delete paid in / paid out (z_tb_CashMovementDeleted, z_sp_CashMoveDelete).';
GO
