using System.ComponentModel.DataAnnotations.Schema;

namespace ItemApi.Models
{
    // Items > Price link cleanup (Docs/StockSystem.md §5, Price links): every active link with what speaks for keeping
    // or deleting it. Nothing is deleted by itself - the user ticks the links.
    public class PriceLinkReviewRow
    {
        public int PriceLinkId { get; set; }
        public int ItemId { get; set; }
        public string? RefCode { get; set; }
        public string? Descrip { get; set; }
        public int ItemStatus { get; set; }
        public decimal? NormalPrice { get; set; }
        public decimal LinkPrice { get; set; }
        public decimal? Cost { get; set; }          // the link's cost, else the item's
        public DateTime CDate { get; set; }
        public decimal ItemStock { get; set; }      // the item's stock balance
        public decimal PriceStock { get; set; }     // stock recorded at this price (cost batches)
        public DateTime? LastSoldAtPrice { get; set; }  // within the period
        public int ItemSales { get; set; }          // bill lines of the item within the period, any price

        // why: stock | useless | sold | new | belowCost | neverAtPrice | noSales
        [NotMapped]
        public string Reason { get; set; } = "";

        // a link added less than this many days ago has had no time to sell
        public const int NewLinkDays = 30;

        // the first that applies
        public static string ReasonOf(PriceLinkReviewRow r, DateTime today)
        {
            if (r.PriceStock > 0) return "stock";                                   // keep
            if (r.ItemStatus == 0 || r.LinkPrice == r.NormalPrice) return "useless"; // delete
            if (r.LastSoldAtPrice != null) return "sold";                           // keep
            if (r.CDate >= today.AddDays(-NewLinkDays)) return "new";               // keep
            if (r.Cost > 0 && r.LinkPrice < r.Cost) return "belowCost";             // delete
            return r.ItemSales > 0 ? "neverAtPrice"                                  // delete
                                   : "noSales";                                      // check by hand
        }
    }

    public class PriceLinkReview
    {
        public int Days { get; set; }               // the sales looked at: this many days back
        public DateTime? SalesFrom { get; set; }    // the first bill there is - a shorter history proves less
        public List<PriceLinkReviewRow> Links { get; set; } = new();
    }

    // POST api/Itemz/DeletePriceLinks
    public class DeletePriceLinksRequest
    {
        public List<int> PriceLinkIds { get; set; } = new();
        public int? UserId { get; set; }
    }
}
