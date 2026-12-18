using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;

namespace ItemApi.Models
{
    // How the basic salary is worked out (U088).
    public static class SalaryPayMethod
    {
        // the whole basic salary; only leave days over the allowed number are deducted
        public const string Fixed = "Fixed";
        // basic salary x days present / days of the month (the rule before U088)
        public const string Days = "Days";

        public static bool IsValid(string? value) => value is Fixed or Days;
    }

    public class SalaryConfig
    {
        [Key]
        [JsonPropertyName("configId")]
        public int ConfigId { get; set; }

        [JsonPropertyName("basicSalary")]
        public decimal BasicSalary { get; set; }

        [JsonPropertyName("byShop")]
        public decimal ByShop { get; set; }

        [JsonPropertyName("attendanceBonus")]
        public decimal AttendanceBonus { get; set; }

        [JsonPropertyName("otRate")]
        public decimal OtRate { get; set; }

        [JsonPropertyName("mhPay")]
        public decimal MhPay { get; set; }

        [JsonPropertyName("mhOtRate")]
        public decimal MhOtRate { get; set; }

        [JsonPropertyName("targetBonus")]
        public decimal TargetBonus { get; set; }

        [JsonPropertyName("isTargetBonusEnabled")]
        public bool IsTargetBonusEnabled { get; set; }

        // U088: "Fixed" or "Days"
        [JsonPropertyName("payMethod")]
        public string PayMethod { get; set; } = SalaryPayMethod.Fixed;

        // Fixed: leave days a month that do not reduce the basic salary
        [JsonPropertyName("allowedLeaveDays")]
        public int AllowedLeaveDays { get; set; } = 4;

        // Fixed: taken off the basic salary for each leave day over the allowed number. Null = basic / days of the month.
        [JsonPropertyName("leaveDeductionPerDay")]
        public decimal? LeaveDeductionPerDay { get; set; }

        // months before this one are always worked out by days present, so months already paid do not change
        [JsonPropertyName("fixedFrom")]
        public DateTime FixedFrom { get; set; }

        [JsonPropertyName("modifiedDate")]
        public DateTime ModifiedDate { get; set; } = DateTime.Now;
    }
}
