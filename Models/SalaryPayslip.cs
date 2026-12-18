using System.ComponentModel.DataAnnotations;
using System.ComponentModel.DataAnnotations.Schema;
using System.Text.Json.Serialization;

namespace ItemApi.Models
{
    public class SalaryPayslip
    {
        [Key]
        [JsonPropertyName("payslipId")]
        public int PayslipId { get; set; }

        [JsonPropertyName("employeeId")]
        public int EmployeeId { get; set; }

        [JsonPropertyName("employeeName")]
        [NotMapped]
        public string? EmployeeName { get; set; }

        [JsonPropertyName("payMonth")]
        public int PayMonth { get; set; }

        [JsonPropertyName("payYear")]
        public int PayYear { get; set; }

        [JsonPropertyName("totalDaysInMonth")]
        public int TotalDaysInMonth { get; set; }

        [JsonPropertyName("daysPresent")]
        public int DaysPresent { get; set; }

        [JsonPropertyName("basicEarned")]
        public decimal BasicEarned { get; set; }

        // U088: "Fixed" (basic - leave deduction) or "Days" (basic by days present)
        [JsonPropertyName("payMethod")]
        public string PayMethod { get; set; } = SalaryPayMethod.Days;

        [JsonPropertyName("leaveDays")]
        public int LeaveDays { get; set; }

        [JsonPropertyName("allowedLeaveDays")]
        public int AllowedLeaveDays { get; set; }

        [JsonPropertyName("extraLeaveDays")]
        public int ExtraLeaveDays { get; set; }

        // days with no attendance at all (counted as leave under "Fixed")
        [JsonPropertyName("unmarkedDays")]
        public int UnmarkedDays { get; set; }

        [JsonPropertyName("leaveDeductionRate")]
        public decimal LeaveDeductionRate { get; set; }

        [JsonPropertyName("leaveDeduction")]
        public decimal LeaveDeduction { get; set; }

        [JsonPropertyName("otHours")]
        public decimal OtHours { get; set; }

        [JsonPropertyName("otAmount")]
        public decimal OtAmount { get; set; }

        [JsonPropertyName("byShop")]
        public decimal ByShop { get; set; }

        [JsonPropertyName("attendanceBonus")]
        public decimal AttendanceBonus { get; set; }

        [JsonPropertyName("mhCount")]
        public int MhCount { get; set; }

        [JsonPropertyName("mhAmount")]
        public decimal MhAmount { get; set; }

        [JsonPropertyName("mhOtHours")]
        public decimal MhOtHours { get; set; }

        [JsonPropertyName("mhOtAmount")]
        public decimal MhOtAmount { get; set; }

        [JsonPropertyName("targetBonus")]
        public decimal TargetBonus { get; set; }

        [JsonPropertyName("advanceDeduction")]
        public decimal AdvanceDeduction { get; set; }

        [JsonPropertyName("netSalary")]
        public decimal NetSalary { get; set; }

        /// <summary>
        /// "Draft" or "Final". A final pay slip is not worked out again.
        /// </summary>
        [JsonPropertyName("status")]
        public string Status { get; set; } = "Draft";

        [JsonPropertyName("generatedDate")]
        public DateTime GeneratedDate { get; set; } = DateTime.Now;

        [JsonPropertyName("finalizedAt")]
        public DateTime? FinalizedAt { get; set; }

        [JsonPropertyName("finalizedBy")]
        public int? FinalizedBy { get; set; }

        [JsonPropertyName("adminSentAt")]
        public DateTime? AdminSentAt { get; set; }

        [JsonPropertyName("employeeSentAt")]
        public DateTime? EmployeeSentAt { get; set; }

        // ---- from the employee, filled in when read (not kept with the pay slip) ----

        [NotMapped, JsonPropertyName("phone")]
        public string? Phone { get; set; }

        [NotMapped, JsonPropertyName("bankName")]
        public string? BankName { get; set; }

        [NotMapped, JsonPropertyName("bankBranch")]
        public string? BankBranch { get; set; }

        [NotMapped, JsonPropertyName("bankAccountNo")]
        public string? BankAccountNo { get; set; }

        [NotMapped, JsonPropertyName("bankAccountName")]
        public string? BankAccountName { get; set; }

        // advances of this month recorded after it was finalised: not on it, taken off the next pay slip
        [NotMapped, JsonPropertyName("lateAdvance")]
        public decimal LateAdvance { get; set; }
    }

    // POST api/SalaryPayslip/finalize | reopen | print | send | send-admin. EmployeeIds empty / null = everyone.
    public class SalaryPayslipRequest
    {
        public int Month { get; set; }
        public int Year { get; set; }
        public List<int>? EmployeeIds { get; set; }
    }
}
