using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Controllers
{
    [ApiController]
    [Route("api/[controller]")]
    public class SalaryAttendanceController : ControllerBase
    {
        public const string PopupKey = "Salary.AttendancePopup";

        private readonly ISalaryAttendanceRepository _repository;
        private readonly ISalaryHolidayRepository _holidayRepository;

        public SalaryAttendanceController(
            ISalaryAttendanceRepository repository,
            ISalaryHolidayRepository holidayRepository)
        {
            _repository = repository;
            _holidayRepository = holidayRepository;
        }

        [HttpGet]
        public async Task<IActionResult> GetMonth([FromQuery] int month, [FromQuery] int year)
        {
            var entries = await _repository.GetByMonthAsync(month, year);
            return Ok(entries);
        }

        // GET: api/SalaryAttendance/today - the home page popup: today's active employees and whether each is marked.
        // enabled = Settings > Salary > Ask for attendance on the home page (false = no popup, empty list).
        [HttpGet("today")]
        public async Task<IActionResult> Today([FromServices] AppDbContext db)
        {
            var today = DateTime.Today;
            var date = today.ToString("yyyy-MM-dd");
            var enabled = (await db.GetSettingsAsync()).FirstOrDefault(s => s.SettingKey == PopupKey)?.EffectiveValue == "1";
            if (!enabled)
                return Ok(new { enabled, date, isHoliday = false, employees = Array.Empty<object>() });

            var tomorrow = today.AddDays(1);
            var rows = await db.SalaryAttendances.AsNoTracking()
                .Where(a => a.AttendanceDate >= today && a.AttendanceDate < tomorrow).ToListAsync();
            var isHoliday = await db.SalaryHolidays.AnyAsync(h => h.HolidayDate >= today && h.HolidayDate < tomorrow);
            var employees = await db.SalaryEmployees.AsNoTracking()
                .Where(e => e.Status == "Active").OrderBy(e => e.EmployeeName).ToListAsync();

            return Ok(new
            {
                enabled,
                date,
                isHoliday,
                employees = employees.Select(e =>
                {
                    var row = rows.FirstOrDefault(r => r.EmployeeId == e.EmployeeId);
                    return new
                    {
                        employeeId = e.EmployeeId,
                        employeeName = e.EmployeeName,
                        marked = row != null,
                        isPresent = row?.IsPresent ?? false,
                        otHours = row?.OtHours ?? 0,
                    };
                })
            });
        }

        [HttpPost("bulk")]
        public async Task<IActionResult> SaveBulk([FromBody] List<SalaryAttendance> entries)
        {
            if (entries == null || entries.Count == 0)
                return BadRequest("No attendance entries received.");
            if (entries.Any(e => e.OtHours < 0 || e.OtHours > 24))
                return BadRequest("OT hours must be between 0 and 24.");

            await _repository.SaveBulkAsync(entries);
            return Ok(new { message = "Attendance saved successfully." });
        }

        // POST: api/SalaryAttendance/clear [{ employeeId, attendanceDate }] - back to "not marked" (marked by mistake)
        [HttpPost("clear")]
        public async Task<IActionResult> Clear([FromBody] List<SalaryAttendance> entries)
        {
            if (entries == null || entries.Count == 0)
                return BadRequest("No attendance entries received.");

            await _repository.DeleteAsync(entries);
            return Ok(new { message = "Attendance cleared." });
        }

        [HttpPut("{id}")]
        public async Task<IActionResult> Update(int id, [FromBody] SalaryAttendance entry)
        {
            if (entry == null || entry.AttendanceId != id)
                return BadRequest("Invalid attendance data.");

            if (!await _repository.ExistsAsync(id))
                return NotFound();

            await _repository.UpdateAsync(entry);
            return NoContent();
        }

        [HttpGet("~/api/holidays")]
        public async Task<IActionResult> GetHolidays([FromQuery] int month, [FromQuery] int year)
        {
            var holidays = await _holidayRepository.GetByMonthAsync(month, year);
            return Ok(holidays);
        }

        [HttpPost("~/api/holidays")]
        public async Task<IActionResult> AddHoliday([FromBody] SalaryHoliday holiday)
        {
            if (holiday == null)
                return BadRequest("Holiday data is required.");

            await _holidayRepository.AddAsync(holiday);
            return Ok(holiday);
        }

        [HttpDelete("~/api/holidays/{id}")]
        public async Task<IActionResult> DeleteHoliday(int id)
        {
            await _holidayRepository.DeleteAsync(id);
            return NoContent();
        }
    }
}
