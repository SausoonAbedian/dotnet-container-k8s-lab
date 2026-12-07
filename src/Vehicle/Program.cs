// A deliberately tiny service: the packaging and the cluster behaviour around it are the point.
//   /health  liveness: the process is alive and serving HTTP. Checks nothing else, on purpose.
//   /ready   readiness: warm-up finished and not shutting down. Kubernetes only routes traffic to ready pods.
//   /whoami  which user, uid, host and version this process runs as.
//   /work    a few milliseconds of CPU work; what the rollout test calls.
using System.Security.Cryptography;

var builder = WebApplication.CreateBuilder(args);
// Warm-up stands in for loading caches or opening connections: the app listens at once but is not ready yet.
var warmUp = TimeSpan.FromSeconds(builder.Configuration.GetValue("WARMUP_SECONDS", 5));
var greeting = builder.Configuration.GetValue("GREETING", "hello");
var version = builder.Configuration.GetValue("APP_VERSION", "local");
// Optional dependency, only for the probe-misconfiguration demo: an address that is unreachable makes it "down".
var dependency = builder.Configuration.GetValue<string?>("DEPENDENCY_URL", null);
var app = builder.Build();

var started = DateTime.UtcNow;
var stopping = false;
var lifetime = app.Services.GetRequiredService<IHostApplicationLifetime>();
lifetime.ApplicationStopping.Register(() =>
{
    stopping = true;   // readiness fails from now on; in-flight requests still finish (host shutdown timeout)
    app.Logger.LogInformation("SIGTERM received: not ready any more, draining in-flight requests");
});
lifetime.ApplicationStopped.Register(() => app.Logger.LogInformation("Stopped"));

bool WarmedUp() => DateTime.UtcNow - started >= warmUp;

app.MapGet("/health", () => Results.Ok("alive"));

app.MapGet("/ready", () =>
    stopping ? Results.Problem("shutting down", statusCode: 503)
    : !WarmedUp() ? Results.Problem("warming up", statusCode: 503)
    : Results.Ok("ready"));

// Wrong on purpose, used only by k8s/misconfig: a liveness probe pointed here restarts the pod whenever the
// dependency is down, although restarting this process cannot fix the dependency.
app.MapGet("/health/deep", async () =>
{
    if (dependency is null) return Results.Ok("no dependency configured");
    using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(1) };
    try { (await http.GetAsync(dependency)).EnsureSuccessStatusCode(); return Results.Ok("dependency up"); }
    catch (Exception e) { return Results.Problem($"dependency down: {e.GetType().Name}", statusCode: 503); }
});

app.MapGet("/whoami", () => new
{
    user = Environment.UserName,
    uid = File.Exists("/proc/self/status")
        ? File.ReadLines("/proc/self/status").FirstOrDefault(l => l.StartsWith("Uid:"))?.Split('\t', StringSplitOptions.RemoveEmptyEntries)[1]
        : "n/a (not Linux)",
    host = Environment.MachineName,
    version,
    greeting,
});

app.MapGet("/work", () =>
{
    if (!WarmedUp()) return Results.Problem("warming up", statusCode: 503);
    var data = new byte[64 * 1024];
    for (var i = 0; i < 20; i++) data = SHA256.HashData(data).Concat(data).Take(64 * 1024).ToArray();
    return Results.Ok(new { host = Environment.MachineName, version });
});

app.Run();
