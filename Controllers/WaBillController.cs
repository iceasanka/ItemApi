using ItemApi.Service;
using Microsoft.AspNetCore.Mvc;
using Serilog;

namespace ItemApi.Controllers
{
    // WhatsApp bills (U076, Service/WaBillService.cs) for the Bank transfer & cheque report.
    [Route("api/[controller]")]
    [ApiController]
    public class WaBillController : ControllerBase
    {
        private readonly WaBillService _wa;

        public WaBillController(WaBillService wa) => _wa = wa;

        public class IdsRequest
        {
            public List<int> InvoiceIds { get; set; } = new();
            // Send: true = one message a customer listing the bills with the total; false = each bill its own message
            public bool AsList { get; set; }
        }

        // POST: api/WaBill/Status { invoiceIds } → { enabled, live, schedule, time, senderReady, senderState,
        //   bills: [{ invoiceId, customerId, customerName, phone, auto, refs, lastAt, lastOk, lastError, lastMode }] }
        // enabled false = the page shows nothing new (WhatsApp bills off).
        [HttpPost("Status")]
        public async Task<IActionResult> Status([FromBody] IdsRequest r)
        {
            try
            {
                var s = await _wa.ReadSettingsAsync();
                if (!s.Enabled) return Ok(new { enabled = false });
                var sender = await WhatsAppSender.GetStatusAsync();
                var ids = (r?.InvoiceIds ?? new()).Distinct().Take(5000).ToList();
                var bills = ids.Count == 0 ? new() : await _wa.StatusAsync(ids);
                return Ok(new
                {
                    enabled = true, live = s.Live, schedule = s.Schedule, time = s.Time.ToString(@"hh\:mm"),
                    senderReady = sender.Ready, senderState = sender.State,
                    bills = bills.Select(b => new
                    {
                        b.InvoiceId, customerId = b.Customer?.CustomerId, customerName = b.Customer?.Name,
                        phone = b.Customer?.Phone, auto = b.Customer?.Auto ?? false, refs = b.Refs,
                        b.LastAt, b.LastOk, b.LastError, b.LastMode,
                    }),
                });
            }
            catch (Exception ex)
            {
                Log.Error(ex, "WhatsApp bills status");
                return StatusCode(500, new { message = "Internal Server Error", error = ex.Message });
            }
        }

        // GET: api/WaBill/Picture/T01-00000146 → the bill as the PNG picture WhatsApp gets (setting WaBill.Image) - to check
        [HttpGet("Picture/{invoiceNo}")]
        public async Task<IActionResult> Picture(string invoiceNo, [FromServices] Data.AppDbContext db, [FromServices] IConfiguration config)
        {
            try
            {
                var d = await db.GetDayBillAsync(invoiceNo.Trim().ToUpperInvariant());
                if (d == null) return NotFound(new { message = $"Bill {invoiceNo} is not on the back office." });
                return File(WaBillImage.Render(d, config["WhatsAppSender:ShopName"] ?? "", null), "image/png");
            }
            catch (Exception ex)
            {
                Log.Error(ex, "WhatsApp bill picture");
                return StatusCode(500, new { message = "Internal Server Error", error = ex.Message });
            }
        }

        // POST: api/WaBill/Send { invoiceIds, asList } → { sent, failed, skipped, notes, message }
        [HttpPost("Send")]
        public async Task<IActionResult> Send([FromBody] IdsRequest r)
        {
            if (r == null || r.InvoiceIds.Count == 0) return BadRequest(new { message = "Tick at least one bill." });
            if (r.InvoiceIds.Count > 200) return BadRequest(new { message = "At most 200 bills at a time." });
            try
            {
                var me = AuthTokenService.UserId(User);
                var res = await _wa.SendManualAsync(r.InvoiceIds, r.AsList, me > 0 ? me : null);
                var msg = $"WhatsApp: {res.Sent} bill{(res.Sent == 1 ? "" : "s")} sent"
                          + (res.Failed > 0 ? $", {res.Failed} failed" : "") + (res.Skipped > 0 ? $", {res.Skipped} skipped" : "") + ".";
                return Ok(new { res.Sent, res.Failed, res.Skipped, res.Notes, message = msg });
            }
            catch (InvalidOperationException ex)
            {
                return BadRequest(new { message = ex.Message });
            }
            catch (Exception ex)
            {
                Log.Error(ex, "WhatsApp bills send");
                return StatusCode(500, new { message = "Internal Server Error", error = ex.Message });
            }
        }
    }
}
