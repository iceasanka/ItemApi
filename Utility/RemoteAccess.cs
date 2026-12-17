using System.Text.RegularExpressions;
using ItemApi.Models;
using Microsoft.AspNetCore.StaticFiles;
using Microsoft.Extensions.FileProviders;

namespace ItemApi.Utility
{
    // Visitors through the Cloudflare tunnel of Settings > Remote access (Service/RemoteAccessService.cs, U084,
    // Docs/StockSystem.md §6.40). A request from the shop network is not changed by anything here.
    //   - the back office web pages come from ItemApi itself (RemoteAccess:WebFolder = the built web app, the folder with
    //     index.html), so the pages and the API are on the one tunnel address (the web app uses its own address on https);
    //   - the API always needs a signed-in Admin / Back office user - also while Auth:Enforce is false - except signing in;
    //   - the tills' routes (api/Sync, except the back office's Tills & Z Reports ones) and making the first admin never
    //     work from outside.
    public static class RemoteAccess
    {
        // Cloudflare puts these on every request through the tunnel; a browser on the shop network does not send them
        // (one that does only gets the stricter rules of a visitor from outside).
        public static bool IsRemote(HttpRequest r) => r.Headers.ContainsKey("Cf-Ray") || r.Headers.ContainsKey("Cf-Connecting-Ip");

        private static bool IsApi(PathString p) => p.StartsWithSegments("/api") || p.StartsWithSegments("/hubs");

        // open without signing in: the sign-in page
        private static readonly (string Method, PathString Path)[] Open =
        {
            ("GET", "/api/Auth/Status"), ("POST", "/api/Auth/Login"), ("GET", "/api/SalesDoc/Settings/Logo"),
        };

        // never from outside, signed in or not
        private static readonly PathString[] Closed = { "/api/Sync", "/api/Auth/Setup" };

        // ... except the back office's own routes under api/Sync (the Tills & Z Reports pages; other pages read the till
        // list): from outside for a signed-in user, like the rest of the API. Only these - a till's route is never listed
        // (POST api/Sync/ZReport without a till and Z number is the till sending its Z).
        private static readonly Regex BackOfficeSync = new(
            @"^(GET /api/Sync/Terminals|POST /api/Sync/Terminal|GET /api/Sync/ZReport/\d+/\d+"
            + @"|POST /api/Sync/ZReport/\d+/\d+/Reconcile|POST /api/Sync/ZReports/Search)/?\z",
            RegexOptions.IgnoreCase);

        // RemoteAccess:WebFolder when it has the built web app (index.html), else null
        public static string? WebFolder(IConfiguration config)
        {
            var f = config["RemoteAccess:WebFolder"]?.Trim();
            try { return !string.IsNullOrEmpty(f) && File.Exists(Path.Combine(f, "index.html")) ? f : null; }
            catch (ArgumentException) { return null; }
        }

        // Before the request log and the routes: a visitor from outside is on https (Cloudflare), and gets the web pages
        // for every address that is not the API.
        public static void UseRemoteAccessPages(this WebApplication app)
        {
            app.Use((c, next) =>
            {
                // cloudflared reaches ItemApi on http; the visitor is on https - no redirect to an https port of the server
                if (IsRemote(c.Request)) c.Request.Scheme = "https";
                return next(c);
            });
            app.MapWhen(c => IsRemote(c.Request) && !IsApi(c.Request.Path), b => b.Run(c => ServePageAsync(c, app.Configuration)));
        }

        // After UseAuthentication (it needs the user), before UseAuthorization.
        public static void UseRemoteAccessGuard(this WebApplication app)
        {
            app.Use(async (c, next) =>
            {
                if (!IsRemote(c.Request))
                {
                    await next(c);
                    return;
                }
                var path = c.Request.Path;
                if (Closed.Any(p => path.StartsWithSegments(p)) && !BackOfficeSync.IsMatch($"{c.Request.Method} {path.Value}"))
                {
                    c.Response.StatusCode = StatusCodes.Status403Forbidden;
                    await c.Response.WriteAsJsonAsync(new { message = "Not available from outside the shop." });
                    return;
                }
                if (Open.Any(o => string.Equals(o.Method, c.Request.Method, StringComparison.OrdinalIgnoreCase)
                                  && path.Equals(o.Path, StringComparison.OrdinalIgnoreCase))
                    || (c.User.Identity?.IsAuthenticated == true
                        && (c.User.IsInRole(UserRoles.AdminName) || c.User.IsInRole(UserRoles.BackOfficeName))))
                {
                    await next(c);
                    return;
                }
                c.Response.StatusCode = c.User.Identity?.IsAuthenticated == true ? StatusCodes.Status403Forbidden : StatusCodes.Status401Unauthorized;
                await c.Response.WriteAsJsonAsync(new { message = "Sign in with a back office user." });
            });
        }

        private static readonly FileExtensionContentTypeProvider Types = new();

        // only the files a built web app has (not web.config, a .rar left in the folder, ...)
        private static readonly HashSet<string> WebFiles = new(StringComparer.OrdinalIgnoreCase)
        {
            ".html", ".js", ".mjs", ".css", ".map", ".json", ".webmanifest", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".ico",
            ".webp", ".avif", ".woff", ".woff2", ".ttf", ".otf", ".txt", ".mp3", ".wav",
        };

        private static readonly object FilesLock = new();
        private static PhysicalFileProvider? _files;

        private static PhysicalFileProvider Files(string folder)
        {
            lock (FilesLock)
            {
                if (_files == null || !string.Equals(_files.Root.TrimEnd('\\', '/'), Path.GetFullPath(folder).TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase))
                {
                    _files?.Dispose();
                    _files = new PhysicalFileProvider(Path.GetFullPath(folder));
                }
                return _files;
            }
        }

        private static async Task ServePageAsync(HttpContext c, IConfiguration config)
        {
            var folder = WebFolder(config);
            if (folder == null)
            {
                c.Response.StatusCode = StatusCodes.Status404NotFound;
                c.Response.ContentType = "text/plain; charset=utf-8";
                await c.Response.WriteAsync("The back office pages are not set up for remote access: set RemoteAccess:WebFolder in "
                                            + "ItemApi's appsettings.json to the folder of the web app (the one with index.html).");
                return;
            }
            if (!HttpMethods.IsGet(c.Request.Method) && !HttpMethods.IsHead(c.Request.Method))
            {
                c.Response.StatusCode = StatusCodes.Status405MethodNotAllowed;
                return;
            }
            var path = c.Request.Path.Value ?? "/";
            var files = Files(folder);
            IFileInfo file;
            var page = false;
            if (Path.HasExtension(path))
            {
                file = WebFiles.Contains(Path.GetExtension(path)) ? files.GetFileInfo(path) : new NotFoundFileInfo(path);
                if (!file.Exists || file.IsDirectory)
                {
                    c.Response.StatusCode = StatusCodes.Status404NotFound;
                    return;
                }
            }
            else
            {
                // every page of the web app is index.html (the app picks the page from the address)
                file = files.GetFileInfo("/index.html");
                page = true;
            }
            c.Response.ContentType = Types.TryGetContentType(file.Name, out var type) ? type : "application/octet-stream";
            c.Response.ContentLength = file.Length;
            c.Response.Headers.CacheControl = page || file.Name.Equals("index.html", StringComparison.OrdinalIgnoreCase) ? "no-cache"
                : path.StartsWith("/assets/", StringComparison.OrdinalIgnoreCase) ? "public, max-age=31536000, immutable"
                : "public, max-age=3600";
            c.Response.Headers.XContentTypeOptions = "nosniff";
            c.Response.Headers.XFrameOptions = "DENY";
            if (HttpMethods.IsHead(c.Request.Method)) return;
            await c.Response.SendFileAsync(file, c.RequestAborted);
        }
    }
}
