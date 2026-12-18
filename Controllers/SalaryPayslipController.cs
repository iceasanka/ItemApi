using ItemApi.Common;
using ItemApi.Interface;
using ItemApi.Models;
using ItemApi.Service;
using ItemApi.Data;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using Serilog;

namespace ItemApi.Controllers
{
    // Salary > Pay slip: work out, finalise, print on the thermal (bill) printer, send on WhatsApp (U088).
    [ApiController]
    [Route("api/[controller]")]
    public class SalaryPayslipController : ControllerBase
    {
        private readonly ISalaryCalculationService _calculationService;
        private readonly ISalaryPayslipRepository _payslipRepository;
        private readonly AppDbContext _db;
        private readonly IConfiguration _config;

        public SalaryPayslipController(
            ISalaryCalculationService calculationService,
            ISalaryPayslipRepository payslipRepository,
            AppDbContext db,
            IConfiguration config)
        {
            _calculationService = calculationService;
            _payslipRepository = payslipRepository;
            _db = db;
            _config = config;
        }

        public const string AdminPhoneKey = "Salary.AdminPhone";

        private string Shop => _config["WhatsAppSender:ShopName"] ?? "";

        // Computes payslips for every active employee for the month and persists them (Draft). Final ones are not changed.
        [HttpGet]
        public async Task<IActionResult> GetMonth([FromQuery] int month, [FromQuery] int year)
        {
            if (!ValidMonth(month, year))
                return BadRequest(new { message = "Month must be between 1 and 12." });

            var payslips = await _calculationService.CalculateAndSaveMonthAsync(month, year);
            return Ok(payslips);
        }

        [HttpGet("{employeeId:int}")]
        public async Task<IActionResult> GetForEmployee(int employeeId, [FromQuery] int month, [FromQuery] int year)
        {
            var payslip = await _payslipRepository.GetByEmployeeAndMonthAsync(employeeId, month, year);
            if (payslip == null)
                return NotFound();

            return Ok(payslip);
        }

        // POST: api/SalaryPayslip/finalize { month, year, employeeIds? } - the figures are fixed, ready to pay and send
        [HttpPost("finalize")]
        public async Task<IActionResult> FinalizeMonth([FromBody] SalaryPayslipRequest request)
        {
            if (request == null || !ValidMonth(request.Month, request.Year))
                return BadRequest(new { message = "Choose the month." });
            if (new DateTime(request.Year, request.Month, 1) > DateTime.Today)
                return BadRequest(new { message = "This month has not started yet." });

            var count = await _calculationService.FinalizeAsync(request.Month, request.Year, request.EmployeeIds, User.CurrentUserId());
            Log.Information("Salary {Month}/{Year}: {Count} pay slips finalised by user {User}",
                request.Month, request.Year, count, User.CurrentUserId());
            return Ok(new { count, message = count == 0 ? "Nothing to finalise." : $"{count} pay slip(s) finalised." });
        }

        // POST: api/SalaryPayslip/reopen { month, year, employeeIds? } - back to draft, worked out again
        [HttpPost("reopen")]
        public async Task<IActionResult> Reopen([FromBody] SalaryPayslipRequest request)
        {
            if (request == null || !ValidMonth(request.Month, request.Year))
                return BadRequest(new { message = "Choose the month." });

            var count = await _calculationService.ReopenAsync(request.Month, request.Year, request.EmployeeIds);
            Log.Information("Salary {Month}/{Year}: {Count} pay slips reopened by user {User}",
                request.Month, request.Year, count, User.CurrentUserId());
            return Ok(new { count, message = count == 0 ? "No final pay slip to reopen." : $"{count} pay slip(s) reopened." });
        }

        // POST: api/SalaryPayslip/print { month, year, employeeIds } - 80 mm slips on the bill printer (Settings > Printers)
        [HttpPost("print")]
        public async Task<IActionResult> PrintThermal([FromBody] SalaryPayslipRequest request, [FromServices] PrinterConfig printers)
        {
            if (request == null || !ValidMonth(request.Month, request.Year))
                return BadRequest(new { message = "Choose the month." });
            var slips = await PickAsync(request);
            if (slips.Count == 0)
                return BadRequest(new { message = "No pay slip to print." });

            try
            {
                var p = await printers.GetAsync();
                var target = p.NeedBill();
                foreach (var slip in slips)
                    await SalaryPayslipDocs.Slip(slip, Shop, p.BillChars)
                        .PrintAsync(target, $"Payslip {slip.EmployeeName}", p.BillEscPos);
                return Ok(new { message = $"{slips.Count} pay slip(s) sent to the bill printer." });
            }
            catch (InvalidOperationException ex)
            {
                return BadRequest(new { message = ex.Message });
            }
            catch (Exception ex)
            {
                Log.Error(ex, "Pay slips not printed");
                return StatusCode(500, new { message = $"Not printed: {ex.Message}" });
            }
        }

        // POST: api/SalaryPayslip/send-admin { month, year } - one PDF to the salary admin: the bank transfer list and
        // every final pay slip of the month (Settings > Salary > Salary admin WhatsApp number)
        [HttpPost("send-admin")]
        public async Task<IActionResult> SendToAdmin([FromBody] SalaryPayslipRequest request)
        {
            if (request == null || !ValidMonth(request.Month, request.Year))
                return BadRequest(new { message = "Choose the month." });

            var setting = (await _db.GetSettingsAsync()).FirstOrDefault(s => s.SettingKey == AdminPhoneKey);
            var phone = WaZSlipService.Normalize(setting?.EffectiveValue);
            if (phone == null)
                return BadRequest(new { message = "Set the salary admin WhatsApp number first (Settings > Salary)." });

            var all = await _calculationService.ReadAsync(request.Month, request.Year);
            var slips = all.Where(s => s.Status == SalaryCalculationService.Final).ToList();
            var drafts = all.Count - slips.Count;
            if (slips.Count == 0)
                return BadRequest(new { message = "Finalise the month first." });
            if (drafts > 0)
                return BadRequest(new { message = $"{drafts} pay slip(s) are not finalised yet - finalise the whole month before sending it to the salary admin." });
            if (await SenderProblem() is { } problem)
                return BadRequest(new { message = problem });

            var month = SalaryPayslipDocs.MonthName(request.Month, request.Year);
            var toPay = slips.Where(s => s.NetSalary > 0).ToList();
            var noBank = toPay.Where(s => !SalaryPayslipDocs.HasBank(s)).Select(s => s.EmployeeName).ToList();
            var caption = $"Salary {month}: {toPay.Count} employee(s), total Rs {toPay.Sum(s => s.NetSalary):#,##0.00}"
                + (noBank.Count > 0 ? $"\nNo bank details: {string.Join(", ", noBank)}" : "");

            var pdf = SalaryPayslipDocs.Pdf(slips, Shop, bankList: true);
            var result = await WhatsAppSender.SendFileAsync(phone, $"Salary-{request.Year}-{request.Month:00}.pdf", pdf, caption: caption);
            if (!result.Ok)
                return BadRequest(new { message = $"Not sent: {result.Error}" });

            await MarkSentAsync(slips, p => p.AdminSentAt = DateTime.Now);
            Log.Information("Salary {Month}/{Year}: {Count} pay slips sent to the salary admin by user {User}",
                request.Month, request.Year, slips.Count, User.CurrentUserId());
            return Ok(new { message = $"Sent to the salary admin ({slips.Count} pay slips)." });
        }

        // POST: api/SalaryPayslip/send { month, year, employeeIds? } - each employee gets their own final pay slip
        [HttpPost("send")]
        public async Task<IActionResult> SendToEmployees([FromBody] SalaryPayslipRequest request)
        {
            if (request == null || !ValidMonth(request.Month, request.Year))
                return BadRequest(new { message = "Choose the month." });

            var slips = (await PickAsync(request)).Where(s => s.Status == SalaryCalculationService.Final).ToList();
            if (slips.Count == 0)
                return BadRequest(new { message = "Finalise the pay slip first." });
            if (await SenderProblem() is { } problem)
                return BadRequest(new { message = problem });

            var month = SalaryPayslipDocs.MonthName(request.Month, request.Year);
            var sent = new List<SalaryPayslip>();
            var notSent = new List<string>();
            foreach (var slip in slips)
            {
                var phone = WaZSlipService.Normalize(slip.Phone);
                if (phone == null)
                {
                    notSent.Add($"{slip.EmployeeName}: no phone number");
                    continue;
                }
                var pdf = SalaryPayslipDocs.Pdf(new List<SalaryPayslip> { slip }, Shop, bankList: false);
                var result = await WhatsAppSender.SendFileAsync(phone, $"Payslip-{request.Year}-{request.Month:00}.pdf", pdf,
                    caption: $"{(Shop.Length > 0 ? Shop + " - " : "")}Pay slip {month}");
                if (result.Ok)
                {
                    sent.Add(slip);
                    // kept at once: a later failure must not lead to this one being sent twice
                    await MarkSentAsync(new[] { slip }, p => p.EmployeeSentAt = DateTime.Now);
                }
                else
                    notSent.Add($"{slip.EmployeeName}: {result.Error}");
            }

            Log.Information("Salary {Month}/{Year}: pay slips sent to {Sent} employee(s), {NotSent} not sent, user {User}",
                request.Month, request.Year, sent.Count, notSent.Count, User.CurrentUserId());
            return Ok(new { sent = sent.Count, notSent, message = $"{sent.Count} pay slip(s) sent." });
        }

        private static bool ValidMonth(int month, int year) => month is >= 1 and <= 12 && year is >= 2000 and <= 2100;

        // the saved pay slips of the month, only those asked for
        private async Task<List<SalaryPayslip>> PickAsync(SalaryPayslipRequest request)
        {
            var all = await _calculationService.ReadAsync(request.Month, request.Year);
            return request.EmployeeIds is { Count: > 0 } ids ? all.Where(s => ids.Contains(s.EmployeeId)).ToList() : all;
        }

        private static async Task<string?> SenderProblem()
        {
            var status = await WhatsAppSender.GetStatusAsync();
            return status.Ready ? null : $"WhatsApp is not ready ({status.State}). Check the WhatsApp sender on the server.";
        }

        private async Task MarkSentAsync(IEnumerable<SalaryPayslip> slips, Action<SalaryPayslip> mark)
        {
            var ids = slips.Select(s => s.PayslipId).ToList();
            var month = slips.First().PayMonth;
            var year = slips.First().PayYear;
            var rows = (await _db.SalaryPayslips.Where(p => p.PayMonth == month && p.PayYear == year).ToListAsync())
                .Where(p => ids.Contains(p.PayslipId)).ToList();
            rows.ForEach(mark);
            await _db.SaveChangesAsync();
        }
    }
}
