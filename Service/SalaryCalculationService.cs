using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Service
{
    /// <summary>
    /// Pay slip formula:
    /// Basic + OT + ByShop + Attendance bonus (if full attendance) + Mercantile-holiday pay/OT
    /// + Target bonus (if enabled) - Leave deduction - Advances = Net salary.
    ///
    /// Basic depends on the pay method (Salary Config, own value per employee - U088):
    /// - "Fixed": the whole basic salary. Leave days up to the allowed number cost nothing; each day over it takes off
    ///   the employee's deduction per day (else the config one, else basic / days of the month).
    ///   A leave day = a day marked absent, or a past day with no attendance at all. Mercantile holidays are not leave.
    ///   Joined during the month: basic for the days from joining. No day present at all: no basic.
    /// - "Days": basic x days present / days of the month (the only rule before U088; still used for months before
    ///   SalaryConfig.FixedFrom, so months already paid do not change).
    ///
    /// Other rules:
    /// - "Full attendance" = no attendance row in the month marked absent (IsPresent=false, IsMercantileHoliday=false).
    /// - Mercantile-holiday pay/OT is only paid for holiday rows where the employee actually attended (IsPresent=true).
    /// - Target bonus is a flat admin-controlled toggle/amount, not computed from actual sales targets.
    ///
    /// A "Final" pay slip is kept as it is. An advance recorded for its month afterwards is taken off the next pay slip.
    /// </summary>
    public class SalaryCalculationService : ISalaryCalculationService
    {
        public const string Draft = "Draft", Final = "Final";

        private readonly AppDbContext _db;

        public SalaryCalculationService(AppDbContext db)
        {
            _db = db;
        }

        public async Task<List<SalaryPayslip>> CalculateAndSaveMonthAsync(int month, int year)
        {
            await RunAsync(month, year, null, null);
            return await ReadAsync(month, year);
        }

        public async Task<int> FinalizeAsync(int month, int year, ICollection<int>? employeeIds, int? userId)
        {
            return await RunAsync(month, year, pays => employeeIds is not { Count: > 0 } || employeeIds.Contains(pays), userId);
        }

        // Final -> Draft: the advances it took are free again, and it has to be sent again after finalising.
        public async Task<int> ReopenAsync(int month, int year, ICollection<int>? employeeIds)
        {
            var slips = (await _db.SalaryPayslips.Where(p => p.PayMonth == month && p.PayYear == year).ToListAsync())
                .Where(p => p.Status == Final && (employeeIds is not { Count: > 0 } || employeeIds.Contains(p.EmployeeId)))
                .ToList();

            foreach (var slip in slips)
            {
                slip.Status = Draft;
                slip.FinalizedAt = null;
                slip.FinalizedBy = null;
                slip.AdminSentAt = null;
                slip.EmployeeSentAt = null;

                var taken = await _db.SalaryAdvances.Where(a => a.PayslipId == slip.PayslipId).ToListAsync();
                taken.ForEach(a => a.PayslipId = null);
            }

            await _db.SaveChangesAsync();
            return slips.Count;
        }

        // The month's pay slips as saved: every final one, and the drafts of active employees, with name / bank / phone.
        public async Task<List<SalaryPayslip>> ReadAsync(int month, int year)
        {
            var slips = await _db.SalaryPayslips.Where(p => p.PayMonth == month && p.PayYear == year).ToListAsync();
            var ids = slips.Select(s => s.EmployeeId).ToList();
            var employees = (await _db.SalaryEmployees.AsNoTracking().ToListAsync())
                .Where(e => ids.Contains(e.EmployeeId))
                .ToDictionary(e => e.EmployeeId);
            var (from, to) = MonthRange(month, year);
            var late = await _db.SalaryAdvances.AsNoTracking()
                .Where(a => a.PayslipId == null && a.AdvanceDate >= from && a.AdvanceDate < to)
                .ToListAsync();

            var result = new List<SalaryPayslip>();
            foreach (var slip in slips)
            {
                if (!employees.TryGetValue(slip.EmployeeId, out var e)) continue;
                if (slip.Status != Final && e.Status != "Active") continue;

                slip.EmployeeName = e.EmployeeName;
                slip.Phone = e.Phone;
                slip.BankName = e.BankName;
                slip.BankBranch = e.BankBranch;
                slip.BankAccountNo = e.BankAccountNo;
                slip.BankAccountName = e.BankAccountName;
                slip.LateAdvance = slip.Status == Final ? late.Where(a => a.EmployeeId == slip.EmployeeId).Sum(a => a.Amount) : 0;
                result.Add(slip);
            }
            return result.OrderBy(s => s.EmployeeName).ToList();
        }

        // Works out the drafts of the month and saves them; those 'finalize' picks become final. Returns how many.
        private async Task<int> RunAsync(int month, int year, Func<int, bool>? finalize, int? userId)
        {
            var config = await _db.SalaryConfigs.AsNoTracking().OrderBy(c => c.ConfigId).FirstAsync();
            var employees = await _db.SalaryEmployees.AsNoTracking().Where(e => e.Status == "Active").ToListAsync();
            var (from, to) = MonthRange(month, year);

            var slips = await _db.SalaryPayslips.Where(p => p.PayMonth == month && p.PayYear == year).ToListAsync();
            var attendance = await _db.SalaryAttendances.AsNoTracking()
                .Where(a => a.AttendanceDate >= from && a.AttendanceDate < to).ToListAsync();
            var holidays = await _db.SalaryHolidays.AsNoTracking()
                .Where(h => h.HolidayDate >= from && h.HolidayDate < to).Select(h => h.HolidayDate).ToListAsync();

            // advances no final pay slip has taken: this month's, and older ones that came after their month was finalised
            var open = await _db.SalaryAdvances.Where(a => a.PayslipId == null && a.AdvanceDate < to).ToListAsync();
            var finalMonths = (await _db.SalaryPayslips.AsNoTracking().Where(p => p.Status == Final)
                    .Select(p => new { p.EmployeeId, p.PayMonth, p.PayYear }).ToListAsync())
                .Select(p => (p.EmployeeId, p.PayYear, p.PayMonth))
                .ToHashSet();

            var finalized = new List<(SalaryPayslip Slip, List<SalaryAdvance> Advances)>();
            foreach (var employee in employees)
            {
                var slip = slips.FirstOrDefault(p => p.EmployeeId == employee.EmployeeId);
                if (slip?.Status == Final) continue;

                var advances = open.Where(a => a.EmployeeId == employee.EmployeeId
                        && (a.AdvanceDate >= from || finalMonths.Contains((a.EmployeeId, a.AdvanceDate.Year, a.AdvanceDate.Month))))
                    .ToList();
                var calculated = Calculate(employee, config,
                    attendance.Where(a => a.EmployeeId == employee.EmployeeId).ToList(),
                    holidays, advances.Sum(a => a.Amount), month, year, DateTime.Today);

                if (slip == null)
                {
                    slip = calculated;
                    _db.SalaryPayslips.Add(slip);
                }
                else
                {
                    CopyFigures(calculated, slip);
                }

                if (finalize?.Invoke(employee.EmployeeId) == true)
                {
                    slip.Status = Final;
                    slip.FinalizedAt = DateTime.Now;
                    slip.FinalizedBy = userId;
                    finalized.Add((slip, advances));
                }
            }

            await using var transaction = await _db.Database.BeginTransactionAsync();
            await _db.SaveChangesAsync();   // new pay slips get their ids here
            foreach (var (slip, advances) in finalized)
                advances.ForEach(a => a.PayslipId = slip.PayslipId);
            await _db.SaveChangesAsync();
            await transaction.CommitAsync();
            return finalized.Count;
        }

        // One employee's month. attendance = their rows of the month, holidays = the calendar days of the month,
        // advances = the amount to take off, today = days from today on that are not marked are not leave yet.
        public static SalaryPayslip Calculate(SalaryEmployee employee, SalaryConfig config, List<SalaryAttendance> attendance,
            ICollection<DateTime> holidays, decimal advances, int month, int year, DateTime today)
        {
            var (monthStart, _) = MonthRange(month, year);
            var totalDaysInMonth = DateTime.DaysInMonth(year, month);

            var basicRate = employee.BasicOverride ?? config.BasicSalary;
            var byShop = employee.ByShopOverride ?? config.ByShop;
            var attendanceBonusRate = employee.AttendanceBonusOverride ?? config.AttendanceBonus;
            var otRate = employee.OtRateOverride ?? config.OtRate;
            var mhPay = employee.MhPayOverride ?? config.MhPay;
            var mhOtRate = employee.MhOtRateOverride ?? config.MhOtRate;
            var targetBonusAmount = employee.TargetBonusOverride ?? config.TargetBonus;
            var isTargetBonusEnabled = employee.IsTargetBonusEnabledOverride ?? config.IsTargetBonusEnabled;

            var regularDays = attendance.Where(a => !a.IsMercantileHoliday).ToList();
            var holidayDays = attendance.Where(a => a.IsMercantileHoliday).ToList();

            var absentDays = regularDays.Count(a => !a.IsPresent);
            var otHours = regularDays.Where(a => a.IsPresent).Sum(a => a.OtHours);

            var mhWorkedDays = holidayDays.Where(a => a.IsPresent).ToList();
            var mhCount = mhWorkedDays.Count;
            var mhOtHours = mhWorkedDays.Sum(a => a.OtHours);

            // Days actually attended, including holidays worked - those also earn the separate
            // mhAmount/mhOtAmount bonus on top.
            var daysPresent = regularDays.Count(a => a.IsPresent) + mhCount;

            var method = employee.PayMethodOverride ?? config.PayMethod;
            if (monthStart < new DateTime(config.FixedFrom.Year, config.FixedFrom.Month, 1))
                method = SalaryPayMethod.Days;

            decimal basicEarned, deductionRate = 0, leaveDeduction = 0;
            int leaveDays = 0, allowedLeaveDays = 0, extraLeaveDays = 0, unmarkedDays = 0;

            if (method == SalaryPayMethod.Fixed)
            {
                var rows = attendance.GroupBy(a => a.AttendanceDate.Date).ToDictionary(g => g.Key, g => g.First());
                var holidaySet = holidays.Select(h => h.Date).ToHashSet();

                // the first day counted: day 1, or for someone who joined in (or after) this month the join date - but
                // not later than their first attendance (a join date is often the day the employee was typed in)
                var firstDay = 1;
                if (employee.JoinDate.Date > monthStart)
                {
                    firstDay = employee.JoinDate.Date > monthStart.AddDays(totalDaysInMonth - 1)
                        ? totalDaysInMonth + 1 : employee.JoinDate.Day;
                    if (rows.Count > 0) firstDay = Math.Min(firstDay, rows.Keys.Min().Day);
                }

                for (var day = firstDay; day <= totalDaysInMonth; day++)
                {
                    var date = monthStart.AddDays(day - 1);
                    rows.TryGetValue(date, out var row);
                    if (row?.IsPresent == true || row?.IsMercantileHoliday == true || holidaySet.Contains(date)) continue;
                    if (row == null)
                    {
                        if (date >= today.Date) continue;   // not marked yet
                        unmarkedDays++;
                    }
                    leaveDays++;
                }

                var employedDays = totalDaysInMonth - firstDay + 1;
                basicEarned = daysPresent == 0 ? 0
                    : employedDays >= totalDaysInMonth ? basicRate
                    : Money(basicRate * Math.Max(0, employedDays) / totalDaysInMonth);

                allowedLeaveDays = Math.Max(0, employee.AllowedLeaveDaysOverride ?? config.AllowedLeaveDays);
                extraLeaveDays = Math.Max(0, leaveDays - allowedLeaveDays);
                deductionRate = employee.LeaveDeductionOverride ?? config.LeaveDeductionPerDay
                    ?? Money(basicRate / totalDaysInMonth);
                leaveDeduction = Math.Min(basicEarned, Money(extraLeaveDays * deductionRate));
            }
            else
            {
                method = SalaryPayMethod.Days;
                basicEarned = Money(basicRate * daysPresent / totalDaysInMonth);
            }

            var otAmount = Money(otHours * otRate);
            var mhAmount = Money(mhCount * mhPay);
            var mhOtAmount = Money(mhOtHours * mhOtRate);
            var attendanceBonus = absentDays == 0 ? attendanceBonusRate : 0m;
            var targetBonus = isTargetBonusEnabled ? targetBonusAmount : 0m;

            var netSalary = basicEarned + otAmount + byShop + attendanceBonus
                + mhAmount + mhOtAmount + targetBonus - leaveDeduction - advances;

            return new SalaryPayslip
            {
                EmployeeId = employee.EmployeeId,
                EmployeeName = employee.EmployeeName,
                PayMonth = month,
                PayYear = year,
                TotalDaysInMonth = totalDaysInMonth,
                DaysPresent = daysPresent,
                BasicEarned = basicEarned,
                PayMethod = method,
                LeaveDays = leaveDays,
                AllowedLeaveDays = allowedLeaveDays,
                ExtraLeaveDays = extraLeaveDays,
                UnmarkedDays = unmarkedDays,
                LeaveDeductionRate = deductionRate,
                LeaveDeduction = leaveDeduction,
                OtHours = otHours,
                OtAmount = otAmount,
                ByShop = byShop,
                AttendanceBonus = attendanceBonus,
                MhCount = mhCount,
                MhAmount = mhAmount,
                MhOtHours = mhOtHours,
                MhOtAmount = mhOtAmount,
                TargetBonus = targetBonus,
                AdvanceDeduction = advances,
                NetSalary = Money(netSalary),
                Status = Draft,
                GeneratedDate = DateTime.Now
            };
        }

        private static void CopyFigures(SalaryPayslip from, SalaryPayslip to)
        {
            to.TotalDaysInMonth = from.TotalDaysInMonth;
            to.DaysPresent = from.DaysPresent;
            to.BasicEarned = from.BasicEarned;
            to.PayMethod = from.PayMethod;
            to.LeaveDays = from.LeaveDays;
            to.AllowedLeaveDays = from.AllowedLeaveDays;
            to.ExtraLeaveDays = from.ExtraLeaveDays;
            to.UnmarkedDays = from.UnmarkedDays;
            to.LeaveDeductionRate = from.LeaveDeductionRate;
            to.LeaveDeduction = from.LeaveDeduction;
            to.OtHours = from.OtHours;
            to.OtAmount = from.OtAmount;
            to.ByShop = from.ByShop;
            to.AttendanceBonus = from.AttendanceBonus;
            to.MhCount = from.MhCount;
            to.MhAmount = from.MhAmount;
            to.MhOtHours = from.MhOtHours;
            to.MhOtAmount = from.MhOtAmount;
            to.TargetBonus = from.TargetBonus;
            to.AdvanceDeduction = from.AdvanceDeduction;
            to.NetSalary = from.NetSalary;
            to.GeneratedDate = from.GeneratedDate;
        }

        private static (DateTime From, DateTime To) MonthRange(int month, int year)
        {
            var from = new DateTime(year, month, 1);
            return (from, from.AddMonths(1));
        }

        private static decimal Money(decimal value) => Math.Round(value, 2);
    }
}
