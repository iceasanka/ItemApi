using System.Data;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using ItemApi.Models;
using Serilog;

namespace ItemApi.Data
{
    // Itemz / ItemzDet (z_tb_Item, z_tb_ItemDet) — consolidated from the former ItemzContext.
    public partial class AppDbContext
    {
        public DbSet<Itemz> Itemzs { get; set; }
        public DbSet<ItemzDet> ItemzDets { get; set; }
        public DbSet<ItemzWithDetails> ItemzWithDetails { get; set; }

        partial void ConfigureItemz(ModelBuilder modelBuilder)
        {
            modelBuilder.Entity<Itemz>().ToTable("z_tb_Item");
            modelBuilder.Entity<ItemzDet>().ToTable("z_tb_ItemDet");
            modelBuilder.Entity<ItemzWithDetails>().HasNoKey();
        }

        // ─── Queries ─────────────────────────────────────────────────────────────

        public async Task<ItemzWithDetails?> GetItemzWithDetailsByItemIdAsync(int itemId, int locationId)
        {
            string sql = @"
                SELECT
                    i.*,
    d.ItemDetId,
    d.LocationId ,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE i.ItemId = {0} and d.LocationId = {1}";

            try
            {
                return await ItemzWithDetails.FromSqlRaw(sql, itemId, locationId).FirstOrDefaultAsync();
            }
            catch (Exception ex)
            {
                Log.Error($"Error fetching itemz by ItemId: {ex.Message}");
                throw;
            }
        }

        public async Task<ItemzWithDetails?> GetItemzWithDetailsByBarcodeAsync(string barcode, int locationId)
        {
            string sql = @"
                SELECT
                    i.*,
    d.ItemDetId,
    d.LocationId ,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE i.Barcode = {0} and d.LocationId = {1}";

            try
            {
                return await ItemzWithDetails.FromSqlRaw(sql, barcode, locationId).FirstOrDefaultAsync();
            }
            catch (Exception ex)
            {
                Log.Error($"Error fetching itemz by Barcode: {ex.Message}");
                throw;
            }
        }

        public async Task<ItemzWithDetails?> GetItemzWithDetailsByRefCodeAsync(string refCode, int locationId)
        {
            string sql = @"
                SELECT
                    i.*,
    d.ItemDetId,
    d.LocationId ,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE i.RefCode = {0} and d.LocationId = {1}";

            try
            {
                return await ItemzWithDetails.FromSqlRaw(sql, refCode, locationId).FirstOrDefaultAsync();
            }
            catch (Exception ex)
            {
                Log.Error($"Error fetching itemz by RefCode: {ex.Message}");
                throw;
            }
        }

        public async Task<List<ItemzWithDetails>> SearchItemzAsync(string query, int locationId)
        {
            string sql = @"
                SELECT
                   i.*,
    d.ItemDetId,

    d.LocationId,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE d.LocationId = {1} AND " + CodeMatchSql("OR i.Descrip LIKE {0}", refCodeFirst: true);

            try
            {
                return await RunCodeSearchAsync(sql, query, locationId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error searching itemz: {ex.Message}");
                throw;
            }
        }

        // Item lookup by what was typed or scanned:
        //   1. exact Barcode → only that item   2. else exact RefCode → only that item
        //   3. else RefCode / Barcode containing the text (+ extra, e.g. the name), codes starting with it first.
        // refCodeFirst swaps 1 and 2 — for typed codes (Item Entry and the other /Itemz/Search pages); scanned codes
        // (GRN, Goods Return: /Itemz/SearchByCode) keep the barcode first, like the till scan box (zf_sp_FindItem).
        // ItemId is never searched: it is the internal row number and can be the same number as another item's
        // code (production: ItemId 10034 = DREAMRON, RefCode 10034 = white raw 1kg).
        // Parameters: {0} = %text%, {1} = location, {2} = text, {3} = text%.
        private static string CodeMatchSql(string extra, bool refCodeFirst = false)
        {
            var (first, second) = refCodeFirst ? ("RefCode", "Barcode") : ("Barcode", "RefCode");
            return $@"
                  (   i.{first} = {{2}}
                   OR (i.{second} = {{2}} AND NOT EXISTS (SELECT 1 FROM z_tb_Item x JOIN z_tb_ItemDet xd ON xd.ItemId = x.ItemId
                                                          WHERE x.{first} = {{2}} AND xd.LocationId = {{1}}))
                   OR (    NOT EXISTS (SELECT 1 FROM z_tb_Item x JOIN z_tb_ItemDet xd ON xd.ItemId = x.ItemId
                                       WHERE (x.Barcode = {{2}} OR x.RefCode = {{2}}) AND xd.LocationId = {{1}})
                       AND (i.RefCode LIKE {{0}} OR i.Barcode LIKE {{0}} {extra})))
                ORDER BY CASE WHEN i.{first} LIKE {{3}} THEN 0 WHEN i.{second} LIKE {{3}} THEN 1 ELSE 2 END, i.Descrip";
        }

        private async Task<List<ItemzWithDetails>> RunCodeSearchAsync(string sql, string query, int locationId)
        {
            var text = (query ?? "").Trim();
            return await ItemzWithDetails.FromSqlRaw(sql, $"%{text}%", locationId, text, $"{text}%").ToListAsync();
        }

        public async Task<List<ItemzWithDetails>> SearchByCodeItemzAsync(string query, int locationId)
        {
            string sql = @"
                SELECT
                    i.*,
    d.ItemDetId,
    d.LocationId ,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE d.LocationId = {1} AND " + CodeMatchSql("");

            try
            {
                return await RunCodeSearchAsync(sql, query, locationId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error searching itemz: {ex.Message}");
                throw;
            }
        }

        public async Task<List<ItemzWithDetails>> SearchByDesItemzAsync(string query, int locationId)
        {
            string sql = @"
                SELECT
                    i.*,
    d.ItemDetId,
    d.LocationId,
    d.RetailPrice,
    d.WholesalePrice,
    d.SpecialPrice,
    d.CostPrice,
    d.AverageCost,
    d.UnitId,
    d.WholesaleMargin,
    d.RetailMargin,
    d.IsSaleLocked,
    d.NoDiscount,
    d.ReorderLevel,
    d.ReorderQty,
    d.QtyLevel2,
    d.PriceLevel2,
    d.QtyLevel3,
    d.PriceLevel3,
    d.QtyLevel4,
    d.PriceLevel4,
    d.DiscountAmount,
    d.DiscountPercent
                FROM z_tb_Item i
                JOIN z_tb_ItemDet d ON i.ItemId = d.ItemId
                WHERE i.Descrip LIKE {0} and d.LocationId = {1}";

            try
            {
                return await ItemzWithDetails.FromSqlRaw(sql, $"%{query}%", locationId).ToListAsync();
            }
            catch (Exception ex)
            {
                Log.Error($"Error searching itemz: {ex.Message}");
                throw;
            }
        }

        // ─── CRUD ─────────────────────────────────────────────────────────────────

        public async Task<Itemz> InsertItemzAsync(Itemz item)
        {
            try
            {
                Itemzs.Add(item);
                await SaveChangesAsync();
                return item;
            }
            catch (Exception ex)
            {
                Log.Error($"Error inserting itemz: {ex.Message}");
                throw;
            }
        }

        public async Task<Itemz> UpdateItemzAsync(Itemz item)
        {
            try
            {
                Itemzs.Update(item);
                await SaveChangesAsync();
                return item;
            }
            catch (Exception ex)
            {
                Log.Error($"Error updating itemz: {ex.Message}");
                throw;
            }
        }

        public async Task DeleteItemzAsync(int itemId)
        {
            try
            {
                var item = await Itemzs.FindAsync(itemId);
                if (item != null)
                {
                    Itemzs.Remove(item);
                    await SaveChangesAsync();
                }
            }
            catch (Exception ex)
            {
                Log.Error($"Error deleting itemz: {ex.Message}");
                throw;
            }
        }

        public async Task<ItemzDet> InsertItemzDetAsync(ItemzDet det)
        {
            try
            {
                ItemzDets.Add(det);
                await SaveChangesAsync();
                return det;
            }
            catch (Exception ex)
            {
                Log.Error($"Error inserting itemzDet: {ex.Message}");
                throw;
            }
        }

        public async Task<ItemzDet> UpdateItemzDetAsync(ItemzDet det)
        {
            try
            {
                ItemzDets.Update(det);
                await SaveChangesAsync();
                return det;
            }
            catch (Exception ex)
            {
                Log.Error($"Error updating itemzDet: {ex.Message}");
                throw;
            }
        }

        // ─── Price links (z_tb_ItemPriceLink, DBScript/03_BackOffice_PriceLink.sql) ───

        public async Task<List<ItemzPriceLink>> GetPriceLinksAsync(int itemId, int locationId)
        {
            return await Database.SqlQueryRaw<ItemzPriceLink>(@"
                SELECT PriceLinkId, ItemId, LocationId, RetailPrice, WholesalePrice, CostPrice, Remark, Status, UserId, CDate, UDate
                FROM dbo.z_tb_ItemPriceLink
                WHERE ItemId = @ItemId AND LocationId = @LocationId AND Status = 1
                ORDER BY RetailPrice",
                new SqlParameter("@ItemId", itemId),
                new SqlParameter("@LocationId", locationId)).ToListAsync();
        }

        // Business errors come back as SqlException 50041–50045
        public async Task<ItemzPriceLink> AddPriceLinkAsync(AddPriceLinkRequest request, int locationId)
        {
            var rows = await Database.SqlQueryRaw<ItemzPriceLink>(
                "EXEC dbo.z_sp_AddPriceLink @ItemId = @ItemId, @LocationId = @LocationId, @RetailPrice = @RetailPrice, " +
                "@WholesalePrice = @WholesalePrice, @CostPrice = @CostPrice, @Remark = @Remark, @UserId = @UserId",
                new SqlParameter("@ItemId", request.ItemId),
                new SqlParameter("@LocationId", locationId),
                new SqlParameter("@RetailPrice", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = request.RetailPrice },
                new SqlParameter("@WholesalePrice", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = (object?)request.WholesalePrice ?? DBNull.Value },
                new SqlParameter("@CostPrice", SqlDbType.Decimal) { Precision = 18, Scale = 2, Value = (object?)request.CostPrice ?? DBNull.Value },
                new SqlParameter("@Remark", SqlDbType.NVarChar, 50) { Value = (object?)request.Remark ?? DBNull.Value },
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)request.UserId ?? DBNull.Value }).ToListAsync();
            return rows.First();
        }

        // Items > Price link cleanup: all active links with their stock and sales (the reason is worked out in C#)
        public async Task<PriceLinkReview> GetPriceLinkReviewAsync(int locationId, int days)
        {
            var rows = await Database.SqlQueryRaw<PriceLinkReviewRow>(@"
                ;WITH Links AS (
                    SELECT PriceLinkId, ItemId, RetailPrice, CostPrice, CDate
                    FROM dbo.z_tb_ItemPriceLink WHERE LocationId = @LocationId AND Status = 1),
                Sales AS (
                    SELECT s.ItemId, s.UnitPrice, COUNT(*) AS Lines, MAX(h.InvDate) AS LastSold
                    FROM dbo.z_tb_SalesInvoice h
                    JOIN dbo.z_tb_SalesInvoiceItem s ON s.InvoiceId = h.InvoiceId
                    WHERE h.LocationId = @LocationId AND h.Status = 1 AND h.InvType = 1 AND h.InvDate >= @From
                      AND EXISTS (SELECT 1 FROM Links l WHERE l.ItemId = s.ItemId)
                    GROUP BY s.ItemId, s.UnitPrice),
                ItemSales AS (SELECT ItemId, SUM(Lines) AS Lines FROM Sales GROUP BY ItemId),
                PriceStock AS (
                    SELECT PriceLinkId, SUM(Qty) AS Qty FROM dbo.z_tb_StockBatch
                    WHERE PriceLinkId IS NOT NULL AND Qty > 0 GROUP BY PriceLinkId)
                SELECT l.PriceLinkId, l.ItemId, i.RefCode, i.Descrip, i.Status AS ItemStatus,
                       d.RetailPrice AS NormalPrice, l.RetailPrice AS LinkPrice,
                       ISNULL(NULLIF(l.CostPrice, 0), d.CostPrice) AS Cost, l.CDate,
                       ISNULL(b.Qty, 0) AS ItemStock, ISNULL(ps.Qty, 0) AS PriceStock,
                       sp.LastSold AS LastSoldAtPrice, ISNULL(it.Lines, 0) AS ItemSales
                FROM Links l
                JOIN dbo.z_tb_Item i ON i.ItemId = l.ItemId
                LEFT JOIN dbo.z_tb_ItemDet d ON d.ItemId = l.ItemId AND d.LocationId = @LocationId
                LEFT JOIN dbo.z_tb_StockBalance b ON b.ItemId = l.ItemId AND b.LocationId = @LocationId
                LEFT JOIN PriceStock ps ON ps.PriceLinkId = l.PriceLinkId
                LEFT JOIN Sales sp ON sp.ItemId = l.ItemId AND sp.UnitPrice = l.RetailPrice
                LEFT JOIN ItemSales it ON it.ItemId = l.ItemId
                ORDER BY i.Descrip, l.ItemId, l.RetailPrice",
                new SqlParameter("@LocationId", locationId),
                new SqlParameter("@From", SqlDbType.DateTime) { Value = DateTime.Today.AddDays(-days) }).ToListAsync();

            foreach (var row in rows)
                row.Reason = PriceLinkReviewRow.ReasonOf(row, DateTime.Today);

            var first = await Database.SqlQueryRaw<DateTime?>(
                    "SELECT MIN(InvDate) AS Value FROM dbo.z_tb_SalesInvoice WHERE LocationId = @LocationId",
                    new SqlParameter("@LocationId", locationId)).ToListAsync();

            return new PriceLinkReview { Days = days, SalesFrom = first.FirstOrDefault(), Links = rows };
        }

        // Many links at once: the same as z_sp_DeletePriceLink (Status 0 + UDate, so the tills drop them), all or nothing.
        // Returns how many were still active.
        public async Task<int> DeletePriceLinksAsync(IReadOnlyCollection<int> priceLinkIds, int locationId, int? userId)
        {
            await using var tx = await Database.BeginTransactionAsync();
            var deleted = 0;
            foreach (var ids in priceLinkIds.Chunk(500))
            {
                // the ids are ints: safe to put in the statement
                var sql = "UPDATE dbo.z_tb_ItemPriceLink SET Status = 0, UDate = GETDATE(), UserId = ISNULL(@UserId, UserId) " +
                          "WHERE Status = 1 AND LocationId = @LocationId AND PriceLinkId IN (" + string.Join(",", ids) + ")";
                deleted += await Database.ExecuteSqlRawAsync(sql,
                    new SqlParameter("@LocationId", locationId),
                    new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value });
            }
            await tx.CommitAsync();
            return deleted;
        }

        public async Task DeletePriceLinkAsync(int priceLinkId, int? userId)
        {
            await Database.ExecuteSqlRawAsync(
                "EXEC dbo.z_sp_DeletePriceLink @PriceLinkId = @PriceLinkId, @UserId = @UserId",
                new SqlParameter("@PriceLinkId", priceLinkId),
                new SqlParameter("@UserId", SqlDbType.Int) { Value = (object?)userId ?? DBNull.Value });
        }
    }
}
