/* =============================================================================
   50_BackOffice_WhatsAppGroup.sql   (2026-11-30)  - full script, same as Updates/U079_BackOffice_WhatsAppGroup.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the group chosen by an admin and the send log are kept).
   Needs U078 (till balance reports on WhatsApp). If U078 is ever run again, run this one again after it.

   Till balance reports on WhatsApp: also to ONE WhatsApp group, besides the two numbers (or instead of them).
   Customers' bills (U076) never go to a group.
     - setting WaZ.Group (group WhatsApp, value type 'wagroup'): "<group id>|<group name>", chosen from the groups of
       the shop's number on Settings > WhatsApp. Empty (default) = no group, everything as before.
     - z_fn_SettingValueOk knows the value type 'wagroup'
     - z_tb_WaZSend.Phone VARCHAR(20) -> VARCHAR(60): a number, or a group id (...@g.us). Its primary key is made again.
   No till db change, no TillService change.
   Same as the full script: 50_BackOffice_WhatsAppGroup.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U079_BackOffice_WhatsAppGroup.sql
   Then: the new ItemApi, back office UI and WhatsAppSender/server.js (restart the sender service), then choose the
         group on Settings > WhatsApp. The old ItemApi keeps working after this script.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET XACT_ABORT ON;
GO
IF OBJECT_ID(N'dbo.z_tb_WaZSend', 'U') IS NULL OR OBJECT_ID(N'dbo.z_fn_SettingValueOk', 'FN') IS NULL
BEGIN
    RAISERROR('z_tb_WaZSend / z_fn_SettingValueOk not found - run U078 first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. room for a group id (the column is in the primary key, so the key is made again)
IF COL_LENGTH('dbo.z_tb_WaZSend', 'Phone') < 60
BEGIN
    BEGIN TRAN;
        ALTER TABLE dbo.z_tb_WaZSend DROP CONSTRAINT PK_z_tb_WaZSend;
        ALTER TABLE dbo.z_tb_WaZSend ALTER COLUMN Phone VARCHAR(60) NOT NULL;
        ALTER TABLE dbo.z_tb_WaZSend ADD CONSTRAINT PK_z_tb_WaZSend PRIMARY KEY (SlipId, Phone);
    COMMIT;
END
GO
IF COL_LENGTH('dbo.z_tb_WaZSend', 'Phone') < 60
BEGIN
    RAISERROR('z_tb_WaZSend.Phone was not changed - the group setting was not added.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 2. value type 'wagroup'
IF OBJECT_ID(N'dbo.z_fn_SettingValueOk', 'FN') IS NOT NULL DROP FUNCTION dbo.z_fn_SettingValueOk;
GO
-- 1 when @Value is allowed for the setting: bool '0' / '1', choice one of its Options, number 0 or more (U038 loyalty),
-- printer a name of 1 to 100 letters (U050), folder a path of 3 to 200 letters (U051, ItemApi checks the form),
-- list a text of up to 200 letters built by its own editor on the Settings page (U064),
-- phone 9 to 20 of digits, spaces, + and - (U078, ItemApi checks the number),
-- wagroup "<WhatsApp group id>|<name>" (U079, ItemApi checks the id)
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
                      WHEN ValueType = 'wagroup' AND @Value LIKE N'[0-9]%@g.us|_%' THEN 1
                      ELSE 0 END
    FROM dbo.z_tb_Setting WHERE SettingKey = @SettingKey;
    RETURN @ok;
END
GO

-- 3. the setting (label, help and default set again on every run; the chosen group is kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('WaZ.Enabled', N'WhatsApp', N'Till balance reports on WhatsApp',
  N'After every till balance (day end) the reports it prints - cash in / out, bank transfers, cheques, Z report - are sent as pictures to the numbers and the group below. Works without WhatsApp bills. Needs the WhatsApp sender running on the server.',
  1, 'bool', NULL, N'0', 110),
 ('WaZ.Group', N'WhatsApp', N'Till balance reports: group',
  N'A WhatsApp group (optional). EVERYONE in the group sees the sales and cash figures - use a private group. The shop''s WhatsApp number must be in it (an admin, if only admins can send). Someone in the group and also a number above gets them twice.',
  1, 'wagroup', NULL, N'', 140);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
