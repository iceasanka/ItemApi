/* =============================================================================
   58_BackOffice_Salary.sql   (2026-12-18)  - full script, same as Updates/U088_BackOffice_SalaryUpgrade.sql
   Run after Database/SalarySystem/01_CreateSalaryTables.sql, 24_BackOffice_Settings.sql and
   49_BackOffice_WhatsAppDayEnd.sql. SQL Server 2008 R2 and newer. Safe to run again.

   Salary: employee phone / bank details and own leave rules; fixed basic salary with allowed leave days;
   pay slip finalise / send; salary advances from the tills; settings Salary.AdminPhone / Salary.AttendancePopup.
   The columns are described in the update script.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i 58_BackOffice_Salary.sql
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_SalaryEmployee', N'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_SalaryConfig', N'U') IS NULL
   OR OBJECT_ID(N'dbo.z_tb_SalaryPayslip', N'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_SalaryAdvance', N'U') IS NULL
   OR OBJECT_ID(N'dbo.z_tb_Setting', N'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_WaZSlip', N'U') IS NULL
BEGIN
    RAISERROR('Salary tables / z_tb_Setting / z_tb_WaZSlip not found - this is not the back office db, or the salary script / U078 is not run. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. employees: phone, bank details, own leave rules (NULL = as Salary Config)
IF COL_LENGTH(N'dbo.z_tb_SalaryEmployee', N'Phone') IS NULL
    ALTER TABLE dbo.z_tb_SalaryEmployee ADD
        Phone                    VARCHAR(20)    NULL,
        BankName                 NVARCHAR(100)  NULL,
        BankBranch               NVARCHAR(100)  NULL,
        BankAccountNo            VARCHAR(30)    NULL,
        BankAccountName          NVARCHAR(150)  NULL,
        PayMethodOverride        VARCHAR(10)    NULL,
        AllowedLeaveDaysOverride INT            NULL,
        LeaveDeductionOverride   DECIMAL(18,2)  NULL;
GO

-- 2. salary config: the leave rule. FixedFrom = the month this runs; earlier months stay as they were paid.
IF COL_LENGTH(N'dbo.z_tb_SalaryConfig', N'PayMethod') IS NULL
    ALTER TABLE dbo.z_tb_SalaryConfig ADD
        PayMethod            VARCHAR(10)   NOT NULL CONSTRAINT DF_z_tb_SalaryConfig_PayMethod DEFAULT ('Fixed'),
        AllowedLeaveDays     INT           NOT NULL CONSTRAINT DF_z_tb_SalaryConfig_AllowedLeaveDays DEFAULT (4),
        LeaveDeductionPerDay DECIMAL(18,2) NULL,
        FixedFrom            DATE          NOT NULL CONSTRAINT DF_z_tb_SalaryConfig_FixedFrom
                                           DEFAULT (DATEADD(DAY, 1 - DAY(GETDATE()), CAST(GETDATE() AS DATE)));
GO

-- 3. pay slips: leave figures, finalising, sending
IF COL_LENGTH(N'dbo.z_tb_SalaryPayslip', N'PayMethod') IS NULL
    ALTER TABLE dbo.z_tb_SalaryPayslip ADD
        PayMethod          VARCHAR(10)   NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_PayMethod DEFAULT ('Days'),
        LeaveDays          INT           NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_LeaveDays DEFAULT (0),
        AllowedLeaveDays   INT           NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_AllowedLeaveDays DEFAULT (0),
        ExtraLeaveDays     INT           NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_ExtraLeaveDays DEFAULT (0),
        UnmarkedDays       INT           NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_UnmarkedDays DEFAULT (0),
        LeaveDeductionRate DECIMAL(18,2) NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_LeaveDeductionRate DEFAULT (0),
        LeaveDeduction     DECIMAL(18,2) NOT NULL CONSTRAINT DF_z_tb_SalaryPayslip_LeaveDeduction DEFAULT (0),
        FinalizedAt        DATETIME      NULL,
        FinalizedBy        INT           NULL,   -- z_tb_User.UserId
        AdminSentAt        DATETIME      NULL,
        EmployeeSentAt     DATETIME      NULL;
GO

-- 4. advances: the till paid out it came from, and the finalised pay slip that took it
IF COL_LENGTH(N'dbo.z_tb_SalaryAdvance', N'PayslipId') IS NULL
    ALTER TABLE dbo.z_tb_SalaryAdvance ADD
        TerminalId    INT         NULL,
        MoveId        INT         NULL,      -- zf_tb_CashMovement.MoveId of that till (also z_tb_CashMovement)
        CashierId     VARCHAR(20) NULL,
        TillCreatedAt DATETIME    NULL,
        PayslipId     INT         NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_z_tb_SalaryAdvance_Till' AND object_id = OBJECT_ID(N'dbo.z_tb_SalaryAdvance'))
    CREATE INDEX IX_z_tb_SalaryAdvance_Till ON dbo.z_tb_SalaryAdvance (TerminalId, MoveId);
GO

-- 5. settings (label, help and default set again on every run; the chosen values are kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('Salary.AdminPhone', N'Salary', N'Salary admin WhatsApp number',
  N'Salary > Pay slip > Send to salary admin sends this number one PDF with the bank transfer list and every pay slip of the month, e.g. 077 123 4567. Needs the WhatsApp sender on the server.',
  1, 'phone', NULL, N'', 10),
 ('Salary.AttendancePopup', N'Salary', N'Ask for attendance on the home page',
  N'On: the home page shows a box with the employees whose attendance is not marked for today, until all are marked. Switch it off when a time attendance device is used.',
  1, 'bool', NULL, N'1', 20);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
PRINT 'U088 back office: salary - phone / bank details, leave rule, pay slip finalise / send, till advances.';
GO
