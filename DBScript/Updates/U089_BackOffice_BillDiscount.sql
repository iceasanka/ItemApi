/* =============================================================================
   U089_BackOffice_BillDiscount.sql   (2026-12-21)
   Update for a back office db (easyway) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again. Only the setting's label, choices and default change. Needs U023.

   What changes (Settings page, Docs/StockSystem.md 6.28):
     - Till.BillDiscSkipItemDisc is now the choice "Bill discount applies to": Only items without a discount (1, the
       new default) or All items (0). Same key and values, so the tills understand it. A value an admin chose is kept.
   Same change in the full script: 24_BackOffice_Settings.sql.

   Run:  sqlcmd -S <server> -d easyway -E -I -b -i U089_BackOffice_BillDiscount.sql
   Then: U089_Till_BillDiscount.sql on each till (the tills take the setting at their next download).
   ============================================================================= */
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID(N'dbo.z_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.z_tb_User', 'U') IS NULL
BEGIN
    RAISERROR('This is not the back office database, or U023_BackOffice_Settings.sql was not run - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO
IF NOT EXISTS (SELECT 1 FROM dbo.z_tb_Setting WHERE SettingKey = 'Till.BillDiscSkipItemDisc')
BEGIN
    RAISERROR('Run U023_BackOffice_Settings.sql first - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO
UPDATE dbo.z_tb_Setting
SET Label = N'Bill discount applies to',
    Descrip = N'Only items without a discount: the bill discount % is not worked out on items that have an item discount (% or Rs). All items: on those too. NoDiscount items never get it.',
    ValueType = 'choice',
    Options = N'1=Only items without a discount|0=All items',
    DefaultValue = N'1'
WHERE SettingKey = 'Till.BillDiscSkipItemDisc';
GO
SET NOEXEC OFF;
GO
PRINT 'U089_BackOffice_BillDiscount done.';
GO
