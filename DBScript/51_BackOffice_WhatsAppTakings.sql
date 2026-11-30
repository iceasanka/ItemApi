/* =============================================================================
   51_BackOffice_WhatsAppTakings.sql   (2026-11-30)  - full script, same as Updates/U080_BackOffice_WhatsAppTakings.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the value set by an admin is kept).
   Needs U079 (till balance reports on WhatsApp: numbers and group).

   Cash to bank and card on WhatsApp: when a Z report reaches the back office, a short text message with the Z's cash
   to bank and card sales (and the day's total so far when more than one Z is in) goes to the same numbers / group as
   the till balance reports. Same figures as the cheque Google sheet (Avg_Cash and Card).
     - setting WaZ.Takings (group WhatsApp, default ON). Nothing is sent while WaZ.Enabled is off (its default).
     - no table change: the message is kept in z_tb_WaZSlip with Width 0 (= text, Body is the message) and sent
       through z_tb_WaZSend like the pictures. Once per Z.
   No till db change, no TillService change, no back office UI change.
   Same as the full script: 51_BackOffice_WhatsAppTakings.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U080_BackOffice_WhatsAppTakings.sql
   Then: the new ItemApi and WhatsAppSender/server.js (restart the sender service; a group needs the new one).
         Without this script the new ItemApi sends no cash to bank / card message.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_WaZSlip', 'U') IS NULL OR ISNULL(COL_LENGTH('dbo.z_tb_WaZSend', 'Phone'), 0) < 60
BEGIN
    RAISERROR('z_tb_WaZSlip / z_tb_WaZSend are not ready - run U078 and U079 first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- the setting (label, help and default set again on every run; the chosen value is kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('WaZ.Takings', N'WhatsApp', N'Till balance: cash to bank and card message',
  N'After the Z report reaches the back office, also send a short message with its cash to bank and card sales (and the day total so far). Same numbers and group; same figures as the cheque sheet. Only while Till balance reports on WhatsApp is on.',
  1, 'bool', NULL, N'1', 150);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
