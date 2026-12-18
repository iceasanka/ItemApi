namespace ItemApi.Service
{
    using Google.Apis.Auth.OAuth2;
    using Google.Apis.Services;
    using Google.Apis.Sheets.v4;
    using Google.Apis.Sheets.v4.Data;
    using ItemApi.Models;
    using Microsoft.Extensions.Options;
    using System.Globalization;

    public class GoogleSheetService : IGoogleSheetService
    {
        // made on first use: a missing credential file only fails the sync (caught by the callers), not every cheque route
        private readonly Lazy<SheetsService> _lazyService;
        private SheetsService _service => _lazyService.Value;
        private readonly string _spreadsheetId = "1S394E29YEWtDKjPQgW5zrdFCfDOrMmid0Z-FXmZvOJw";
        private readonly string _sheetName = "AsankaTemp";
        private readonly AppSettings _appSettings;

        public GoogleSheetService(IWebHostEnvironment env, IOptions<AppSettings> appSettings)
        {
            _appSettings = appSettings.Value;
            _lazyService = new Lazy<SheetsService>(() =>
            {
                var credentialPath = Path.Combine(/*env.ContentRootPath*/_appSettings.Apicre, "peppy-road-357-f3c4409465bf.json");

                var credential = GoogleCredential
                    .FromFile(credentialPath)
                    .CreateScoped(SheetsService.Scope.Spreadsheets);

                return new SheetsService(new BaseClientService.Initializer()
                {
                    HttpClientInitializer = credential,
                    ApplicationName = "Cheque Sync Service",
                });
            });
        }

        public async Task InsertOrUpdateChequeAsync(ChequeCreate cheque)
        {
            string sheetName = _sheetName;

            // 1️⃣ Read the entire sheet
            var range = $"{sheetName}!A1:N1000"; // adjust max rows if needed
            var getRequest = _service.Spreadsheets.Values.Get(_spreadsheetId, range);
            var response = await getRequest.ExecuteAsync();
            var rows = response.Values;

            if (rows == null || rows.Count == 0)
                throw new Exception("Sheet is empty");

            // 2️⃣ Find the month block in Column A
            int monthStartRowIndex = -1;
            for (int i = 0; i < rows.Count; i++)
            {
                if (rows[i].Count > 0 && DateTime.TryParse(rows[i][0].ToString(), out DateTime rowDate))
                {
                    if (rowDate.Month == cheque.ChequeDate.Month && rowDate.Year == cheque.ChequeDate.Year)
                    {
                        monthStartRowIndex = i;
                        break;
                    }
                }
            }

            if (monthStartRowIndex == -1)
                throw new Exception($"Month {cheque.ChequeDate:MMMM yyyy} not found in sheet");

            // 3️⃣ Table headers are the next row after month label
            int headerRowIndex = monthStartRowIndex + 1;
            int dataStartRowIndex = headerRowIndex + 1;

            // 4️⃣ Column indexes (relative to sheet)
            int dateColIndex = 1;       // Column B → Date
            int supplierColIndex = 5;   // Column F → Sup_Name
            var chequeColIndexes = Enumerable.Range(6, 8).ToList(); // Columns G→N → chq_1 → chq_8

            // 5️⃣ Find the row corresponding to the cheque date
            int targetRowIndex = -1;
            for (int i = dataStartRowIndex; i < rows.Count; i++)
            {
                if (rows[i].Count > dateColIndex)
                {
                    if (int.TryParse(rows[i][dateColIndex].ToString(), out int day))
                    {
                        if (day == cheque.ChequeDate.Day)
                        {
                            targetRowIndex = i;
                            break;
                        }
                    }
                }
            }

            if (targetRowIndex == -1)
                throw new Exception($"Date {cheque.ChequeDate:dd} not found in month block");

            var row = rows[targetRowIndex];

            // 6️⃣ Update Supplier Name (append if exists)
            string existingSupplier = row.Count > supplierColIndex ? row[supplierColIndex]?.ToString() : "";
            string newSupplier = string.IsNullOrEmpty(existingSupplier)
                ? cheque.SupplierName
                : existingSupplier + ", " + cheque.SupplierName;

            var supplierRange = $"{sheetName}!{GetColumnLetter(supplierColIndex + 1)}{targetRowIndex + 1}";
            await UpdateCellAsync(supplierRange, newSupplier);

            // 7️⃣ Insert first empty cheque column
            foreach (var colIdx in chequeColIndexes)
            {
                bool isEmpty = row.Count <= colIdx || string.IsNullOrEmpty(row[colIdx]?.ToString());
                if (isEmpty)
                {
                    var cellRange = $"{sheetName}!{GetColumnLetter(colIdx + 1)}{targetRowIndex + 1}";
                    await UpdateCellAsync(cellRange, cheque.Amount.ToString("N0")); // formatted with thousand separators
                    break;
                }
            }
        }

        // After the tills' Z reports of a day reach the back office: that day's row gets Avg_Cash (C) = the cash to bank
        // (counted cash - opening cash, all tills) and Card (D) = card sales. Total (E) is the sheet's own formula,
        // never written. Same month block / day row as the cheques (A = month date, B = day of month).
        public async Task<bool> UpdateDayTakingsAsync(DateTime date, decimal cash, decimal card)
        {
            var response = await _service.Spreadsheets.Values.Get(_spreadsheetId, $"{_sheetName}!A1:N1000").ExecuteAsync();
            var rows = response.Values;
            if (rows == null || rows.Count == 0)
                return false;

            int monthStart = -1;
            for (int i = 0; i < rows.Count; i++)
                if (rows[i].Count > 0 && DateTime.TryParse(rows[i][0]?.ToString(), out var m) && m.Month == date.Month && m.Year == date.Year)
                {
                    monthStart = i;
                    break;
                }
            if (monthStart == -1)
                return false;

            int target = -1;
            for (int i = monthStart + 2; i < rows.Count; i++)
            {
                // the next month's block starts: the day is not in this one
                if (i > monthStart + 2 && rows[i].Count > 0 && DateTime.TryParse(rows[i][0]?.ToString(), out _))
                    break;
                if (rows[i].Count > 1 && int.TryParse(rows[i][1]?.ToString(), out int day) && day == date.Day)
                {
                    target = i;
                    break;
                }
            }
            if (target == -1)
                return false;

            var valueRange = new ValueRange
            {
                Values = new List<IList<object>> { new List<object> { (double)Math.Round(cash, 2), (double)Math.Round(card, 2) } }
            };
            var update = _service.Spreadsheets.Values.Update(valueRange, _spreadsheetId, $"{_sheetName}!C{target + 1}:D{target + 1}");
            update.ValueInputOption = SpreadsheetsResource.ValuesResource.UpdateRequest.ValueInputOptionEnum.USERENTERED;
            await update.ExecuteAsync();
            return true;
        }

        public async Task<List<DateTime>> ClearEstimatesAsync(IReadOnlyCollection<DateTime> days)
        {
            var cleared = new List<DateTime>();
            if (days.Count == 0)
                return cleared;

            var wanted = days.Select(d => d.Date).ToHashSet();
            var rows = await ReadRowsAsync();
            var data = new List<ValueRange>();
            foreach (var day in DayRows(rows))
            {
                // an estimate has no card figure; a day with one was balanced or typed in by hand
                if (!wanted.Contains(day.Date) || Number(rows[day.Row], 2) is null or 0 || Number(rows[day.Row], 3) != 0)
                    continue;
                data.Add(Cells($"C{day.Row + 1}:D{day.Row + 1}", 0, ""));
                cleared.Add(day.Date);
            }
            await WriteAsync(data);
            return cleared;
        }

        public async Task<DateTime?> UpdateAccountBalanceAsync(DateTime from, decimal opening, bool addTakings)
        {
            var rows = await ReadRowsAsync();
            var data = new List<ValueRange>();
            var next = from.Date;
            int previous = 0; // sheet row number of the day before, 0 = the first day
            foreach (var day in DayRows(rows).Where(d => d.Date >= from.Date))
            {
                // stop at a gap in the months, or where the columns are not the ones expected (T, U, V)
                if (day.Date != next || !Is(rows[day.Header], 19, "Chq Amount") || !Is(rows[day.Header], 20, "Day Balance")
                    || !Is(rows[day.Header], 21, "Account Balance"))
                    break;
                int row = day.Row + 1;
                var formula = previous > 0 ? $"=V{previous}+U{row}"
                    : $"={opening.ToString("0.00", CultureInfo.InvariantCulture)}{(addTakings ? "+U" : "-T")}{row}";
                data.Add(Cells($"V{row}", formula));
                previous = row;
                next = next.AddDays(1);
            }
            await WriteAsync(data);
            return data.Count == 0 ? null : next.AddDays(-1);
        }

        private async Task<IList<IList<object>>> ReadRowsAsync() =>
            (await _service.Spreadsheets.Values.Get(_spreadsheetId, $"{_sheetName}!A1:V2000").ExecuteAsync()).Values
            ?? new List<IList<object>>();

        // Month blocks: column A = the month's date, the next row = the headers, then one row per day (B = day number).
        // Row and Header are 0-based.
        private static IEnumerable<(DateTime Date, int Row, int Header)> DayRows(IList<IList<object>> rows)
        {
            DateTime? month = null;
            int header = 0;
            for (int i = 0; i < rows.Count; i++)
            {
                if (rows[i].Count > 0 && DateTime.TryParse(rows[i][0]?.ToString(), CultureInfo.InvariantCulture, DateTimeStyles.None, out var m))
                {
                    month = new DateTime(m.Year, m.Month, 1);
                    header = i + 1;
                }
                else if (month is DateTime first && i > header && rows[i].Count > 1 && int.TryParse(rows[i][1]?.ToString(), out var day)
                         && day >= 1 && day <= DateTime.DaysInMonth(first.Year, first.Month))
                    yield return (first.AddDays(day - 1), i, header);
            }
        }

        // an empty cell = 0, a cell with words = null
        private static decimal? Number(IList<object> row, int column)
        {
            var text = row.Count > column ? row[column]?.ToString() : null;
            if (string.IsNullOrWhiteSpace(text))
                return 0;
            return decimal.TryParse(text, NumberStyles.Any, CultureInfo.InvariantCulture, out var value) ? value : null;
        }

        private static bool Is(IList<object> row, int column, string text) =>
            row.Count > column && string.Equals(row[column]?.ToString()?.Trim(), text, StringComparison.OrdinalIgnoreCase);

        private ValueRange Cells(string cells, params object[] values) =>
            new() { Range = $"{_sheetName}!{cells}", Values = new List<IList<object>> { values.ToList() } };

        private async Task WriteAsync(List<ValueRange> data)
        {
            if (data.Count == 0)
                return;
            var body = new BatchUpdateValuesRequest { ValueInputOption = "USER_ENTERED", Data = data };
            await _service.Spreadsheets.Values.BatchUpdate(body, _spreadsheetId).ExecuteAsync();
        }

        // Helper method to update a single cell
        private async Task UpdateCellAsync(string range, string value)
        {
            var valueRange = new ValueRange
            {
                Values = new List<IList<object>> { new List<object> { value } }
            };
            var updateRequest = _service.Spreadsheets.Values.Update(valueRange, _spreadsheetId, range);
            updateRequest.ValueInputOption = SpreadsheetsResource.ValuesResource.UpdateRequest.ValueInputOptionEnum.USERENTERED;
            await updateRequest.ExecuteAsync();
        }

        // Helper method to convert column index to letter (1 = A)
        private string GetColumnLetter(int columnNumber)
        {
            string columnLetter = "";
            while (columnNumber > 0)
            {
                int modulo = (columnNumber - 1) % 26;
                columnLetter = Convert.ToChar(65 + modulo) + columnLetter;
                columnNumber = (columnNumber - modulo) / 26;
            }
            return columnLetter;
        }

        public async Task MarkChequeAsDebitedAsync(ChequeCreate cheque)
        {
            try
            {
                await EnsureSheetInitializedAsync();

                string sheetName = _sheetName;

                var range = $"{sheetName}!A1:N1000";
                var getRequest = _service.Spreadsheets.Values.Get(_spreadsheetId, range);
                var response = await getRequest.ExecuteAsync();
                var rows = response.Values;

                if (rows == null || rows.Count == 0)
                    return;

                // 1️⃣ Find month block (Column A)
                int monthStartRowIndex = -1;

                for (int i = 0; i < rows.Count; i++)
                {
                    if (rows[i].Count > 0 && DateTime.TryParse(rows[i][0].ToString(), out DateTime rowDate))
                    {
                        if (rowDate.Month == cheque.ChequeDate.Month &&
                            rowDate.Year == cheque.ChequeDate.Year)
                        {
                            monthStartRowIndex = i;
                            break;
                        }
                    }
                }

                if (monthStartRowIndex == -1)
                    return;

                int headerRowIndex = monthStartRowIndex + 1;
                int dataStartRowIndex = headerRowIndex + 1;

                int dateColIndex = 1; // B
                var chequeColIndexes = Enumerable.Range(6, 8).ToList(); // G → N

                int targetRowIndex = -1;

                for (int i = dataStartRowIndex; i < rows.Count; i++)
                {
                    if (rows[i].Count > dateColIndex &&
                        int.TryParse(rows[i][dateColIndex]?.ToString(), out int day))
                    {
                        if (day == cheque.ChequeDate.Day)
                        {
                            targetRowIndex = i;
                            break;
                        }
                    }
                }

                if (targetRowIndex == -1)
                    return;

                var row = rows[targetRowIndex];

                string formattedAmount = cheque.Amount.ToString("N0");

                foreach (var colIdx in chequeColIndexes)
                {
                    if (row.Count > colIdx)
                    {
                        var cellValue = row[colIdx]?.ToString()?.Replace(",", "");

                        if (decimal.TryParse(cellValue, out decimal sheetAmount))
                        {
                            if (Math.Round(sheetAmount, 2) == Math.Round(cheque.Amount, 2))
                            {
                                await ColorCellGreen(targetRowIndex, colIdx);
                                break;
                            }
                        }
                    }
                }
            }
            catch (Exception ex)
            {

                throw ex;
            }
        }

        private int _sheetId;
        private async Task EnsureSheetInitializedAsync()
        {
            if (_sheetId != 0)
                return;

            var spreadsheet = await _service.Spreadsheets
                .Get(_spreadsheetId)
                .ExecuteAsync();

            var sheet = spreadsheet.Sheets
                .FirstOrDefault(s => s.Properties.Title == _sheetName);

            if (sheet == null)
                throw new Exception($"Sheet '{_sheetName}' not found.");

            _sheetId = sheet.Properties.SheetId.Value;
        }


        private async Task ColorCellGreen(int rowIndex, int colIndex)
        {
            try
            {
                int sheetId = _sheetId;

                // 3️⃣ Build formatting request
                var request = new Request
                {
                    RepeatCell = new RepeatCellRequest
                    {
                        Range = new GridRange
                        {
                            SheetId = sheetId,
                            StartRowIndex = rowIndex,
                            EndRowIndex = rowIndex + 1,
                            StartColumnIndex = colIndex,
                            EndColumnIndex = colIndex + 1
                        },
                        Cell = new CellData
                        {
                            UserEnteredFormat = new CellFormat
                            {
                                BackgroundColor = new Color
                                {
                                    Red = 0.6f,
                                    Green = 0.9f,
                                    Blue = 0.6f
                                }
                            }
                        },
                        Fields = "userEnteredFormat.backgroundColor"
                    }
                };

                var batchUpdateRequest = new BatchUpdateSpreadsheetRequest
                {
                    Requests = new List<Request> { request }
                };

                await _service.Spreadsheets
                    .BatchUpdate(batchUpdateRequest, _spreadsheetId)
                    .ExecuteAsync();

            }
            catch (Exception ex)
            {

                throw ex;
            }
        }





    }

}
