/* =============================================================================
   47_BackOffice_WhatsAppBills.sql   (2026-11-26)  - full script, same as Updates/U076_BackOffice_WhatsAppBills.sql
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again (values set by an admin, customers' short names and the send log are kept).
   Needs U023 (settings) and the customers table (06 / z_tb_Customer).

   What changes (WhatsApp bills - Sales > Bank transfer & cheque report, Customers, Settings > WhatsApp):
     A bill paid by bank transfer / cheque is sent on WhatsApp to the customer whose SHORT NAME the cashier typed
     in the till's Reference / cheque no box (e.g. HQ). Sent by ItemApi through the local WhatsApp sender
     (WhatsAppSender/server.js) from the shop's own number.
     - z_tb_Customer + ShortName  (VARCHAR(100) NULL): the name(s) typed at the till, e.g. "HQ" or "HQ, HEAD OFFICE"
                     + WaBills    (BIT, default 0): auto send this customer's bills (live / at the set time)
     - new table z_tb_WaBillSend: every bill sent or tried (manual / live / scheduled; a list = one row a bill)
     - settings (group WhatsApp): WaBill.Enabled (all customers on/off, default OFF = everything as before),
       WaBill.Live (send when the bill reaches the back office), WaBill.Schedule + WaBill.Time (send at a time),
       WaBill.ScheduleList (each bill / one list a customer), WaBill.Days (how many days back the timed send looks),
       WaBill.Image (a bill as a picture instead of text), WaBill.ListItems (a list shows each bill's items)
   Same as the full script: 47_BackOffice_WhatsAppBills.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U076_BackOffice_WhatsAppBills.sql
   Then: the new ItemApi and back office UI of 2026-11-26. The old ItemApi keeps working after it.
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
GO
IF OBJECT_ID(N'dbo.z_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_Customer', 'U') IS NULL
BEGIN
    RAISERROR('z_tb_Setting / z_tb_Customer not found - run U023 first. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- 1. customer: short name(s) typed at the till + auto send on/off
IF COL_LENGTH('dbo.z_tb_Customer', 'ShortName') IS NULL
    ALTER TABLE dbo.z_tb_Customer ADD ShortName VARCHAR(100) NULL;
GO
IF COL_LENGTH('dbo.z_tb_Customer', 'WaBills') IS NULL
    ALTER TABLE dbo.z_tb_Customer ADD WaBills BIT NOT NULL CONSTRAINT DF_z_tb_Customer_WaBills DEFAULT (0);
GO

-- 2. every WhatsApp bill message sent or tried. A list message = one row a bill with the same ListNo.
--    Mode 1 manual (report page), 2 live (bill uploaded), 3 at the set time. Ok 0 = failed (Error says why).
IF OBJECT_ID(N'dbo.z_tb_WaBillSend', 'U') IS NULL
CREATE TABLE dbo.z_tb_WaBillSend (
    SendId     INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_z_tb_WaBillSend PRIMARY KEY,
    InvoiceId  INT            NOT NULL,
    CustomerId INT            NULL,
    Phone      VARCHAR(20)    NULL,
    Mode       TINYINT        NOT NULL,
    ListNo     INT            NULL,
    Ok         BIT            NOT NULL,
    Error      NVARCHAR(400)  NULL,
    UserId     INT            NULL,
    SentAt     DATETIME       NOT NULL CONSTRAINT DF_z_tb_WaBillSend_SentAt DEFAULT (GETDATE())
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_z_tb_WaBillSend_Invoice' AND object_id = OBJECT_ID(N'dbo.z_tb_WaBillSend'))
CREATE INDEX IX_z_tb_WaBillSend_Invoice ON dbo.z_tb_WaBillSend (InvoiceId, SendId);
GO

-- 3. the settings (label, help, choices and default set again on every run; the chosen values are kept)
DECLARE @s TABLE (SettingKey VARCHAR(50), GroupName NVARCHAR(30), Label NVARCHAR(100), Descrip NVARCHAR(400), Scope INT,
                  ValueType VARCHAR(10), Options NVARCHAR(400), DefaultValue NVARCHAR(200), SortOrder INT);
INSERT @s VALUES
 ('WaBill.Enabled', N'WhatsApp', N'WhatsApp bills',
  N'Bank transfer / cheque bills sent on WhatsApp to the customer whose short name is the bill''s reference (Customers page). Off = no sending at all, the report shows nothing new. Needs the WhatsApp sender running on the server.',
  1, 'bool', NULL, N'0', 10),
 ('WaBill.Live', N'WhatsApp', N'Send when the bill reaches the back office',
  N'A bill is sent as soon as the till uploads it - only to customers with Auto send on.',
  1, 'bool', NULL, N'0', 20),
 ('WaBill.Schedule', N'WhatsApp', N'Send at a set time',
  N'Every day at the time below, the bills not sent yet are sent - only to customers with Auto send on.',
  1, 'bool', NULL, N'0', 30),
 ('WaBill.Time', N'WhatsApp', N'Send time',
  N'When the timed send runs (while the server is on).',
  1, 'choice', N'12:00=12:00 PM|17:00=5:00 PM|18:00=6:00 PM|19:00=7:00 PM|20:00=8:00 PM|21:00=9:00 PM|22:00=10:00 PM|23:00=11:00 PM', N'21:00', 40),
 ('WaBill.ScheduleList', N'WhatsApp', N'Timed send: how',
  N'Each bill as its own message, or one message a customer listing the bills with the total.',
  1, 'choice', N'1=Each bill|2=One list a customer', N'1', 50),
 ('WaBill.Days', N'WhatsApp', N'Timed send: bills of',
  N'How far back the timed send looks for bills not sent yet (e.g. the server was off one night).',
  1, 'choice', N'1=Today only|3=Last 3 days|7=Last 7 days|14=Last 14 days', N'7', 60),
 ('WaBill.Image', N'WhatsApp', N'Send the bill as a picture',
  N'On = each bill goes as a picture of the bill (items, qty, price, amount, total, payment) like the bill box of the report. Off = as text.',
  1, 'bool', NULL, N'0', 70),
 ('WaBill.ListItems', N'WhatsApp', N'Lists: show each bill''s items',
  N'On = a list message (one list a customer) shows the items under each bill. Off = only the bill no, date and amount.',
  1, 'bool', NULL, N'0', 80);

UPDATE t SET GroupName = s.GroupName, Label = s.Label, Descrip = s.Descrip, Scope = s.Scope, ValueType = s.ValueType,
             Options = s.Options, DefaultValue = s.DefaultValue, SortOrder = s.SortOrder
FROM dbo.z_tb_Setting t JOIN @s s ON s.SettingKey = t.SettingKey;

INSERT dbo.z_tb_Setting (SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder)
SELECT SettingKey, GroupName, Label, Descrip, Scope, ValueType, Options, DefaultValue, SortOrder
FROM @s s WHERE NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting t WHERE t.SettingKey = s.SettingKey);
GO
SET NOEXEC OFF;
GO
