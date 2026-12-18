using ItemApi.Interface;
using ItemApi.Models;
using ItemApi.Service;
using Microsoft.AspNetCore.Mvc;

namespace ItemApi.Controllers
{
    [ApiController]
    [Route("api/[controller]")]
    public class SalaryEmployeesController : ControllerBase
    {
        private readonly ISalaryEmployeeRepository _repository;

        public SalaryEmployeesController(ISalaryEmployeeRepository repository)
        {
            _repository = repository;
        }

        [HttpGet]
        public async Task<IActionResult> GetAll()
        {
            var employees = await _repository.GetAllActiveAsync();
            return Ok(employees);
        }

        [HttpGet("all")]
        public async Task<IActionResult> GetAllIncludingInactive()
        {
            var employees = await _repository.GetAllAsync();
            return Ok(employees);
        }

        [HttpGet("{id}")]
        public async Task<IActionResult> GetById(int id)
        {
            var employee = await _repository.GetByIdAsync(id);
            if (employee == null)
                return NotFound();

            return Ok(employee);
        }

        // trims the text fields (empty = null) and checks phone and leave rule; returns what is wrong, or null
        private static string? Clean(SalaryEmployee e)
        {
            static string? N(string? v) => string.IsNullOrWhiteSpace(v) ? null : v.Trim();
            e.EmployeeName = e.EmployeeName.Trim();
            e.Phone = N(e.Phone);
            e.BankName = N(e.BankName);
            e.BankBranch = N(e.BankBranch);
            e.BankAccountNo = N(e.BankAccountNo);
            e.BankAccountName = N(e.BankAccountName);
            e.PayMethodOverride = N(e.PayMethodOverride);

            if (e.Phone != null && (e.Phone.Length > 20 || WaZSlipService.Normalize(e.Phone) == null))
                return $"'{e.Phone}' is not a phone number. Type it like 077 123 4567.";
            if (e.BankName?.Length > 100 || e.BankBranch?.Length > 100 || e.BankAccountName?.Length > 150)
                return "The bank name, branch or account name is too long.";
            if (e.BankAccountNo?.Length > 30)
                return "The account number is too long (max 30).";
            if (e.PayMethodOverride != null && !SalaryPayMethod.IsValid(e.PayMethodOverride))
                return "Choose how the basic salary is worked out.";
            if (e.AllowedLeaveDaysOverride is < 0 or > 31)
                return "Allowed leave days must be between 0 and 31.";
            if (e.LeaveDeductionOverride < 0)
                return "The deduction per leave day cannot be below 0.";
            return null;
        }

        [HttpPost]
        public async Task<IActionResult> Create([FromBody] SalaryEmployee employee)
        {
            if (employee == null || string.IsNullOrWhiteSpace(employee.EmployeeName))
                return BadRequest("Employee name is required.");

            if (Clean(employee) is { } problem)
                return BadRequest(new { message = problem });

            await _repository.AddAsync(employee);
            return CreatedAtAction(nameof(GetById), new { id = employee.EmployeeId }, employee);
        }

        [HttpPut("{id}")]
        public async Task<IActionResult> Update(int id, [FromBody] SalaryEmployee employee)
        {
            if (employee == null || employee.EmployeeId != id)
                return BadRequest("Invalid employee data.");

            if (!await _repository.ExistsAsync(id))
                return NotFound();

            if (string.IsNullOrWhiteSpace(employee.EmployeeName))
                return BadRequest("Employee name is required.");
            if (Clean(employee) is { } problem)
                return BadRequest(new { message = problem });

            await _repository.UpdateAsync(employee);
            return NoContent();
        }

        // Soft delete: matches the design doc ("deactivate"), not a physical row delete,
        // since attendance/advance/payslip rows reference this employee.
        [HttpDelete("{id}")]
        public async Task<IActionResult> Deactivate(int id)
        {
            var existing = await _repository.GetByIdAsync(id);
            if (existing == null)
                return NotFound();

            await _repository.DeactivateAsync(id);
            return NoContent();
        }
    }
}
