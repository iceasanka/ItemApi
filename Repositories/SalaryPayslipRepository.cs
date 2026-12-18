using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Repositories
{
    public class SalaryPayslipRepository : ISalaryPayslipRepository
    {
        private readonly AppDbContext _context;

        public SalaryPayslipRepository(AppDbContext context)
        {
            _context = context;
        }

        public async Task<List<SalaryPayslip>> GetByMonthAsync(int month, int year)
        {
            return await _context.SalaryPayslips
                .Where(p => p.PayMonth == month && p.PayYear == year)
                .ToListAsync();
        }

        public async Task<SalaryPayslip?> GetByEmployeeAndMonthAsync(int employeeId, int month, int year)
        {
            return await _context.SalaryPayslips.FirstOrDefaultAsync(p =>
                p.EmployeeId == employeeId && p.PayMonth == month && p.PayYear == year);
        }
    }
}
