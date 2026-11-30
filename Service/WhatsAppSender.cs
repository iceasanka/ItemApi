using System.Net.Http.Json;

namespace ItemApi.Service
{
    // Sends WhatsApp messages through the local WhatsApp sender (WhatsAppSender/server.js, WhatsApp Web with the
    // shop's own number - no Business API). The sender must be running on the same PC.
    //   await WhatsAppSender.SendTextAsync("0771234567", "Thank you!");
    //   await WhatsAppSender.SendFileAsync("0771234567", "Bill-1234.pdf", pdfBytes, caption: "Your bill");
    public static class WhatsAppSender
    {
        public static string BaseUrl { get; set; } = "http://localhost:3005";

        private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(60) };

        public record Result(bool Ok, string? To, string? Error);
        public record Status(bool Ready, string? State, string? Me);

        public static async Task<Status> GetStatusAsync(CancellationToken ct = default)
        {
            try
            {
                return await Http.GetFromJsonAsync<Status>($"{BaseUrl}/status", ct)
                       ?? new Status(false, "no answer", null);
            }
            catch (Exception ex)
            {
                return new Status(false, "sender not running: " + ex.Message, null);
            }
        }

        public static Task<Result> SendTextAsync(string phone, string message, CancellationToken ct = default) =>
            PostAsync("/send", new { phone, message }, ct);

        public static Task<Result> SendFileAsync(string phone, string fileName, byte[] content,
            string mimetype = "application/pdf", string? caption = null, CancellationToken ct = default) =>
            PostAsync("/send-file", new { phone, fileName, base64 = Convert.ToBase64String(content), mimetype, caption }, ct);

        public static Task<Result> SendTextToGroupAsync(string groupId, string message, CancellationToken ct = default) =>
            PostAsync("/send", new { group = groupId, message }, ct);

        // A file / picture to a group (its id from GetGroupsAsync). Its own field: a phone number never becomes a group.
        public static Task<Result> SendFileToGroupAsync(string groupId, string fileName, byte[] content,
            string mimetype = "application/pdf", string? caption = null, CancellationToken ct = default) =>
            PostAsync("/send-file", new { group = groupId, fileName, base64 = Convert.ToBase64String(content), mimetype, caption }, ct);

        public record Group(string Id, string Name, bool CanSend, string? Note);
        public record GroupList(bool Ok, List<Group>? Groups, string? Error);

        // the groups the shop's number is in (Error set = not read)
        public static async Task<GroupList> GetGroupsAsync(CancellationToken ct = default)
        {
            try
            {
                using var resp = await Http.GetAsync(BaseUrl + "/groups", ct);
                if (resp.StatusCode == System.Net.HttpStatusCode.NotFound)
                    return new GroupList(false, null, "The WhatsApp sender is an older version - update server.js and restart it.");
                return await resp.Content.ReadFromJsonAsync<GroupList>(cancellationToken: ct)
                       ?? new GroupList(false, null, $"HTTP {(int)resp.StatusCode}");
            }
            catch (Exception ex)
            {
                return new GroupList(false, null, "WhatsApp sender not reachable: " + ex.Message);
            }
        }

        private static async Task<Result> PostAsync(string path, object body, CancellationToken ct)
        {
            try
            {
                using var resp = await Http.PostAsJsonAsync(BaseUrl + path, body, ct);
                var r = await resp.Content.ReadFromJsonAsync<Result>(cancellationToken: ct);
                return r ?? new Result(false, null, $"HTTP {(int)resp.StatusCode}");
            }
            catch (Exception ex)
            {
                return new Result(false, null, "WhatsApp sender not reachable: " + ex.Message);
            }
        }
    }
}
