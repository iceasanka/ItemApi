using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using ItemApi.Models;

namespace ItemApi.Service
{
    // WhatsApp bills (U076, setting WaBill.Image): the bill as a PNG picture, laid out like the bill box of the
    // Bank transfer & cheque report - shop, bill no, date / till / Z / cashier, the items (# / item / qty / price /
    // amount), sub total, bill discount, total and the payments with their reference. Sinhala item names in Iskoola Pota.
    public static class WaBillImage
    {
        private const int W = 680, Pad = 24;
        private static readonly CultureInfo Lk = CultureInfo.GetCultureInfo("en-US");
        private static string Rs(decimal n) => n.ToString("#,##0.00", Lk);
        private static string Qty(decimal n) => n.ToString("0.###", Lk);

        private static readonly Dictionary<int, string> PayName = new()
        {
            [1] = "Cash", [2] = "Card", [3] = "Credit", [4] = "Voucher", [5] = "Bank transfer", [6] = "Cheque",
        };

        private static bool IsSinhala(string s) => s.Any(c => c >= '඀' && c <= '෿');

        public static byte[] Render(DayBillDetail b, string shop, string? customer)
        {
            using var fShop = new Font("Segoe UI", 15f, FontStyle.Bold, GraphicsUnit.Pixel);
            using var fTitle = new Font("Segoe UI", 20f, FontStyle.Bold, GraphicsUnit.Pixel);
            using var fSmall = new Font("Segoe UI", 12.5f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var fHead = new Font("Segoe UI", 13f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var fCell = new Font("Segoe UI", 14f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var fCellB = new Font("Segoe UI", 14f, FontStyle.Bold, GraphicsUnit.Pixel);
            using var fSin = new Font("Iskoola Pota", 15f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var fTot = new Font("Segoe UI", 15f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var fTotB = new Font("Segoe UI", 16f, FontStyle.Bold, GraphicsUnit.Pixel);

            // columns: # | item | qty | price | amount  (x = left edge, right-aligned ones drawn to their right edge)
            const int cNum = Pad + 10, cItem = Pad + 46, rQty = W - Pad - 230, rPrice = W - Pad - 120, rAmt = W - Pad - 10;
            var itemW = rQty - 60 - cItem;

            // measure the item rows (a long name wraps)
            using var probe = new Bitmap(1, 1);
            using var pg = Graphics.FromImage(probe);
            pg.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            var rowH = b.Lines.Select(l =>
            {
                var name = l.Name ?? "";
                var h = pg.MeasureString(name, IsSinhala(name) ? fSin : fCell, itemW).Height;
                return Math.Max(30, (int)Math.Ceiling(h) + 12);
            }).ToList();

            var payLines = b.Payments.Count;
            var height = Pad + 24 + 34 + 22 + (customer != null ? 22 : 0) + 14   // shop, title, sub line, customer, gap
                         + 32 + rowH.Sum() + 16                                     // table
                         + 28 + (b.Discount != 0 ? 28 : 0) + 32 + payLines * 26    // totals, payments
                         + 20 + 30 + Pad;                                           // thank you

            using var bmp = new Bitmap(W, height);
            using var g = Graphics.FromImage(bmp);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            g.Clear(Color.White);

            var ink = Brushes.Black;
            using var grey = new SolidBrush(Color.FromArgb(110, 110, 110));
            using var line = new Pen(Color.FromArgb(220, 220, 220), 1);
            using var headBg = new SolidBrush(Color.FromArgb(244, 245, 247));
            var right = new StringFormat { Alignment = StringAlignment.Far };

            var y = Pad;
            if (shop.Length > 0) g.DrawString(shop, fShop, grey, Pad, y);
            y += 24;
            g.DrawString((b.InvType == 2 ? "REFUND " : "Bill ") + b.InvoiceNo, fTitle, ink, Pad, y);
            y += 34;
            var sub = $"{b.InvDate.ToString("dd/MM/yyyy, h:mm tt", Lk)} · {b.TerminalCode} · Z{b.ZNo}" +
                      (string.IsNullOrWhiteSpace(b.CashierName ?? b.CashierId) ? "" : $" · Cashier {b.CashierName ?? b.CashierId}");
            g.DrawString(sub, fSmall, grey, Pad, y);
            y += 22;
            if (customer != null) { g.DrawString("Customer: " + customer, fSmall, ink, Pad, y); y += 22; }
            y += 14;

            // table head
            var tableTop = y;
            g.FillRectangle(headBg, Pad, y, W - 2 * Pad, 32);
            g.DrawString("#", fHead, grey, cNum, y + 8);
            g.DrawString("Item", fHead, grey, cItem, y + 8);
            g.DrawString("Qty", fHead, grey, new RectangleF(0, y + 8, rQty, 20), right);
            g.DrawString("Price", fHead, grey, new RectangleF(0, y + 8, rPrice, 20), right);
            g.DrawString("Amount", fHead, grey, new RectangleF(0, y + 8, rAmt, 20), right);
            y += 32;
            for (var i = 0; i < b.Lines.Count; i++)
            {
                var l = b.Lines[i];
                var name = l.Name ?? "";
                g.DrawLine(line, Pad, y, W - Pad, y);
                g.DrawString((i + 1).ToString(), fCell, grey, cNum, y + 6);
                g.DrawString(name, IsSinhala(name) ? fSin : fCell, ink, new RectangleF(cItem, y + 6, itemW, rowH[i]));
                g.DrawString(Qty(l.Qty), fCell, ink, new RectangleF(0, y + 6, rQty, 22), right);
                g.DrawString(Rs(l.UnitPrice), fCell, ink, new RectangleF(0, y + 6, rPrice, 22), right);
                g.DrawString(Rs(l.Amount), fCellB, ink, new RectangleF(0, y + 6, rAmt, 22), right);
                y += rowH[i];
            }
            g.DrawRectangle(line, Pad, tableTop, W - 2 * Pad, y - tableTop);
            y += 16;

            // totals block on the right
            var lx = W - Pad - 330;
            void Row(string label, string value, Font f, Brush br, int h)
            {
                g.DrawString(label, f, br, lx, y);
                g.DrawString(value, f, br, new RectangleF(0, y, rAmt, h), right);
                y += h;
            }
            Row("Sub total", Rs(b.GrossAmount), fTot, ink, 28);
            if (b.Discount != 0) Row("Bill discount", "-" + Rs(b.Discount), fTot, ink, 28);
            Row(b.InvType == 2 ? "Refund" : "Total", Rs(b.NetAmount), fTotB, ink, 32);
            foreach (var p in b.Payments)
            {
                var label = PayName.GetValueOrDefault(p.PayType, $"Pay {p.PayType}") +
                            (string.IsNullOrWhiteSpace(p.RefNo) ? "" : " - " + p.RefNo.Trim());
                Row(label, Rs(p.Amount), fTot, grey, 26);
            }
            y += 20;
            g.DrawString("Thank you!", fCell, grey, new RectangleF(0, y, W, 24), new StringFormat { Alignment = StringAlignment.Center });

            using var ms = new MemoryStream();
            bmp.Save(ms, ImageFormat.Png);
            return ms.ToArray();
        }
    }
}
