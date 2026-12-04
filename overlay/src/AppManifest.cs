using System.Text.Json;
using Valve.VR;

namespace UtkOverlay;

/// <summary>
/// Registers the overlay with SteamVR so that it starts together with SteamVR.
/// The manifest is written next to the exe, so it points at wherever the overlay was unpacked.
/// </summary>
internal static class AppManifest
{
    public const string AppKey = "utk.wifi.overlay";
    private static readonly string ManifestPath = Path.Combine(AppContext.BaseDirectory, "UtkOverlay.vrmanifest");

    public static int Register()
    {
        var exeName = Path.GetFileName(Environment.ProcessPath) ?? "UtkOverlay.exe";
        var manifest = new
        {
            source = "builtin",
            applications = new[]
            {
                new
                {
                    app_key = AppKey,
                    launch_type = "binary",
                    binary_path_windows = exeName,
                    is_dashboard_overlay = true,
                    strings = new Dictionary<string, object>
                    {
                        ["en_us"] = new { name = "UTK WiFi Overlay", description = "Status of VIVE Ultimate Trackers on WiFi" },
                    },
                },
            },
        };
        File.WriteAllText(ManifestPath, JsonSerializer.Serialize(manifest, new JsonSerializerOptions { WriteIndented = true }));

        return WithUtility(() =>
        {
            var error = OpenVR.Applications.AddApplicationManifest(ManifestPath, false);
            if (error != EVRApplicationError.None)
                return Fail($"AddApplicationManifest failed: {error}");
            error = OpenVR.Applications.SetApplicationAutoLaunch(AppKey, true);
            if (error != EVRApplicationError.None)
                return Fail($"SetApplicationAutoLaunch failed: {error}");
            Log.Info($"Registered {ManifestPath} with SteamVR (auto-launch on).");
            return 0;
        });
    }

    public static int Unregister()
    {
        return WithUtility(() =>
        {
            var error = OpenVR.Applications.RemoveApplicationManifest(ManifestPath);
            if (error != EVRApplicationError.None)
                return Fail($"RemoveApplicationManifest failed: {error}");
            Log.Info("Unregistered from SteamVR.");
            return 0;
        });
    }

    private static int WithUtility(Func<int> action)
    {
        var initError = EVRInitError.None;
        OpenVR.Init(ref initError, EVRApplicationType.VRApplication_Utility);
        if (initError != EVRInitError.None)
            return Fail($"Could not reach SteamVR ({initError}). Is SteamVR installed?");
        try
        {
            return action();
        }
        finally
        {
            OpenVR.Shutdown();
        }
    }

    private static int Fail(string message)
    {
        Log.Error(message);
        return 1;
    }
}
