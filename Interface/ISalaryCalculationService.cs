using ItemApi.Models;

namespace ItemApi.Interface
{
    public interface ISalaryCalculationService
    {
        /// <summary>
        /// Computes the draft pay slips of the month (active employees), saves them and returns the month's pay slips
        /// (final ones as they were finalised).
        /// </summary>
        Task<List<SalaryPayslip>> CalculateAndSaveMonthAsync(int month, int year);

        /// <summary>The month's saved pay slips with name, bank details and phone - nothing is worked out.</summary>
        Task<List<SalaryPayslip>> ReadAsync(int month, int year);

        /// <summary>Works the drafts out again and makes them final (employeeIds empty = all). Returns how many.</summary>
        Task<int> FinalizeAsync(int month, int year, ICollection<int>? employeeIds, int? userId);

        /// <summary>Final pay slips back to draft (employeeIds empty = all). Returns how many.</summary>
        Task<int> ReopenAsync(int month, int year, ICollection<int>? employeeIds);
    }
}
