using ItemApi.Data;
using ItemApi.Interface;
using ItemApi.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;

namespace ItemApi.Controllers
{
    [ApiController]
    [Route("api/[controller]")]
    public class SalaryAdvancesController : ControllerBase
    {
        private readonly ISalaryAdvanceRepository _repository;

        public SalaryAdvancesController(ISalaryAdvanceRepository repository)
        {
            _repository = repository;
        }

        [HttpGet]
        public async Task<IActionResult> Get([FromQuery(Name = "emp")] int? employeeId, [FromQuery] int month, [FromQuery] int year)
        {
            var advances = await _repository.GetByEmployeeAndMonthAsync(employeeId, month, year);
            return Ok(advances);
        }

        [HttpPost]
        public async Task<IActionResult> Create([FromBody] SalaryAdvance advance)
        {
            if (advance == null || advance.Amount <= 0)
                return BadRequest("A valid advance amount is required.");

            // the till and pay slip fields are only set by the till upload and by finalising
            advance.AdvanceId = 0;
            advance.TerminalId = advance.MoveId = advance.PayslipId = null;
            advance.CashierId = null;
            advance.TillCreatedAt = null;
            advance.CreatedDate = DateTime.Now;

            await _repository.AddAsync(advance);
            return Ok(advance);
        }

        [HttpDelete("{id}")]
        public async Task<IActionResult> Delete(int id, [FromServices] AppDbContext db)
        {
            if (await db.SalaryAdvances.AsNoTracking().AnyAsync(a => a.AdvanceId == id && a.PayslipId != null))
                return BadRequest(new { message = "This advance is on a finalised pay slip. Reopen that pay slip first." });

            await _repository.DeleteAsync(id);
            return NoContent();
        }
    }
}
