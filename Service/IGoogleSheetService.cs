using ItemApi.Models;

namespace ItemApi.Service
{
    public interface IGoogleSheetService
    {
        Task InsertOrUpdateChequeAsync(ChequeCreate cheque);

        Task MarkChequeAsDebitedAsync(ChequeCreate cheque);

        // the day's row of the cheque sheet: Avg_Cash (C) = cash to bank, Card (D) = card sales. false = no row for that day.
        Task<bool> UpdateDayTakingsAsync(DateTime date, decimal cash, decimal card);

        // days the tills did not balance: their average (C) becomes 0 and Card (D) empty, the money is in a later Z.
        // A day with a card figure is left alone. Returns the days changed.
        Task<List<DateTime>> ClearEstimatesAsync(IReadOnlyCollection<DateTime> days);

        // Account Balance from the real bank balance: day "from" = opening + its takings - its cheques (opening - its
        // cheques when addTakings is false), every later day = the day before + Day Balance. Returns the last day
        // written, null = no row for "from".
        Task<DateTime?> UpdateAccountBalanceAsync(DateTime from, decimal opening, bool addTakings);
    }

}
