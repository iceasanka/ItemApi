using ItemApi.Models;

namespace ItemApi.Interface
{
    public interface IDayReportRepository
    {
        Task<DayReport> GetDayAsync(DateTime date, int? terminalId);
        Task<List<DayItem>> GetItemsAsync(DateTime date, int? terminalId);
        Task<List<DayBill>> GetBillsAsync(DateTime date, int? terminalId);
        Task<DayBillDetail?> GetBillAsync(string invoiceNo);
        Task<DayLoss> GetLossAsync(DateTime date, int? terminalId);
        Task<DayAbandoned> GetAbandonedAsync(DateTime date, int? terminalId);
        Task<List<DayBankChequeRow>> GetBankChequeAsync(DateTime from, DateTime to, int? terminalId, int? payType, int? status);
        Task<int> SetBankChequeStatusAsync(BankChequeStatusRequest request, int? userId);
        Task<int> SetBankChequeRefAsync(BankChequeRefRequest request, int? userId);
        Task<List<BankChequeBalance>> GetBankChequeBalancesAsync();
        Task<BankChequeAccount> GetBankChequeAccountAsync(int customerId);
        Task<BankChequeReceiveResult> ReceiveBankChequeAsync(BankChequeReceiveRequest request, int? userId);
        Task CancelBankChequeReceiptAsync(int receiptId, string reason, int? userId);
    }
}
