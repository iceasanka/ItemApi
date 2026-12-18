/* =============================================================================
   U088_Till_SalaryAdvance.sql   (2026-12-18)
   Update for a till db (z_pos_fnt_db) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again. Bills, Z reports and logs are not changed (two new, empty tables). Needs U018 (cash movement
   upload).

   What changes (salary advance paid out at the till, Docs/StockSystem.md 6.41):
     - table zf_tb_SalaryEmployee: the employee names from the back office (downloaded, replaced every time)
     - table zf_tb_SalaryAdvance: which paid out was an advance, and for whom; sent up so the back office adds it
       to Salary > Advances
     - types zf_tt_SalaryEmployee, zf_tt_SalaryMoveId
     - procedures zf_sp_SaveSalaryEmployees (download), zf_sp_GetSalaryEmployees (billing page),
       zf_sp_AddSalaryAdvance (the Paid Out + the advance, one transaction),
       zf_sp_GetUnsyncedSalaryAdvances / zf_sp_MarkSalaryAdvancesSynced
   Same change in the full script: 02_FrontCashier_zf.sql.

   Order: U088_BackOffice_SalaryUpgrade.sql + the new ItemApi first, then on each till:
     1. sqlcmd -S .\SQLEXPRESS -d z_pos_fnt_db -E -I -b -i U088_Till_SalaryAdvance.sql
     2. install the new TillService and the new billing page (the old ones keep working after the script)
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID(N'dbo.zf_tb_InvoiceItem', 'U') IS NULL OR OBJECT_ID(N'dbo.zf_tb_ZReport', 'U') IS NULL
   OR OBJECT_ID(N'dbo.zf_tb_Config', 'U') IS NULL
BEGIN
    RAISERROR('This is not a till database (zf_tb_InvoiceItem / zf_tb_ZReport / zf_tb_Config not found) - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO
IF COL_LENGTH('dbo.zf_tb_CashMovement', 'Synced') IS NULL OR OBJECT_ID(N'dbo.zf_sp_AddCashMovement', 'P') IS NULL
BEGIN
    RAISERROR('Run U018_Till_CashMovementUpload.sql first - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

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
SET NOEXEC OFF;
GO
PRINT 'U088 till: salary advance paid out.';
GO
