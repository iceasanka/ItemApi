using System.Globalization;
using ItemApi.Models;
using QuestPDF.Drawing;
using QuestPDF.Fluent;
using QuestPDF.Helpers;
using QuestPDF.Infrastructure;

namespace ItemApi.Service
{
    // A pay slip on paper and on WhatsApp (U088):
    //   Slip   - the 80 mm thermal slip for the bill printer
    //   Pdf    - A5 pay slips as a PDF; with the bank transfer list in front for the salary admin
    public static class SalaryPayslipDocs
    {
        private static readonly CultureInfo En = CultureInfo.GetCultureInfo("en-US");

        // QuestPDF uses no Windows fonts by itself: the server's Sinhala fonts are registered for names typed in Sinhala
        private static readonly string[] Fonts;

        static SalaryPayslipDocs()
        {
            QuestPDF.Settings.License = LicenseType.Community;

            var fonts = new List<string> { "Lato" };
            var folder = Environment.GetFolderPath(Environment.SpecialFolder.Fonts);
            foreach (var (file, family) in new[] { ("iskpota.ttf", "Iskoola Pota"), ("Nirmala.ttf", "Nirmala UI"), ("Nirmala.ttc", "Nirmala UI") })
            {
                var path = Path.Combine(folder, file);
                if (fonts.Contains(family) || !File.Exists(path)) continue;
                try
                {
                    FontManager.RegisterFontFromFile(path);
                    fonts.Add(family);
                }
                catch (Exception ex)
                {
                    Serilog.Log.Warning(ex, "Pay slip PDF: font {Font} not loaded", path);
                }
            }
            Fonts = fonts.ToArray();
        }

        public static string MonthName(int month, int year) => new DateTime(year, month, 1).ToString("MMMM yyyy", En);

        private static string Rs(decimal n) => n.ToString("#,##0.00", En);

        // the money lines of a pay slip, deductions negative; lines that are 0 are left out (not the basic)
        public static List<(string Label, decimal Amount)> Lines(SalaryPayslip p)
        {
            var rows = new List<(string Label, decimal Amount)>
            {
                (p.PayMethod == SalaryPayMethod.Fixed ? "Basic salary" : "Basic earned", p.BasicEarned),
                ($"Overtime ({p.OtHours:0.#} h)", p.OtAmount),
                ("ByShop allowance", p.ByShop),
                ("Attendance bonus", p.AttendanceBonus),
                ($"Mercantile holiday ({p.MhCount})", p.MhAmount),
                ($"M-holiday OT ({p.MhOtHours:0.#} h)", p.MhOtAmount),
                ("Target bonus", p.TargetBonus),
                ($"Leave deduction ({p.ExtraLeaveDays} x {Rs(p.LeaveDeductionRate)})", -p.LeaveDeduction),
                ("Advances", -p.AdvanceDeduction),
            };
            return rows.Where((r, i) => i == 0 || r.Amount != 0).ToList();
        }

        public static bool HasBank(SalaryPayslip p) =>
            !string.IsNullOrWhiteSpace(p.BankName) && !string.IsNullOrWhiteSpace(p.BankAccountNo);

        private static string? LeaveText(SalaryPayslip p) =>
            p.PayMethod == SalaryPayMethod.Fixed ? $"{p.LeaveDays} ({p.AllowedLeaveDays} free)" : null;

        public static ReceiptSlip Slip(SalaryPayslip p, string shop, int width)
        {
            var doc = new ReceiptSlip(width);
            if (shop.Length > 0) doc.Line(shop, SlipAlign.Center, bold: true, tall: true);
            doc.Line("PAY SLIP", SlipAlign.Center, bold: true);
            doc.Line(MonthName(p.PayMonth, p.PayYear), SlipAlign.Center);
            if (p.Status != SalaryCalculationService.Final) doc.Line("*** DRAFT - NOT FINAL ***", SlipAlign.Center, bold: true);
            doc.Divider();
            doc.Line(p.EmployeeName ?? $"Employee {p.EmployeeId}", bold: true);
            doc.LeftRight("Days present", $"{p.DaysPresent} / {p.TotalDaysInMonth}");
            if (LeaveText(p) is { } leave) doc.LeftRight("Leave days", leave);
            doc.Divider();
            foreach (var (label, amount) in Lines(p))
                doc.LeftRight(label, Rs(amount));
            doc.Divider('=');
            doc.LeftRight("NET SALARY", Rs(p.NetSalary), bold: true, tall: true);
            doc.Divider('=');
            if (HasBank(p))
            {
                doc.LeftRight("Bank", p.BankName!.Trim());
                if (!string.IsNullOrWhiteSpace(p.BankBranch)) doc.LeftRight("Branch", p.BankBranch.Trim());
                doc.LeftRight("Account no", p.BankAccountNo!.Trim(), bold: true);
                if (!string.IsNullOrWhiteSpace(p.BankAccountName)) doc.LeftRight("Name", p.BankAccountName.Trim());
            }
            doc.Line();
            doc.Line();
            doc.Line("Employee   : ............................");
            doc.Line();
            doc.Line();
            doc.Line("Authorised : ............................");
            return doc;
        }

        // slips = the pay slips to put in; bankList = a first page with who to pay how much (for the salary admin)
        public static byte[] Pdf(List<SalaryPayslip> slips, string shop, bool bankList)
        {
            return Document.Create(container =>
            {
                if (bankList && slips.Count > 0)
                    BankList(container, slips, shop);
                foreach (var slip in slips)
                    SlipPage(container, slip, shop);
            }).GeneratePdf();
        }

        // Latin text in the built-in font; Sinhala names in the Windows fonts of the server
        private static TextStyle Style(TextStyle t, float size) =>
            t.FontFamily(Fonts).FontSize(size).FontColor("#111827");

        private static void BankList(IDocumentContainer container, List<SalaryPayslip> slips, string shop)
        {
            var pay = slips.Where(p => p.NetSalary > 0).ToList();
            var none = slips.Where(p => p.NetSalary <= 0).ToList();
            var first = slips[0];

            container.Page(page =>
            {
                page.Size(PageSizes.A4);
                page.Margin(30);
                page.DefaultTextStyle(t => Style(t, 10));

                page.Header().Column(col =>
                {
                    if (shop.Length > 0) col.Item().Text(shop).FontSize(16).Bold();
                    col.Item().Text($"Salary bank list - {MonthName(first.PayMonth, first.PayYear)}").FontSize(13);
                    col.Item().PaddingTop(6).LineHorizontal(1);
                });

                page.Content().PaddingTop(10).Column(col =>
                {
                    col.Item().Table(table =>
                    {
                        table.ColumnsDefinition(c =>
                        {
                            c.ConstantColumn(22);
                            c.RelativeColumn(3);   // employee
                            c.RelativeColumn(3);   // bank / branch
                            c.RelativeColumn(3);   // account
                            c.ConstantColumn(80);  // amount
                        });
                        table.Header(h =>
                        {
                            foreach (var text in new[] { "#", "Employee", "Bank", "Account" })
                                h.Cell().BorderBottom(1).Padding(3).Text(text).Bold();
                            h.Cell().BorderBottom(1).Padding(3).AlignRight().Text("Amount").Bold();
                        });

                        static IContainer Cell(IContainer c) => c.BorderBottom(0.5f).BorderColor("#D1D5DB").Padding(3);
                        var n = 0;
                        foreach (var p in pay)
                        {
                            Cell(table.Cell()).Text((++n).ToString());
                            Cell(table.Cell()).Text(p.EmployeeName ?? "");
                            if (HasBank(p))
                            {
                                Cell(table.Cell()).Text(string.IsNullOrWhiteSpace(p.BankBranch)
                                    ? p.BankName! : $"{p.BankName} - {p.BankBranch}");
                                Cell(table.Cell()).Text(t =>
                                {
                                    t.Span(p.BankAccountNo!).Bold();
                                    if (!string.IsNullOrWhiteSpace(p.BankAccountName)) t.Span($"\n{p.BankAccountName}").FontSize(8);
                                });
                            }
                            else
                            {
                                Cell(table.Cell()).Text("no bank details").Italic();
                                Cell(table.Cell()).Text("");
                            }
                            Cell(table.Cell()).AlignRight().Text(Rs(p.NetSalary));
                        }
                    });

                    col.Item().PaddingTop(6).AlignRight().Text($"Total ({pay.Count}): {Rs(pay.Sum(p => p.NetSalary))}").FontSize(12).Bold();
                    if (none.Count > 0)
                        col.Item().PaddingTop(10).Text("Nothing to pay: "
                            + string.Join(", ", none.Select(p => $"{p.EmployeeName} ({Rs(p.NetSalary)})")));
                });
            });
        }

        private static void SlipPage(IDocumentContainer container, SalaryPayslip p, string shop)
        {
            container.Page(page =>
            {
                page.Size(PageSizes.A5);
                page.Margin(28);
                page.DefaultTextStyle(t => Style(t, 11));

                page.Content().Column(col =>
                {
                    if (shop.Length > 0) col.Item().AlignCenter().Text(shop).FontSize(16).Bold();
                    col.Item().AlignCenter().Text($"Pay slip - {MonthName(p.PayMonth, p.PayYear)}");
                    if (p.Status != SalaryCalculationService.Final)
                        col.Item().AlignCenter().Text("DRAFT - NOT FINAL").Bold();
                    col.Item().PaddingVertical(8).LineHorizontal(1);

                    col.Item().Text(p.EmployeeName ?? $"Employee {p.EmployeeId}").FontSize(13).Bold();
                    var info = $"Days present {p.DaysPresent} / {p.TotalDaysInMonth}";
                    if (LeaveText(p) is { } leave) info += $"    Leave days {leave}";
                    col.Item().PaddingBottom(8).Text(info).FontColor("#4B5563");

                    col.Item().Table(table =>
                    {
                        table.ColumnsDefinition(c =>
                        {
                            c.RelativeColumn();
                            c.ConstantColumn(100);
                        });
                        foreach (var (label, amount) in Lines(p))
                        {
                            table.Cell().BorderBottom(0.5f).BorderColor("#D1D5DB").PaddingVertical(3).Text(label);
                            table.Cell().BorderBottom(0.5f).BorderColor("#D1D5DB").PaddingVertical(3).AlignRight().Text(Rs(amount));
                        }
                        table.Cell().PaddingVertical(6).Text("NET SALARY").FontSize(13).Bold();
                        table.Cell().PaddingVertical(6).AlignRight().Text(Rs(p.NetSalary)).FontSize(13).Bold();
                    });

                    if (HasBank(p))
                        col.Item().PaddingTop(10).Border(0.5f).BorderColor("#D1D5DB").Padding(6).Column(bank =>
                        {
                            bank.Item().Text("Paid to").FontSize(9).FontColor("#6B7280");
                            bank.Item().Text(string.IsNullOrWhiteSpace(p.BankBranch) ? p.BankName! : $"{p.BankName} - {p.BankBranch}");
                            bank.Item().Text(p.BankAccountNo!).Bold();
                            if (!string.IsNullOrWhiteSpace(p.BankAccountName)) bank.Item().Text(p.BankAccountName!);
                        });
                });
            });
        }
    }
}
