/* =============================================================================
   55_BackOffice_RemoteAccess.sql   (2026-12-03)  - full script, same as Updates/U084_BackOffice_RemoteAccess.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (the values set by an admin are kept).
   Needs U078 (value type 'phone').

   Remote access: the back office from outside the shop through a free Cloudflare quick tunnel
   (https://<words>.trycloudflare.com -> ItemApi on the server). ItemApi starts cloudflared, and every time the link
   changes (server restart, cloudflared stopped, New link on Settings) the new link goes to a WhatsApp number through the
   local WhatsApp sender. Visitors through the tunnel always sign in; the till routes never work from outside.
     - settings (group 'Remote access', own section on Settings): Remote.Enabled (default OFF = no tunnel, everything
       as before), Remote.Phone (the WhatsApp number the link goes to). Never sent to the tills.
   No table change. No till db change, no TillService change.
   Same as the full script: 55_BackOffice_RemoteAccess.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U084_BackOffice_RemoteAccess.sql
   Then: the new ItemApi and back office UI. On the server: cloudflared installed, ItemApi appsettings.json
         RemoteAccess:WebFolder = the folder of the web app (with index.html). Then switch it on at Settings > Remote access.
         The old ItemApi keeps working after this script (it does not read these settings).
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_WaZSlip', 'U') IS NULL
BEGIN
    RAISERROR('z_tb_Setting / z_tb_WaZSlip not found - this is not the back office db, or U078 is not run. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- the settings (label, help and default set again on every run; the chosen values are kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('Remote.Enabled', N'Remote access', N'Open the back office from outside the shop',
  N'A free Cloudflare tunnel to this server: the back office opens from anywhere at an https://...trycloudflare.com link, after signing in. The link changes when the server restarts - each new link goes to the WhatsApp number below. Needs cloudflared and the WhatsApp sender on the server. Off = no tunnel.',
  1, 'bool', NULL, N'0', 10),
 ('Remote.Phone', N'Remote access', N'WhatsApp number for the link',
  N'Every new link goes to this number, e.g. 077 123 4567. Empty = the link is only shown here.',
  1, 'phone', NULL, N'', 20);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
