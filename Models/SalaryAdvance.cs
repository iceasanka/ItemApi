using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;

namespace ItemApi.Models
{
    public class SalaryAdvance
    {
        [Key]
        [JsonPropertyName("advanceId")]
        public int AdvanceId { get; set; }

        [JsonPropertyName("employeeId")]
        public int EmployeeId { get; set; }

        [JsonPropertyName("advanceDate")]
        public DateTime AdvanceDate { get; set; }

        [JsonPropertyName("amount")]
        public decimal Amount { get; set; }

        [JsonPropertyName("remarks")]
        public string? Remarks { get; set; }

        // U088: an advance paid out at a till: that till and its paid out (zf_tb_CashMovement.MoveId)
        [JsonPropertyName("terminalId")]
        public int? TerminalId { get; set; }

        [JsonPropertyName("moveId")]
        public int? MoveId { get; set; }

        [JsonPropertyName("cashierId")]
        public string? CashierId { get; set; }

        [JsonPropertyName("tillCreatedAt")]
        public DateTime? TillCreatedAt { get; set; }

        // U088: the finalised pay slip that deducted it (null = none yet)
        [JsonPropertyName("payslipId")]
        public int? PayslipId { get; set; }

        [JsonPropertyName("createdDate")]
        public DateTime CreatedDate { get; set; } = DateTime.Now;
    }

    // POST api/Sync/SalaryAdvances (till db U088): advances paid out at a till
    public class SyncSalaryAdvanceBatch
    {
        public int TerminalId { get; set; }
        public List<SyncSalaryAdvance> Rows { get; set; } = new();
    }

    public class SyncSalaryAdvance
    {
        public int MoveId { get; set; }
        public int EmployeeId { get; set; }
        public decimal Amount { get; set; }
        public string? CashierId { get; set; }
        public DateTime CreatedAt { get; set; }
    }

    // the MoveIds the back office now has - the till marks only these as sent
    public class SyncSalaryAdvanceResult
    {
        public List<int> Saved { get; set; } = new();
    }

    // GET api/Sync/SalaryEmployees: the names the till's "Salary advance" list shows - nothing else of the employee
    public class SyncSalaryEmployee
    {
        public int EmployeeId { get; set; }
        public string EmployeeName { get; set; } = "";
    }
}
