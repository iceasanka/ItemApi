using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Repositories
{
    public class SalaryConfigRepository : ISalaryConfigRepository
    {
        private readonly AppDbContext _context;

        public SalaryConfigRepository(AppDbContext context)
        {
            _context = context;
        }

        // There is always exactly one config row (seeded by the DB script). Take the first.
        public async Task<SalaryConfig> GetConfigAsync()
        {
            return await _context.SalaryConfigs.OrderBy(c => c.ConfigId).FirstAsync();
        }

        public async Task UpdateConfigAsync(SalaryConfig config)
        {
            var existing = await GetConfigAsync();

            existing.BasicSalary = config.BasicSalary;
            existing.ByShop = config.ByShop;
            existing.AttendanceBonus = config.AttendanceBonus;
            existing.OtRate = config.OtRate;
            existing.MhPay = config.MhPay;
            existing.MhOtRate = config.MhOtRate;
            existing.TargetBonus = config.TargetBonus;
            existing.IsTargetBonusEnabled = config.IsTargetBonusEnabled;
            existing.PayMethod = config.PayMethod;
            existing.AllowedLeaveDays = config.AllowedLeaveDays;
            existing.LeaveDeductionPerDay = config.LeaveDeductionPerDay;
            if (config.FixedFrom != default)
                existing.FixedFrom = new DateTime(config.FixedFrom.Year, config.FixedFrom.Month, 1);
            existing.ModifiedDate = DateTime.Now;

            await _context.SaveChangesAsync();
        }
    }
}
