namespace ItemApi.Models
{
    // POST api/Sync/ZSlips (U078): the slips of one till day end, as printed. BatchKey = this day end (a resend is skipped).
    public class WaZSlipBatch
    {
        public Guid BatchKey { get; set; }
        public int TerminalId { get; set; }
        public string? TerminalCode { get; set; }
        public int ZNo { get; set; }
        public DateTime? ClosedAt { get; set; }
        public List<WaZSlip> Slips { get; set; } = new();
    }

    public class WaZSlip
    {
        public string Title { get; set; } = "";
        // characters a line of the till's paper
        public int Width { get; set; }
        public List<WaZSlipLine> Lines { get; set; } = new();
    }

    public class WaZSlipLine
    {
        // empty = a blank line on the slip
        public string? Text { get; set; }
        // 0 left, 1 centre, 2 right
        public int Align { get; set; }
        public bool Bold { get; set; }
        public bool Tall { get; set; }
        public bool Wide { get; set; }
    }
}
