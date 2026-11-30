using System.Drawing;
using System.Drawing.Imaging;
using System.Drawing.Text;
using ItemApi.Models;

namespace ItemApi.Service
{
    // Day end slips on WhatsApp (U078): a till slip drawn as it is printed (fixed width letters, bold, tall, wide) as PNG
    // pictures. A long slip is cut into more than one picture - WhatsApp shrinks very tall ones until they can't be read.
    public static class WaZSlipImage
    {
        private const int CellW = 12, RowH = 26, Pad = 24, MaxRows = 60;

        private static int Rows(WaZSlipLine l) => l.Tall ? 2 : 1;

        public static List<List<WaZSlipLine>> Parts(List<WaZSlipLine> lines)
        {
            var parts = new List<List<WaZSlipLine>>();
            var part = new List<WaZSlipLine>();
            var rows = 0;
            foreach (var l in lines)
            {
                if (part.Count > 0 && rows + Rows(l) > MaxRows)
                {
                    parts.Add(part);
                    part = new();
                    rows = 0;
                }
                part.Add(l);
                rows += Rows(l);
            }
            if (part.Count > 0) parts.Add(part);
            return parts;
        }

        public static byte[] Render(List<WaZSlipLine> lines, int width)
        {
            using var bmp = new Bitmap(width * CellW + Pad * 2, lines.Sum(Rows) * RowH + Pad * 2);
            using var g = Graphics.FromImage(bmp);
            using var normal = new Font("Consolas", 20f, FontStyle.Regular, GraphicsUnit.Pixel);
            using var bold = new Font("Consolas", 20f, FontStyle.Bold, GraphicsUnit.Pixel);
            using var fmt = new StringFormat(StringFormat.GenericTypographic) { Alignment = StringAlignment.Center };
            g.Clear(Color.White);
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            var y = Pad;
            foreach (var l in lines)
            {
                var text = l.Text ?? "";
                int sx = l.Wide ? 2 : 1, sy = Rows(l);
                var free = Math.Max(0, width - text.Length * sx);
                var x = Pad + CellW * (l.Align switch { 1 => free / 2, 2 => free, _ => 0 });
                var state = g.Save();
                g.TranslateTransform(x, y);
                g.ScaleTransform(sx, sy);
                // a letter a cell: the columns stay straight as on the paper
                for (var i = 0; i < text.Length; i++)
                    if (text[i] != ' ')
                        g.DrawString(text[i].ToString(), l.Bold ? bold : normal, Brushes.Black, i * CellW + CellW / 2f, 1, fmt);
                g.Restore(state);
                y += sy * RowH;
            }

            using var ms = new MemoryStream();
            bmp.Save(ms, ImageFormat.Png);
            return ms.ToArray();
        }
    }
}
