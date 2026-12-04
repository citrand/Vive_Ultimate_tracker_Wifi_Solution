using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Headless;
using Avalonia.Platform;
using UtkOverlay.Ui;
using Valve.VR;

namespace UtkOverlay;

internal static class Program
{
    private const string OverlayKey = "utk.wifi.overlay.status";
    private const int DashboardWidth = 1024, DashboardHeight = 860;
    private const int ThumbnailSize = 256;

    // While the dashboard is open the laser must feel immediate: tick about once per headset
    // frame. Otherwise a slower tick is enough to notice the dashboard opening.
    private static readonly TimeSpan PointerTick = TimeSpan.FromMilliseconds(11);
    private static readonly TimeSpan IdleTick = TimeSpan.FromMilliseconds(50);
    // How often to read the trackers from SteamVR: often while the dashboard shows them, so the
    // panel keeps up with SteamVR's own status icons; rarely otherwise, for the log only.
    private static readonly TimeSpan StatusIntervalVisible = TimeSpan.FromMilliseconds(100);
    private static readonly TimeSpan StatusInterval = TimeSpan.FromMilliseconds(500);
    private static readonly TimeSpan ServerInterval = TimeSpan.FromSeconds(2);

    private static int Main(string[] args)
    {
        if (args.Contains("--register", StringComparer.OrdinalIgnoreCase))
            return AppManifest.Register();
        if (args.Contains("--unregister", StringComparer.OrdinalIgnoreCase))
            return AppManifest.Unregister();

        try
        {
            SetUpAvalonia();
            var snapshot = Array.FindIndex(args, a => a.Equals("--snapshot", StringComparison.OrdinalIgnoreCase));
            if (snapshot >= 0)
                return Snapshot(snapshot + 1 < args.Length ? args[snapshot + 1] : AppContext.BaseDirectory);
            return Run();
        }
        catch (Exception ex)
        {
            Log.Error(ex.ToString());
            return 1;
        }
    }

    // Avalonia draws off-screen with Skia on this thread; the main loop below runs on it too.
    private static void SetUpAvalonia() =>
        AppBuilder.Configure<App>()
            .UseSkia()
            .UseHeadless(new AvaloniaHeadlessPlatformOptions
            {
                UseHeadlessDrawing = false,
                FrameBufferFormat = PixelFormat.Rgba8888,
            })
            .SetupWithoutStarting();

    private static int Run()
    {
        var initError = EVRInitError.None;
        OpenVR.Init(ref initError, EVRApplicationType.VRApplication_Overlay);
        if (initError != EVRInitError.None)
        {
            Log.Error($"Could not start as a SteamVR overlay: {initError}");
            return 1;
        }

        try
        {
            ulong dashboard = 0, thumbnail = 0;
            var overlayError = OpenVR.Overlay.CreateDashboardOverlay(OverlayKey, "UTK Trackers", ref dashboard, ref thumbnail);
            if (overlayError != EVROverlayError.None)
            {
                Log.Error($"CreateDashboardOverlay failed: {overlayError}");
                return 1;
            }
            OpenVR.Overlay.SetOverlayWidthInMeters(dashboard, 1.5f);

            var server = new ServerClient(ServerClient.FindRoot());
            Log.Info(server.Root is null ? "Project folder not found: server buttons are off." : $"Project folder: {server.Root}");
            var model = new StatusViewModel(server);
            using var gpu = new GpuTextures();
            using var dashboardTexture = gpu.Create(DashboardWidth, DashboardHeight);

            var dashboardPanel = new OffscreenPanel(new DashboardView(), model, DashboardWidth, DashboardHeight);
            new OffscreenPanel(new ThumbnailView(), null, ThumbnailSize, ThumbnailSize).UploadRaw(thumbnail);
            dashboardPanel.EnableInput(dashboard);

            var reader = new TrackerReader();
            IReadOnlyList<TrackerStatus>? shown = null;
            var nextStatus = DateTime.MinValue;
            var nextServer = DateTime.MinValue;
            var wasVisible = false;

            // Redraw the dashboard only when something it shows changed, or the pointer moved.
            var dashboardDirty = true;
            model.PropertyChanged += (_, _) => dashboardDirty = true;
            model.Trackers.CollectionChanged += (_, _) => dashboardDirty = true;
            Log.Info("Overlay started.");

            while (!QuitRequested())
            {
                var visible = OpenVR.Overlay.IsOverlayVisible(dashboard);
                // Just opened: read now, so the panel never opens on a state half a second old.
                // Send the frame again too: when the overlay starts with SteamVR, SteamVR can drop
                // a texture set before its dashboard is ready, and an unchanged panel (no trackers
                // yet) would never send another, leaving the tab blank.
                if (visible && !wasVisible)
                {
                    nextStatus = DateTime.MinValue;
                    dashboardPanel.ForgetUploaded();
                    dashboardDirty = true;
                }
                wasVisible = visible;

                var pointed = dashboardPanel.PumpInput(dashboard);

                // Results of server calls are posted back here; run them on this thread.
                Avalonia.Threading.Dispatcher.UIThread.RunJobs();
                model.Tick();
                if (DateTime.UtcNow >= nextServer)
                {
                    nextServer = DateTime.UtcNow + ServerInterval;
                    _ = model.RefreshServerAsync();
                }

                if (DateTime.UtcNow >= nextStatus)
                {
                    nextStatus = DateTime.UtcNow + (visible ? StatusIntervalVisible : StatusInterval);
                    var trackers = reader.Read();
                    if (shown is null || !trackers.SequenceEqual(shown))
                    {
                        model.Update(trackers);
                        shown = trackers;
                        Log.Info(trackers.Count == 0 ? "No trackers."
                            : string.Join(", ", trackers.Select(t => $"{t.Serial} {t.State} {t.BatteryPercent}%{(t.Charging ? "+" : "")}")));
                    }
                }

                if (dashboardDirty || pointed)
                {
                    dashboardDirty = false;
                    dashboardPanel.Upload(dashboard, dashboardTexture);
                }

                Thread.Sleep(visible ? PointerTick : IdleTick);
            }

            Log.Info("SteamVR is quitting; overlay stopped.");
            return 0;
        }
        finally
        {
            OpenVR.Shutdown();
        }
    }

    /// <summary>Renders every panel with sample trackers to PNG files, without SteamVR.</summary>
    private static int Snapshot(string folder)
    {
        Directory.CreateDirectory(folder);
        var model = new StatusViewModel();
        model.SetServerStateForPreview(true);
        model.Update(WithIcons(
        [
            new TrackerStatus("FA0000A00001", TrackerState.Tracking, 82, false, "TrackerRole_Waist"),
            new TrackerStatus("FA0000A00002", TrackerState.Tracking, 24, false, "TrackerRole_LeftFoot"),
            new TrackerStatus("FA0000A00003", TrackerState.Lost, 61, true, "TrackerRole_RightFoot"),
            new TrackerStatus("FA0000A00004", TrackerState.Disconnected, -1, false, "TrackerRole_None"),
            new TrackerStatus("FA0000A00005", TrackerState.Tracking, 100, true, "TrackerRole_LeftElbow"),
            new TrackerStatus("FA0000A00006", TrackerState.Tracking, 9, false, "TrackerRole_RightElbow"),
            new TrackerStatus("FA0000A00007", TrackerState.Tracking, 55, false, "TrackerRole_LeftKnee"),
            new TrackerStatus("FA0000A00008", TrackerState.Tracking, 70, false, "TrackerRole_RightShoulder"),
        ]));

        new OffscreenPanel(new DashboardView(), model, DashboardWidth, DashboardHeight).SavePng(Path.Combine(folder, "dashboard.png"));

        // More than fit: the list must scroll.
        var many = new StatusViewModel();
        many.SetServerStateForPreview(true);
        many.Update(WithIcons(Enumerable.Range(1, 11).Select(i =>
            new TrackerStatus($"FA0000B{i:D5}", TrackerState.Tracking, 90 - i * 5, false, "TrackerRole_Handed")).ToList()));
        new OffscreenPanel(new DashboardView(), many, DashboardWidth, DashboardHeight).SavePng(Path.Combine(folder, "dashboard-11.png"));
        model.PowerOffAllCommand.Execute(null); // the "tap again to confirm" states
        model.Trackers[1].ToggleCommand.Execute(null); // an open card
        model.Trackers[1].PowerOffCommand.Execute(null);
        new OffscreenPanel(new DashboardView(), model, DashboardWidth, DashboardHeight).SavePng(Path.Combine(folder, "dashboard-confirm.png"));
        new OffscreenPanel(new ThumbnailView(), null, ThumbnailSize, ThumbnailSize).SavePng(Path.Combine(folder, "thumbnail.png"));

        // The server button while the server is starting.
        var starting = new StatusViewModel(new ServerClient(null));
        starting.SetServerStateForPreview(false);
        starting.Update([]);
        starting.ServerToggleCommand.Execute(null);
        new OffscreenPanel(new DashboardView(), starting, DashboardWidth, DashboardHeight).SavePng(Path.Combine(folder, "dashboard-starting.png"));

        var empty = new StatusViewModel();
        empty.SetServerStateForPreview(false);
        empty.Update([]);
        new OffscreenPanel(new DashboardView(), empty, DashboardWidth, DashboardHeight).SavePng(Path.Combine(folder, "dashboard-empty.png"));
        Log.Info($"Snapshots written to {folder}");
        return 0;
    }

    // The status icons from this repository's driver, as SteamVR would resolve them.
    private static List<TrackerStatus> WithIcons(IReadOnlyList<TrackerStatus> trackers)
    {
        var icons = Path.Combine(ServerClient.FindRoot() ?? "", "steamvr_driver", "resources", "icons");
        return trackers.Select(t => t with
        {
            IconPath = Path.Combine(icons, t.State switch
            {
                TrackerState.Tracking => "tracker_status_ready.png",
                TrackerState.Lost => "tracker_status_off.png",
                _ => "tracker_status_off.png",
            }),
        }).ToList();
    }

    private static bool QuitRequested()
    {
        var ev = new VREvent_t();
        var size = (uint)Marshal.SizeOf<VREvent_t>();
        while (OpenVR.System.PollNextEvent(ref ev, size))
        {
            if (ev.eventType == (uint)EVREventType.VREvent_Quit)
            {
                OpenVR.System.AcknowledgeQuit_Exiting();
                return true;
            }
        }
        return false;
    }
}
