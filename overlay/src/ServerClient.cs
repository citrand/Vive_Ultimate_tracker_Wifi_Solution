using System.Diagnostics;
using System.Net.Http.Headers;
using System.Text.Json;

namespace UtkOverlay;

internal sealed record ServerReply(bool Ok, string Error, IReadOnlyList<string> Sent);

/// <summary>
/// Talks to the keepalive server through the HTTP API it already offers (the one the desktop
/// GUI uses), and starts it through the app's own script. Safe to call from any thread.
/// </summary>
internal sealed class ServerClient
{
    private const string AppScript = @"app\UTK-WiFiOnly-App.ps1";

    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(2) };

    public ServerClient(string? root) => Root = root;

    /// <summary>The project folder (holding app\ and configs\), or null if not found.</summary>
    public string? Root { get; }

    /// <summary>
    /// The overlay sits inside the project folder (overlay\ or overlay\publish\ in a checkout):
    /// walk up from the exe until the app script turns up.
    /// </summary>
    public static string? FindRoot()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            if (File.Exists(Path.Combine(dir.FullName, AppScript)))
                return dir.FullName;
        }
        return null;
    }

    public async Task<bool> IsRunningAsync()
    {
        try
        {
            return (await SendAsync(HttpMethod.Get, "/status")).Ok;
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or IOException or JsonException)
        {
            return false;
        }
    }

    /// <summary>"identify" or "power-off", for a serial or "all".</summary>
    public Task<ServerReply> TrackerCommandAsync(string target, string command) =>
        SendAsync(HttpMethod.Post, $"/trackers/{Uri.EscapeDataString(target)}/{command}");

    public Task<ServerReply> StopAsync() => SendAsync(HttpMethod.Post, "/stop");

    /// <summary>Runs the app's StartService action, which returns once the server is up.</summary>
    public async Task<ServerReply> StartAsync()
    {
        if (Root is null)
            return new ServerReply(false, "project folder not found", []);

        var info = new ProcessStartInfo("powershell.exe")
        {
            CreateNoWindow = true,
            UseShellExecute = false,
            WorkingDirectory = Root,
        };
        foreach (var arg in new[]
                 {
                     "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
                     "-File", Path.Combine(Root, AppScript), "-Action", "StartService", "-StopViveTrackerServer",
                 })
        {
            info.ArgumentList.Add(arg);
        }

        using var process = Process.Start(info);
        if (process is null)
            return new ServerReply(false, "could not run PowerShell", []);
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        try
        {
            await process.WaitForExitAsync(timeout.Token);
        }
        catch (OperationCanceledException)
        {
            return new ServerReply(false, "start timed out", []);
        }
        return process.ExitCode == 0
            ? new ServerReply(true, "", [])
            : new ServerReply(false, $"start failed (exit {process.ExitCode}); see logs\\app", []);
    }

    private async Task<ServerReply> SendAsync(HttpMethod method, string path)
    {
        var (url, key) = ReadEndpoint();
        if (url is null)
            return new ServerReply(false, "server not running", []);

        using var request = new HttpRequestMessage(method, url.TrimEnd('/') + path);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        if (method == HttpMethod.Post)
            request.Content = new StringContent("");

        using var response = await _http.SendAsync(request);
        using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        var root = json.RootElement;
        var ok = root.TryGetProperty("ok", out var okValue) && okValue.ValueKind == JsonValueKind.True;
        var error = root.TryGetProperty("error", out var errorValue) ? errorValue.ToString() : "";
        var sent = root.TryGetProperty("sent", out var sentValue) && sentValue.ValueKind == JsonValueKind.Array
            ? sentValue.EnumerateArray().Select(e => e.ToString()).ToList()
            : [];
        return new ServerReply(ok, error, sent);
    }

    // The running server publishes its API address and key file in configs\server.runtime.json.
    private (string? Url, string Key) ReadEndpoint()
    {
        if (Root is null)
            return (null, "");
        var runtimeFile = Path.Combine(Root, "configs", "server.runtime.json");
        if (!File.Exists(runtimeFile))
            return (null, "");

        using var runtime = JsonDocument.Parse(File.ReadAllText(runtimeFile));
        var root = runtime.RootElement;
        var url = root.TryGetProperty("http_api_url", out var urlValue) ? urlValue.GetString() : null;
        if (string.IsNullOrEmpty(url))
            return (null, "");

        var key = "";
        if (root.TryGetProperty("http_api_key_file", out var keyFile) && File.Exists(keyFile.GetString()))
            key = File.ReadAllText(keyFile.GetString()!).Trim();
        return (url, key);
    }
}
