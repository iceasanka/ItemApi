using System.Diagnostics;
using System.Globalization;
using System.Management;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.RegularExpressions;
using ItemApi.Utility;
using Microsoft.Data.SqlClient;
using Serilog;

namespace ItemApi.Service
{
    // Remote access (U084, Settings > Remote access, Docs/StockSystem.md §6.40): the back office from outside the shop
    // through a free Cloudflare quick tunnel (cloudflared, no Cloudflare account): https://<words>.trycloudflare.com ->
    // this ItemApi (RemoteAccess:LocalUrl). The link changes whenever the tunnel starts again (server restart, cloudflared
    // stopped, New link), so each new link goes to the WhatsApp number on Settings (Remote.Phone) through the local
    // WhatsApp sender - as soon as the sender is ready, which after a server start takes a minute or two.
    //   - Remote.Enabled off (the default) = no tunnel; one running is stopped. Nothing else changes.
    //   - cloudflared runs on its own: after an ItemApi restart (IIS recycle) it is found again on its metrics port
    //     (RemoteAccess:MetricsPort) and keeps its link; a link is sent once (logs/remote-access.json).
    //   - Cloudflare refuses a quick tunnel now and then (HTTP 429 "busy"): tried again after 1, 2, 5, 10, then every 15 min.
    //   - Visitors through the tunnel: Utility/RemoteAccess.cs (the web pages from RemoteAccess:WebFolder, sign-in always,
    //     no till routes).
    public class RemoteAccessService : BackgroundService
    {
        public const string KeyPrefix = "Remote.", EnabledKey = "Remote.Enabled", PhoneKey = "Remote.Phone";

        private static readonly TimeSpan StartWait = TimeSpan.FromSeconds(60), LostWait = TimeSpan.FromMinutes(10);
        private static readonly int[] RetryMinutes = { 1, 2, 5, 10, 15 };
        private static readonly Regex HostOk = new(@"^[a-z0-9-]{3,100}\.trycloudflare\.com\z", RegexOptions.CultureInvariant);
        private static readonly Regex LogPrefix = new(@"^\S+Z\s+[A-Z]{3}\s+", RegexOptions.CultureInvariant);
        private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(3) };

        private readonly IConfiguration _config;
        private readonly string _stateFile;
        private readonly SemaphoreSlim _wake = new(0, 1), _work = new(1, 1);
        private readonly object _lock = new();
        private readonly Queue<string> _output = new();   // the last lines cloudflared wrote

        private Process? _proc;          // the cloudflared this ItemApi started (one from before a restart: found by StopOurs)
        private DateTime _startedAt, _nextStartAt;
        private int _fails;
        private bool _checkStop = true;  // look for a cloudflared to stop once when off (after a start / switched off)
        private string? _url, _error;
        private DateTime? _urlSince, _errorAt, _lostSince;
        private bool _ready;
        private Sent? _sent;

        // the link sent last, kept over a restart: a tunnel found running again is not sent again
        public record Sent(string Url, string To, DateTime At);

        public RemoteAccessService(IConfiguration config, IHostEnvironment env)
        {
            _config = config;
            _stateFile = Path.Combine(env.ContentRootPath, "logs", "remote-access.json");
            try
            {
                if (File.Exists(_stateFile)) _sent = JsonSerializer.Deserialize<Sent>(File.ReadAllText(_stateFile));
            }
            catch (Exception ex) { Log.Warning("Remote access: {File} not read: {Error}", _stateFile, ex.Message); }
        }

        private int MetricsPort => _config.GetValue("RemoteAccess:MetricsPort", 20260);
        private string Metrics => $"http://127.0.0.1:{MetricsPort}";
        public string LocalUrl => (_config["RemoteAccess:LocalUrl"] is { Length: > 0 } u ? u.Trim() : "http://localhost:5000").TrimEnd('/');

        // RemoteAccess:Cloudflared, else where its installer puts it, else on the PATH. null = not found.
        public string? CloudflaredPath()
        {
            var set = _config["RemoteAccess:Cloudflared"]?.Trim();
            if (!string.IsNullOrEmpty(set)) return File.Exists(set) ? set : null;
            var list = new[] { "ProgramFiles(x86)", "ProgramFiles", "ProgramW6432" }
                .Select(Environment.GetEnvironmentVariable).Where(d => !string.IsNullOrEmpty(d))
                .Select(d => Path.Combine(d!, "cloudflared", "cloudflared.exe")).ToList();
            foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                try { list.Add(Path.Combine(dir, "cloudflared.exe")); } catch (ArgumentException) { /* a bad PATH entry */ }
            return list.FirstOrDefault(File.Exists);
        }

        public void Wake()
        {
            try { _wake.Release(); } catch (SemaphoreFullException) { /* already asked */ }
        }

        // a look every 30 seconds (every 3 while a tunnel starts), and at once after a setting changed
        protected override async Task ExecuteAsync(CancellationToken stoppingToken)
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(15), stoppingToken);   // let the server settle after a start
                while (!stoppingToken.IsCancellationRequested)
                {
                    await _work.WaitAsync(stoppingToken);
                    try { await CheckAsync(false, stoppingToken); }
                    catch (Exception ex) when (!stoppingToken.IsCancellationRequested)
                    {
                        if (SetError("Not checked: " + ex.Message)) Log.Warning(ex, "Remote access: check failed");
                    }
                    finally { _work.Release(); }
                    bool starting;
                    lock (_lock) starting = _proc != null && _url == null && !HasExited(_proc);
                    await _wake.WaitAsync(TimeSpan.FromSeconds(starting ? 3 : 30), stoppingToken);
                }
            }
            catch (Exception) when (stoppingToken.IsCancellationRequested) { /* stopping: the tunnel keeps running */ }
        }

        // One look: start / stop the tunnel, send the link. send = Send now on the page (also a link sent before).
        // Returns why nothing was sent (null = sent, or nothing to do).
        private async Task<string?> CheckAsync(bool send, CancellationToken ct)
        {
            var (enabled, phone) = await SettingsAsync(ct);
            if (!enabled)
            {
                bool look;
                lock (_lock)
                {
                    look = _checkStop || _proc != null;
                    _checkStop = false;
                    _url = null; _urlSince = null; _ready = false; _lostSince = null; _fails = 0; _nextStartAt = default; _error = null;
                }
                if (look && StopOurs() > 0) Log.Information("Remote access is off: the tunnel was stopped");
                return "Remote access is off.";
            }
            lock (_lock) _checkStop = true;

            var host = await HostAsync(ct);
            if (host == null)
            {
                Process? p;
                lock (_lock) { p = _proc; _url = null; _urlSince = null; _ready = false; _lostSince = null; }
                if (p != null && !HasExited(p))
                {
                    if (DateTime.Now - _startedAt < StartWait) return "The tunnel is starting - the link comes in a minute.";
                    Failed("cloudflared gave no link in a minute. " + (Problem() ?? ""));
                    StopOurs();
                    return "The tunnel did not start - it is tried again.";
                }
                if (p != null)
                {
                    int? code = null;
                    try { code = p.ExitCode; } catch (InvalidOperationException) { /* not ours to read */ }
                    Failed(Problem() ?? $"cloudflared stopped (exit code {code?.ToString(CultureInfo.InvariantCulture) ?? "?"}).");
                    lock (_lock) _proc = null;
                    p.Dispose();
                }
                if (DateTime.Now < _nextStartAt) return $"The tunnel is tried again at {_nextStartAt:HH:mm}.";
                var exe = CloudflaredPath();
                if (exe == null)
                {
                    SetError(@"cloudflared.exe not found - install Cloudflare's cloudflared on the server, or set RemoteAccess:Cloudflared in appsettings.json.");
                    return "cloudflared.exe not found.";
                }
                StopOurs();   // one from before that does not answer
                Start(exe);
                return "The tunnel is starting - the link comes in a minute.";
            }

            var url = "https://" + host;
            var ready = await ReadyAsync(ct);
            DateTime? lost;
            lock (_lock)
            {
                if (_url != url)
                {
                    _url = url;
                    _urlSince = DateTime.Now;
                    Log.Information("Remote access: the link is {Url}", url);
                }
                _ready = ready;
                _fails = 0;
                _nextStartAt = default;
                if (ready) _lostSince = null;
                else _lostSince ??= DateTime.Now;
                lost = _lostSince;
            }
            if (!ready)
            {
                if (DateTime.Now - lost > LostWait)
                {
                    SetError("The tunnel had no connection to Cloudflare for 10 minutes - a new one was started.");
                    Log.Warning("Remote access: {Url} not connected for 10 minutes - starting a new tunnel", url);
                    StopOurs();
                    lock (_lock) { _url = null; _urlSince = null; _lostSince = null; }
                    Wake();
                }
                return "The tunnel is not connected to Cloudflare (no internet?).";
            }
            if (_error != null && !_error.StartsWith("WhatsApp", StringComparison.Ordinal)) SetError(null);   // it works again

            if (phone == null) return send ? "Type the WhatsApp number first." : null;
            if (!send && _sent is { } s && s.Url == url && s.To == phone) return null;
            var sender = await WhatsAppSender.GetStatusAsync(ct);
            if (!sender.Ready) return $"The WhatsApp sender on the server is not ready ({sender.State}) - the link goes when it is.";
            var res = await WhatsAppSender.SendTextAsync(phone, Message(url), ct);
            if (!res.Ok)
            {
                if (SetError("WhatsApp: " + (res.Error ?? "not sent")))
                    Log.Warning("Remote access: link not sent to {Phone}: {Error}", phone, res.Error);
                return "Link not sent: " + (res.Error ?? "not sent");
            }
            lock (_lock) _sent = new Sent(url, phone, DateTime.Now);
            if (_error?.StartsWith("WhatsApp", StringComparison.Ordinal) == true) SetError(null);
            SaveState();
            Log.Information("Remote access: link {Url} sent to {Phone}", url, phone);
            return null;
        }

        private string Message(string url)
        {
            var shop = _config["WhatsAppSender:ShopName"]?.Trim();
            return $"*{(string.IsNullOrEmpty(shop) ? "Back office" : shop + " - back office")}*\n"
                   + $"Open it from outside the shop:\n{url}\n\n"
                   + $"New link {DateTime.Now.ToString("dd/MM/yyyy HH:mm", CultureInfo.InvariantCulture)}. "
                   + "A link sent before no longer works. Sign in with your back office user.";
        }

        private async Task<(bool Enabled, string? Phone)> SettingsAsync(CancellationToken ct)
        {
            var v = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            await using var con = new SqlConnection(_config.GetConnectionString("DefaultConnection"));
            await con.OpenAsync(ct);
            await using var cmd = new SqlCommand(
                "SELECT SettingKey, ISNULL(Value, DefaultValue) FROM dbo.z_tb_Setting WHERE SettingKey LIKE 'Remote.%'", con);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) v[r.GetString(0)] = r.IsDBNull(1) ? "" : r.GetString(1);
            // no row (no U084) = off
            return (v.GetValueOrDefault(EnabledKey) == "1", WaZSlipService.Normalize(v.GetValueOrDefault(PhoneKey)));
        }

        // ---- cloudflared ------------------------------------------------------------------------------------------------

        // the trycloudflare.com host name of the running tunnel (cloudflared's metrics: GET /quicktunnel), null = none
        private async Task<string?> HostAsync(CancellationToken ct)
        {
            try
            {
                var j = await Http.GetFromJsonAsync<JsonElement>($"{Metrics}/quicktunnel", ct);
                var h = j.ValueKind == JsonValueKind.Object && j.TryGetProperty("hostname", out var x) && x.ValueKind == JsonValueKind.String
                    ? x.GetString()!.Trim().ToLowerInvariant() : null;
                return h != null && HostOk.IsMatch(h) ? h : null;
            }
            catch (Exception) when (!ct.IsCancellationRequested) { return null; }
        }

        // connected to Cloudflare (GET /ready 200)
        private async Task<bool> ReadyAsync(CancellationToken ct)
        {
            try
            {
                using var r = await Http.GetAsync($"{Metrics}/ready", ct);
                return r.IsSuccessStatusCode;
            }
            catch (Exception) when (!ct.IsCancellationRequested) { return false; }
        }

        private void Start(string exe)
        {
            var local = LocalUrl;
            // IIS answers the site's own host name: the Host of the local address, not ....trycloudflare.com
            var hostHeader = Uri.TryCreate(local, UriKind.Absolute, out var u) ? u.Authority : "localhost";
            var psi = new ProcessStartInfo(exe)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                WorkingDirectory = Path.GetDirectoryName(exe) ?? "",
            };
            foreach (var a in new[] { "tunnel", "--no-autoupdate", "--metrics", $"127.0.0.1:{MetricsPort}",
                         "--http-host-header", hostHeader, "--url", local })
                psi.ArgumentList.Add(a);
            var p = new Process { StartInfo = psi };
            p.OutputDataReceived += (_, e) => Keep(e.Data);
            p.ErrorDataReceived += (_, e) => Keep(e.Data);
            lock (_lock) _output.Clear();
            p.Start();
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            lock (_lock) { _proc = p; _startedAt = DateTime.Now; }
            Log.Information("Remote access: cloudflared started (pid {Pid}) for {Local}", p.Id, local);
        }

        private void Keep(string? line)
        {
            if (string.IsNullOrWhiteSpace(line)) return;
            lock (_lock)
            {
                _output.Enqueue(line.Trim());
                while (_output.Count > 40) _output.Dequeue();
            }
        }

        // why cloudflared did not start, from what it wrote; null = nothing
        private string? Problem()
        {
            string[] lines;
            lock (_lock) lines = _output.ToArray();
            var bad = lines.LastOrDefault(l => l.Contains(" ERR ", StringComparison.Ordinal)
                                               || l.StartsWith("failed", StringComparison.OrdinalIgnoreCase)
                                               || l.Contains("error", StringComparison.OrdinalIgnoreCase));
            if (bad == null) return null;
            // api.trycloudflare.com answered 429 "busy" with no tunnel
            if (bad.Contains("invalid UUID length: 0", StringComparison.Ordinal) || bad.Contains("429", StringComparison.Ordinal))
                return "Cloudflare is busy (free quick tunnels are refused now and then).";
            bad = LogPrefix.Replace(bad, "");
            return bad.Length > 300 ? bad[..300] : bad;
        }

        private void Failed(string why)
        {
            int wait;
            lock (_lock)
            {
                _fails++;
                wait = RetryMinutes[Math.Min(_fails, RetryMinutes.Length) - 1];
                _nextStartAt = DateTime.Now.AddMinutes(wait);
            }
            SetError(why.Trim());
            Log.Warning("Remote access: tunnel not started ({Why}) - tried again in {Wait} min", why.Trim(), wait);
        }

        // Stops the cloudflared of this ItemApi: the one started here, and one started before a restart (found by its
        // metrics port in its command line). Another cloudflared on the server (its own service) is not touched.
        private int StopOurs()
        {
            var ids = new HashSet<int>();
            Process? mine;
            lock (_lock) { mine = _proc; _proc = null; }
            if (mine != null && !HasExited(mine)) ids.Add(mine.Id);
            if (OperatingSystem.IsWindows())
            {
                try
                {
                    using var q = new ManagementObjectSearcher("SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name = 'cloudflared.exe'");
                    using var found = q.Get();
                    foreach (var o in found.Cast<ManagementObject>())
                        using (o)
                            if (o["CommandLine"] is string cmd && cmd.Contains(" tunnel ", StringComparison.OrdinalIgnoreCase)
                                && cmd.Contains($"127.0.0.1:{MetricsPort}", StringComparison.Ordinal))
                                ids.Add(Convert.ToInt32(o["ProcessId"], CultureInfo.InvariantCulture));
                }
                catch (Exception ex) { Log.Warning("Remote access: cloudflared processes not listed: {Error}", ex.Message); }
            }
            var n = 0;
            foreach (var id in ids)
            {
                try
                {
                    using var p = Process.GetProcessById(id);
                    p.Kill();
                    p.WaitForExit(5000);
                    n++;
                }
                catch (ArgumentException) { /* gone already */ }
                catch (Exception ex) { Log.Warning("Remote access: cloudflared {Pid} not stopped: {Error}", id, ex.Message); }
            }
            mine?.Dispose();
            return n;
        }

        private static bool HasExited(Process p)
        {
            try { return p.HasExited; }
            catch (InvalidOperationException) { return true; }
        }

        // true = a new error (to log it once, not every 30 seconds)
        private bool SetError(string? error)
        {
            lock (_lock)
            {
                if (_error == error) return false;
                _error = error;
                _errorAt = error == null ? null : DateTime.Now;
                return error != null;
            }
        }

        private void SaveState()
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_stateFile)!);
                File.WriteAllText(_stateFile, JsonSerializer.Serialize(_sent));
            }
            catch (Exception ex) { Log.Warning("Remote access: {File} not written: {Error}", _stateFile, ex.Message); }
        }

        // ---- Settings > Remote access -----------------------------------------------------------------------------------

        public async Task<object> StatusAsync(CancellationToken ct)
        {
            var (enabled, phone) = await SettingsAsync(ct);
            var exe = CloudflaredPath();
            var sender = await WhatsAppSender.GetStatusAsync(ct);
            lock (_lock)
            {
                var starting = enabled && _url == null && _proc != null && !HasExited(_proc);
                return new
                {
                    enabled, phone, cloudflared = exe, localUrl = LocalUrl,
                    webFolder = _config["RemoteAccess:WebFolder"] ?? "", webPages = RemoteAccess.WebFolder(_config) != null,
                    starting, ready = enabled && _ready, url = enabled ? _url : null, urlSince = enabled ? _urlSince : null,
                    sentUrl = _sent?.Url, sentTo = _sent?.To, sentAt = _sent?.At,
                    error = enabled ? _error : null, errorAt = enabled ? _errorAt : null,
                    nextTryAt = enabled && _nextStartAt > DateTime.Now ? _nextStartAt : (DateTime?)null,
                    senderReady = sender.Ready, senderState = sender.State,
                };
            }
        }

        // Send now: the link of the running tunnel to the number on Settings (also when it went before).
        // null = sent, else why not.
        public async Task<string?> SendNowAsync(CancellationToken ct)
        {
            await _work.WaitAsync(ct);
            try { return await CheckAsync(true, ct); }
            finally { _work.Release(); }
        }

        // New link: the tunnel is started again (a new address); the new link goes to WhatsApp. false = remote access is off.
        public async Task<bool> NewLinkAsync(CancellationToken ct)
        {
            await _work.WaitAsync(ct);
            try
            {
                if (!(await SettingsAsync(ct)).Enabled) return false;
                StopOurs();
                lock (_lock)
                {
                    _url = null; _urlSince = null; _ready = false; _lostSince = null; _fails = 0; _nextStartAt = default; _error = null;
                }
                Log.Information("Remote access: new link asked on Settings");
            }
            finally { _work.Release(); }
            Wake();
            return true;
        }
    }
}
