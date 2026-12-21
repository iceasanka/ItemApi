/* =============================================================================
   U089_Till_BillDiscount.sql   (2026-12-21)
   Update for a till db (z_pos_fnt_db) that is ALREADY deployed. SQL Server 2008 R2 and newer.
   Safe to run again. Bills, Z reports and logs are not changed (one function). Needs U023.

   What changes (which lines a bill discount is taken off, Docs/StockSystem.md 6.28):
     - "Only items without a discount" is now the default (also before the setting is downloaded)
     - it also leaves out a retail line of an item that HAS a discount set, when the cost price rule gave that line
       less or nothing (before: only lines where a discount was actually given)
   "All items" (Till.BillDiscSkipItemDisc = 0) works as before. NoDiscount items never get a bill discount.
   Same change in the full script: 02_FrontCashier_zf.sql.

   Order: U089_BackOffice_BillDiscount.sql first, then on each till:
     sqlcmd -S .\SQLEXPRESS -d z_pos_fnt_db -E -I -b -i U089_Till_BillDiscount.sql
   No new TillService or billing page is needed.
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
IF OBJECT_ID(N'dbo.zf_tb_Setting', 'U') IS NULL OR OBJECT_ID(N'dbo.zf_fn_BillLineCost', 'IF') IS NULL
BEGIN
    RAISERROR('Run U023_Till_Settings.sql first - nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- Cost and profit of each bill line - the ONE rule used by the profit view (zf_sp_GetBillProfit) and the
-- bill discount cap (zf_sp_SaveInvoice).
--   UnitCost: the picked price link's CostPrice, else the item's CostPrice (0 counts as unknown).
--   Profit = Amount - ROUND(Qty * UnitCost, 2); NULL when the cost is unknown (other items, items without a cost).
--   Amount is after the item discount, so the profit (and the bill discount cap) already counts it.
--   Unknown-cost lines add nothing to the bill profit, so they never allow a bigger discount.
--   InDiscountBase 0 = the bill discount is not taken off this line: a NoDiscount item, or - unless the setting
--   Till.BillDiscSkipItemDisc is 0 ("All items") - a line with an item discount, or a retail line of an item that
--   has one set (also when the cost price rule gave it less or nothing).
--   MaxDiscount: the most item discount the line may have (zf_fn_UnitDiscount; 0 for wholesale / open price /
--   other items). A line without PriceType counts as retail.
ALTER FUNCTION dbo.zf_fn_BillLineCost (@Items dbo.zf_tt_InvoiceItem READONLY)
RETURNS TABLE
AS RETURN
    SELECT l.LineNum, l.ItemId, l.Qty, l.Amount, uc.UnitCost,
           CAST(ROUND(l.Qty * uc.UnitCost, 2) AS DECIMAL(18,2))            AS Cost,
           CAST(l.Amount - ROUND(l.Qty * uc.UnitCost, 2) AS DECIMAL(18,2)) AS Profit,
           CAST(CASE WHEN ISNULL(i.NoDiscount, 0) = 1 THEN 0
                     WHEN (l.Discount > 0
                           OR (ISNULL(l.PriceType, 1) <> 2 AND (i.DiscountPercent > 0 OR i.DiscountAmount > 0)))
                          AND NOT EXISTS (SELECT 1 FROM dbo.zf_tb_Setting s
                                          WHERE s.SettingKey = 'Till.BillDiscSkipItemDisc' AND s.Value = N'0') THEN 0
                     ELSE 1 END AS BIT)                                     AS InDiscountBase,
           CASE WHEN i.MaxPrice > 0 THEN i.MaxPrice END                     AS MktPrice,
           CAST(CASE WHEN l.ItemId = 0 OR ISNULL(i.OpenPrice, 0) = 1 OR ISNULL(l.PriceType, 1) = 2 THEN 0
                     ELSE ROUND(l.Qty * dbo.zf_fn_UnitDiscount(l.UnitPrice, i.DiscountPercent, i.DiscountAmount, uc.UnitCost), 2)
                END AS DECIMAL(18,2))                                        AS MaxDiscount
    FROM @Items l
    LEFT JOIN dbo.zf_tb_Item i          ON i.ItemId = l.ItemId AND l.ItemId <> 0
    LEFT JOIN dbo.zf_tb_ItemPriceLink p ON p.PriceLinkId = l.PriceLinkId AND p.ItemId = l.ItemId
    CROSS APPLY (SELECT CAST(COALESCE(NULLIF(p.CostPrice, 0), NULLIF(i.CostPrice, 0)) AS DECIMAL(18,2)) AS UnitCost) uc;
GO
SET NOEXEC OFF;
GO
PRINT 'U089_Till_BillDiscount done.';
GO
