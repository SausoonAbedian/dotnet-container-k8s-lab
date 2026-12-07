// Load generator for rollout-test.ps1: several workers call GET /work back to back for a fixed time and count
// every failure (non-2xx status, connection error, timeout). It goes through the NodePort host mapping, so
// kube-proxy picks a pod per connection. Connections live at most 1 s, as a client with a pooled-connection
// lifetime would, so traffic keeps re-spreading over the pods and a replaced pod doesn't pin its clients.
// Usage: dotnet run -c Release -- --url http://127.0.0.1:8088/work --seconds 40 --workers 8
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

CultureInfo.DefaultThreadCurrentCulture = CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
string Arg(string name, string fallback) => args.SkipWhile(a => a != name).Skip(1).FirstOrDefault() ?? fallback;
var url = Arg("--url", "http://127.0.0.1:8088/work");
var duration = TimeSpan.FromSeconds(double.Parse(Arg("--seconds", "40")));
var workers = int.Parse(Arg("--workers", "8"));

using var http = new HttpClient(new SocketsHttpHandler
{
    PooledConnectionLifetime = TimeSpan.FromSeconds(1),
    ConnectTimeout = TimeSpan.FromSeconds(2),
}) { Timeout = TimeSpan.FromSeconds(5) };

var clock = Stopwatch.StartNew();
long ok = 0;
var failures = new ConcurrentDictionary<string, long>();
var failureSeconds = new ConcurrentDictionary<int, long>();
var versionSeen = new ConcurrentDictionary<string, (double First, double Last)>();

await Task.WhenAll(Enumerable.Range(0, workers).Select(_ => Task.Run(async () =>
{
    while (clock.Elapsed < duration)
    {
        var at = clock.Elapsed.TotalSeconds;
        string? failure = null;
        try
        {
            using var response = await http.GetAsync(url);
            if (response.IsSuccessStatusCode)
            {
                Interlocked.Increment(ref ok);
                var version = JsonDocument.Parse(await response.Content.ReadAsStringAsync()).RootElement.GetProperty("version").GetString() ?? "?";
                versionSeen.AddOrUpdate(version, (at, at), (_, v) => (Math.Min(v.First, at), Math.Max(v.Last, at)));
            }
            else failure = $"HTTP {(int)response.StatusCode}";
        }
        catch (TaskCanceledException) { failure = "timeout"; }
        catch (HttpRequestException e) { failure = $"connection: {e.HttpRequestError}"; }
        if (failure is not null)
        {
            failures.AddOrUpdate(failure, 1, (_, n) => n + 1);
            failureSeconds.AddOrUpdate((int)at, 1, (_, n) => n + 1);
            await Task.Delay(20);   // a failing client backs off a little instead of spinning
        }
    }
})));

var failed = failures.Values.Sum();
Console.WriteLine(JsonSerializer.Serialize(new
{
    seconds = Math.Round(clock.Elapsed.TotalSeconds, 1),
    workers,
    requests = ok + failed,
    ok,
    failed,
    failuresByKind = failures.OrderByDescending(f => f.Value).ToDictionary(f => f.Key, f => f.Value),
    failuresBySecond = failureSeconds.OrderBy(f => f.Key).ToDictionary(f => f.Key.ToString(), f => f.Value),
    versions = versionSeen.OrderBy(v => v.Value.First).ToDictionary(v => v.Key, v => new { firstSeen = Math.Round(v.Value.First, 1), lastSeen = Math.Round(v.Value.Last, 1) }),
}));
