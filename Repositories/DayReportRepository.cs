using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.Extensions.Options;
using Serilog;

namespace ItemApi.Repositories
{
    // Back office Day Reports: any past day — per till sales and drawer cash, the Zs, paid in / out, items, bills.
    // Only as complete as the uploads: a till that is offline shows its bills (and cash in / out) when it reconnects.
    public class DayReportRepository : IDayReportRepository
    {
        private readonly AppDbContext _context;
        private readonly int _locationId;

        public DayReportRepository(AppDbContext context, IOptions<AppSettings> appSettings)
        {
            _context = context;
            _locationId = appSettings.Value.LocationId;
        }

        public async Task<DayReport> GetDayAsync(DateTime date, int? terminalId)
        {
            try
            {
                var report = new DayReport
                {
                    Date = date.Date,
                    TerminalId = terminalId,
                    Tills = await _context.GetDayTillsAsync(date, _locationId, terminalId),
                    ZReports = await _context.GetDayZReportsAsync(date, _locationId, terminalId),
                    CashMovements = await _context.GetDayCashMovementsAsync(date, _locationId, terminalId)
                };
                // counted cash at day end (U054) of each Z
                var counted = (await _context.GetZCashCountsAsync(report.ZReports.Select(z => z.ZId).ToList()))
                    .ToDictionary(c => c.ZId, c => c.CountedCash);
                foreach (var z in report.ZReports)
                    z.CountedCash = counted.GetValueOrDefault(z.ZId);
                return report;
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task<List<DayItem>> GetItemsAsync(DateTime date, int? terminalId)
        {
            try
            {
                return await _context.GetDayItemsAsync(date, _locationId, terminalId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task<List<DayBill>> GetBillsAsync(DateTime date, int? terminalId)
        {
            try
            {
                return await _context.GetDayBillsAsync(date, _locationId, terminalId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // void lines / bills, qty cuts and No Sale only show for tills with U019 (zf_tb_VoidLog) and the new TillService
        public async Task<DayLoss> GetLossAsync(DateTime date, int? terminalId)
        {
            try
            {
                return new DayLoss
                {
                    Date = date.Date,
                    TerminalId = terminalId,
                    Cashiers = await _context.GetDayLossCashiersAsync(date, _locationId, terminalId),
                    Voids = await _context.GetDayVoidsAsync(date, _locationId, terminalId),
                    NoSales = await _context.GetDayNoSalesAsync(date, _locationId, terminalId)
                };
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // bills found still open after a restart; only tills with U022 (zf_tb_AbandonedBill) and the new TillService send them
        public async Task<DayAbandoned> GetAbandonedAsync(DateTime date, int? terminalId)
        {
            try
            {
                return new DayAbandoned
                {
                    Date = date.Date,
                    TerminalId = terminalId,
                    Bills = await _context.GetDayAbandonedAsync(date, _locationId, terminalId),
                    Lines = await _context.GetDayAbandonedLinesAsync(date, _locationId, terminalId)
                };
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // bank transfer / cheque payments for matching with the bank statement (U042)
        public async Task<List<DayBankChequeRow>> GetBankChequeAsync(DateTime from, DateTime to, int? terminalId, int? payType, int? status)
        {
            try
            {
                return await _context.GetDayBankChequeAsync(from, to, _locationId, terminalId, payType, status);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // received / pending of bank transfer & cheque lines (U060)
        public async Task<int> SetBankChequeStatusAsync(BankChequeStatusRequest request, int? userId)
        {
            try
            {
                return await _context.SetBankChequeStatusAsync(request, _locationId, userId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // correct a bank transfer / cheque reference (U074)
        public async Task<int> SetBankChequeRefAsync(BankChequeRefRequest request, int? userId)
        {
            try
            {
                return await _context.SetBankChequeRefAsync(request, _locationId, userId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        // customer payments and balances (U082)
        public async Task<List<BankChequeBalance>> GetBankChequeBalancesAsync()
        {
            try
            {
                return await _context.GetBankChequeBalancesAsync(_locationId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task<BankChequeAccount> GetBankChequeAccountAsync(int customerId)
        {
            try
            {
                return await _context.GetBankChequeAccountAsync(customerId, _locationId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task<BankChequeReceiveResult> ReceiveBankChequeAsync(BankChequeReceiveRequest request, int? userId)
        {
            try
            {
                return await _context.ReceiveBankChequeAsync(request, _locationId, userId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task CancelBankChequeReceiptAsync(int receiptId, string reason, int? userId)
        {
            try
            {
                await _context.CancelBankChequeReceiptAsync(receiptId, reason, _locationId, userId);
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }

        public async Task<DayBillDetail?> GetBillAsync(string invoiceNo)
        {
            try
            {
                return await _context.GetDayBillAsync(invoiceNo.Trim().ToUpperInvariant());
            }
            catch (Exception ex)
            {
                Log.Error($"Error: {ex.Message}");
                throw;
            }
        }
    }
}
