/* =============================================================================
   49_BackOffice_WhatsAppDayEnd.sql   (2026-11-30)  - full script, same as Updates/U078_BackOffice_WhatsAppDayEnd.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (values set by an admin and the slips / send log are kept).
   Needs U023 (settings) and U064 (z_fn_SettingValueOk with 'list').

   Day end slips on WhatsApp: after every till balance (day end) the slips the till prints - CASH IN / OUT,
   BANK TRANSFERS, CHEQUES (these two only when there are any) and the Z REPORT - are sent as pictures to up to
   two numbers. Sent by ItemApi through the local WhatsApp sender (WhatsAppSender/server.js).
     - settings (group WhatsApp): WaZ.Enabled (default OFF = everything as before), WaZ.Phone1, WaZ.Phone2.
       Their own switch: not tied to WaBill.Enabled (WhatsApp bills to customers).
     - z_fn_SettingValueOk knows the value type 'phone' (digits, spaces, + and -; ItemApi checks the number)
     - new table z_tb_WaZSlip: the slips as the till made them (one row a slip; a resend by the till is skipped)
     - new table z_tb_WaZSend: one row a slip and number - pictures sent so far, tries, sent at / last error
   No till db change (new TillService only).
   Same as the full script: 49_BackOffice_WhatsAppDayEnd.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U078_BackOffice_WhatsAppDayEnd.sql
   Then: the new ItemApi and back office UI, then the new TillService on each till (needs Sync:TerminalKey),
         then Settings > WhatsApp. The old ItemApi keeps working after this script.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.z_fn_SettingValueOk', 'FN') IS NULL
BEGIN
    RAISERROR('z_tb_Setting / z_fn_SettingValueOk not found - run U023 and U064 first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. value type 'phone'
IF OBJECT_ID(N'dbo.z_fn_SettingValueOk', 'FN') IS NOT NULL DROP FUNCTION dbo.z_fn_SettingValueOk;
GO
-- 1 when @Value is allowed for the setting: bool '0' / '1', choice one of its Options, number 0 or more (U038 loyalty),
-- printer a name of 1 to 100 letters (U050), folder a path of 3 to 200 letters (U051, ItemApi checks the form),
-- list a text of up to 200 letters built by its own editor on the Settings page (U064),
-- phone 9 to 20 of digits, spaces, + and - (U078, ItemApi checks the number)
CREATE FUNCTION dbo.z_fn_SettingValueOk (@SettingKey VARCHAR(50), @Value NVARCHAR(200))
RETURNS BIT
AS
BEGIN
    DECLARE @ok BIT; SET @ok = 0;
    SELECT @ok = CASE WHEN ValueType = 'bool' AND @Value IN (N'0', N'1') THEN 1
                      WHEN ValueType = 'choice' AND @Value <> N'' AND CHARINDEX(N'|' + @Value + N'=', N'|' + ISNULL(Options, N'')) > 0 THEN 1
                      WHEN ValueType = 'number' AND @Value LIKE N'%[0-9]%' AND @Value NOT LIKE N'%[^0-9.]%'
                           AND LEN(@Value) - LEN(REPLACE(@Value, N'.', N'')) <= 1 AND LEN(@Value) <= 12
                           AND LEFT(@Value, 1) <> N'.' AND RIGHT(@Value, 1) <> N'.' THEN 1
                      WHEN ValueType = 'printer' AND LEN(LTRIM(RTRIM(@Value))) BETWEEN 1 AND 100 THEN 1
                      WHEN ValueType = 'folder' AND LEN(LTRIM(RTRIM(@Value))) BETWEEN 3 AND 200 THEN 1
                      WHEN ValueType = 'list' AND @Value IS NOT NULL AND LEN(@Value) <= 200 THEN 1
                      WHEN ValueType = 'phone' AND LEN(@Value) BETWEEN 9 AND 20 AND @Value NOT LIKE N'%[^0-9 +-]%' THEN 1
                      ELSE 0 END
    FROM dbo.z_tb_Setting WHERE SettingKey = @SettingKey;
    RETURN @ok;
END
GO

-- 2. the slips of a day end, as the till made them. BatchKey = one day end (made by the till): a resend is skipped.
--    Body = JSON lines [{ Text, Align, Bold, Tall, Wide }]
IF OBJECT_ID(N'dbo.z_tb_WaZSlip', 'U') IS NULL
CREATE TABLE dbo.z_tb_WaZSlip (
    SlipId       INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_z_tb_WaZSlip PRIMARY KEY,
    BatchKey     UNIQUEIDENTIFIER NOT NULL,
    SlipNo       INT            NOT NULL,
    TerminalId   INT            NOT NULL,
    TerminalCode VARCHAR(20)    NULL,
    ZNo          INT            NOT NULL,
    ClosedAt     DATETIME       NULL,
    Title        NVARCHAR(60)   NOT NULL,
    Width        INT            NOT NULL,
    Body         NVARCHAR(MAX)  NOT NULL,
    CreatedAt    DATETIME       NOT NULL CONSTRAINT DF_z_tb_WaZSlip_CreatedAt DEFAULT (GETDATE()),
    CONSTRAINT UQ_z_tb_WaZSlip UNIQUE (BatchKey, SlipNo)
);
GO

-- 3. a slip to a number. PartsSent = pictures sent (a long slip is more than one); SentAt set = all sent.
--    Not sent: tried again at NextTryAt, up to 10 tries (the sender being off is not a try) and 3 days.
IF OBJECT_ID(N'dbo.z_tb_WaZSend', 'U') IS NULL
CREATE TABLE dbo.z_tb_WaZSend (
    SlipId    INT           NOT NULL,
    Phone     VARCHAR(20)   NOT NULL,
    PartsSent INT           NOT NULL CONSTRAINT DF_z_tb_WaZSend_PartsSent DEFAULT (0),
    Tries     INT           NOT NULL CONSTRAINT DF_z_tb_WaZSend_Tries DEFAULT (0),
    NextTryAt DATETIME      NOT NULL CONSTRAINT DF_z_tb_WaZSend_NextTryAt DEFAULT (GETDATE()),
    SentAt    DATETIME      NULL,
    Error     NVARCHAR(400) NULL,
    CONSTRAINT PK_z_tb_WaZSend PRIMARY KEY (SlipId, Phone),
    CONSTRAINT FK_z_tb_WaZSend_Slip FOREIGN KEY (SlipId) REFERENCES dbo.z_tb_WaZSlip (SlipId)
);
GO

-- 4. the settings (label, help and default set again on every run; the chosen values are kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('WaZ.Enabled', N'WhatsApp', N'Till balance reports on WhatsApp',
  N'After every till balance (day end) the reports it prints - cash in / out, bank transfers, cheques, Z report - are sent as pictures to the numbers below. Works without WhatsApp bills. Needs the WhatsApp sender running on the server.',
  1, 'bool', NULL, N'0', 110),
 ('WaZ.Phone1', N'WhatsApp', N'Till balance reports: number 1',
  N'A WhatsApp number, e.g. 077 123 4567. Empty = not used. A change is used from the next till balance.',
  1, 'phone', NULL, N'', 120),
 ('WaZ.Phone2', N'WhatsApp', N'Till balance reports: number 2',
  N'A second WhatsApp number (optional) - it gets the same reports.',
  1, 'phone', NULL, N'', 130);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
