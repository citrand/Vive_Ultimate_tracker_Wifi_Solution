using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Windows.Input;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

namespace UtkOverlay.Ui;

/// <summary>One row of the tracker list, with the buttons on that row.</summary>
public sealed partial class TrackerItem : INotifyPropertyChanged
{
    private const int WarnAtPercent = 30;
    private const int BadAtPercent = 15;

    private bool _powerOffArmed;

    internal TrackerItem(TrackerStatus status)
    {
        RawSerial = status.Serial;
        Serial = string.IsNullOrEmpty(status.Serial) ? "(no serial)" : status.Serial;
        HasRole = HasAssignedRole(status.Role);
        RoleText = HasRole ? RoleName(status.Role) : "No role";
        IsTracking = status.State == TrackerState.Tracking;
        IsLost = status.State == TrackerState.Lost;
        IsDisconnected = status.State == TrackerState.Disconnected;
        StateText = status.State switch
        {
            TrackerState.Tracking => "Tracking",
            TrackerState.Lost => "Lost",
            _ => "Disconnected",
        };
        HasBattery = status.BatteryPercent >= 0;
        BatteryPercent = Math.Max(status.BatteryPercent, 0);
        Charging = HasBattery && status.Charging;
        BatteryText = HasBattery ? $"{BatteryPercent}%" : "";
        BatteryBad = HasBattery && BatteryPercent <= BadAtPercent;
        BatteryWarn = HasBattery && !BatteryBad && BatteryPercent <= WarnAtPercent;
        BatteryGlyph = BatteryIcon(BatteryPercent, Charging);
        Icon = TrackerIcons.Get(status.IconPath, status.State);
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    /// <summary>The serial as SteamVR and the server know it; "" if the tracker has none.</summary>
    public string RawSerial { get; }
    public string Serial { get; }
    public string RoleText { get; }
    public bool HasRole { get; }
    public string StateText { get; }
    public bool IsTracking { get; }
    public bool IsLost { get; }
    public bool IsDisconnected { get; }
    public bool HasBattery { get; }
    public int BatteryPercent { get; }
    public bool Charging { get; }
    public string BatteryText { get; }
    public string BatteryGlyph { get; }

    /// <summary>SteamVR's status icon for the tracker; null if it has none (the view draws a glyph).</summary>
    public Bitmap? Icon { get; }
    public bool HasIcon => Icon is not null;
    public bool BatteryWarn { get; }
    public bool BatteryBad { get; }
    public bool NeedsAttention => !IsTracking || BatteryWarn || BatteryBad;

    public ICommand IdentifyCommand { get; internal set; } = null!;
    public ICommand PowerOffCommand { get; internal set; } = null!;

    /// <summary>Power off was tapped once; the next tap sends it.</summary>
    public bool PowerOffArmed
    {
        get => _powerOffArmed;
        internal set
        {
            if (_powerOffArmed == value)
                return;
            _powerOffArmed = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PowerOffArmed)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PowerOffText)));
        }
    }

    public string PowerOffText => PowerOffArmed ? "Confirm" : "Power off";

    public ICommand ToggleCommand { get; internal set; } = null!;

    /// <summary>The row is open, showing its actions. One row at a time.</summary>
    public bool IsExpanded
    {
        get => _isExpanded;
        internal set
        {
            if (_isExpanded == value)
                return;
            _isExpanded = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsExpanded)));
        }
    }

    private bool _isExpanded;

    private static bool HasAssignedRole(string role) =>
        role.Length > 0 && role != "TrackerRole_None";

    // "TrackerRole_LeftFoot" -> "Left foot"; "Handed" is SteamVR's "Held in hand".
    private static string RoleName(string role)
    {
        var name = role.StartsWith("TrackerRole_", StringComparison.Ordinal) ? role["TrackerRole_".Length..] : role;
        if (name == "Handed")
            return "Held in hand";
        var words = WordBoundary().Replace(name, " ").ToLowerInvariant();
        return char.ToUpperInvariant(words[0]) + words[1..];
    }

    // Segoe Fluent Icons' battery glyphs, as Windows Settings shows them: Battery0..9 are
    // U+E850..E859 and Battery10 is U+E83F; the charging ones are U+E85A..E862, U+E83E, U+EA93.
    private static string BatteryIcon(int percent, bool charging)
    {
        var step = Math.Clamp((percent + 5) / 10, 0, 10);
        int code = charging
            ? step switch { 10 => 0xEA93, 9 => 0xE83E, _ => 0xE85A + step }
            : step == 10 ? 0xE83F : 0xE850 + step;
        return char.ConvertFromUtf32(code);
    }

    [GeneratedRegex("(?<=[a-z])(?=[A-Z])")]
    private static partial Regex WordBoundary();
}

/// <summary>
/// What the dashboard shows, and what its buttons do. Views bind to it.
/// Touch it only on the UI thread: background work posts its results back with Dispatcher.
/// </summary>
public sealed class StatusViewModel : INotifyPropertyChanged
{
    private static readonly TimeSpan MessageTime = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan ConfirmTime = TimeSpan.FromSeconds(3);

    private readonly ServerClient? _server;
    private string _summary = "No trackers";
    private bool _isEmpty = true;
    private bool? _serverRunning;
    private bool _serverBusy;
    private bool _powerOffAllArmed;
    private bool _stopArmed;
    private DateTime _stopArmedUntil;
    private DateTime _powerOffAllArmedUntil;
    private string _armedSerial = "";
    private string _expandedSerial = "";
    private DateTime _armedUntil;
    private string _message = "";
    private DateTime _messageUntil;

    public StatusViewModel() : this(null) { }

    internal StatusViewModel(ServerClient? server)
    {
        _server = server;
        ServerToggleCommand = new Command(ToggleServer, () => !ServerBusy && ServerRunning is not null);
        PowerOffAllCommand = new Command(PowerOffAll, CanCommandAll);
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<TrackerItem> Trackers { get; } = new();

    public string Summary { get => _summary; private set { if (Set(ref _summary, value)) Raise(nameof(HeaderText)); } }
    public bool IsEmpty { get => _isEmpty; private set => Set(ref _isEmpty, value); }

    /// <summary>The line under the title: the last action's result for a few seconds, else the summary.</summary>
    public string HeaderText => Message.Length > 0 ? Message : Summary;
    public bool HasMessage => Message.Length > 0;

    /// <summary>null until the first check.</summary>
    public bool? ServerRunning
    {
        get => _serverRunning;
        private set
        {
            if (Set(ref _serverRunning, value))
                RaiseServer();
        }
    }

    public bool ServerBusy
    {
        get => _serverBusy;
        private set
        {
            if (Set(ref _serverBusy, value))
                RaiseServer();
        }
    }

    public bool IsServerUp => ServerRunning == true;
    public string ServerText => ServerBusy ? (ServerRunning == true ? "Stopping…" : "Starting… this takes a few seconds")
        : ServerRunning switch { true => "Running", false => "Stopped", _ => "Checking…" };
    public string ServerButtonText => ServerBusy
        ? (ServerRunning == true ? "Stopping…" : "Starting…")
        : ServerRunning == true ? (StopArmed ? "Confirm" : "Stop server") : "Start server";
    public string EmptyText => ServerBusy ? "Waiting for the server…"
        : ServerRunning == false ? "Start the server to connect trackers."
        : "No trackers yet. Power on a tracker.";

    public bool PowerOffAllArmed
    {
        get => _powerOffAllArmed;
        private set
        {
            if (Set(ref _powerOffAllArmed, value))
                Raise(nameof(PowerOffAllText));
        }
    }

    // Says "trackers": beside "Stop server", "Power off all" read as turning the server off.
    public string PowerOffAllText => PowerOffAllArmed ? "Confirm" : "Power off trackers";

    /// <summary>Stop was tapped once; the next tap stops the server (every tracker drops).</summary>
    public bool StopArmed
    {
        get => _stopArmed;
        private set
        {
            if (Set(ref _stopArmed, value))
                Raise(nameof(ServerButtonText));
        }
    }

    public string Message
    {
        get => _message;
        private set
        {
            if (Set(ref _message, value))
            {
                Raise(nameof(HeaderText));
                Raise(nameof(HasMessage));
            }
        }
    }

    public ICommand ServerToggleCommand { get; }
    public ICommand PowerOffAllCommand { get; }

    private bool CanCommandAll() => ServerRunning == true && !ServerBusy && !IsEmpty;

    private bool CanCommand(TrackerItem item) =>
        ServerRunning == true && !ServerBusy && item is { RawSerial.Length: > 0, IsDisconnected: false };

    internal void Update(IReadOnlyList<TrackerStatus> trackers)
    {
        Trackers.Clear();
        foreach (var tracker in trackers)
        {
            var item = new TrackerItem(tracker)
            {
                PowerOffArmed = tracker.Serial == _armedSerial,
                IsExpanded = tracker.Serial == _expandedSerial,
            };
            item.ToggleCommand = new Command(() => Toggle(item), () => true);
            item.IdentifyCommand = new Command(() => Send(item.RawSerial, "identify", $"Identify sent to {item.RoleText}"),
                () => CanCommand(item));
            item.PowerOffCommand = new Command(() => PowerOff(item), () => CanCommand(item));
            Trackers.Add(item);
        }

        var tracking = Trackers.Count(t => t.IsTracking);
        Summary = Trackers.Count == 0 ? "No trackers" : $"{tracking} of {Trackers.Count} tracking";
        IsEmpty = Trackers.Count == 0;
        RefreshCommands();
    }

    /// <summary>Called every tick: expires the confirm steps and old messages.</summary>
    internal void Tick()
    {
        var now = DateTime.UtcNow;
        if (StopArmed && now > _stopArmedUntil)
            StopArmed = false;
        if (PowerOffAllArmed && now > _powerOffAllArmedUntil)
            PowerOffAllArmed = false;
        if (_armedSerial.Length > 0 && now > _armedUntil)
            Disarm();
        if (Message.Length > 0 && now > _messageUntil)
            Message = "";
    }

    /// <summary>Asks the server whether it is up; the answer lands on the UI thread.</summary>
    internal async Task RefreshServerAsync()
    {
        if (_server is null || ServerBusy)
            return;
        var running = await _server.IsRunningAsync();
        Dispatcher.UIThread.Post(() =>
        {
            if (!ServerBusy)
                ServerRunning = running;
        });
    }

    /// <summary>For the design snapshots: pretend the server is in this state.</summary>
    internal void SetServerStateForPreview(bool running) => ServerRunning = running;

    private void ToggleServer()
    {
        if (_server is null || ServerRunning is null)
            return;
        var stopping = ServerRunning == true;
        // Stopping drops every tracker mid-session, so it takes two taps; starting takes one.
        if (stopping && !StopArmed)
        {
            StopArmed = true;
            _stopArmedUntil = DateTime.UtcNow + ConfirmTime;
            return;
        }
        StopArmed = false;
        // Starting takes a few seconds; say so at once, or the button looks dead.
        ServerBusy = true;
        Run(async () =>
        {
            var reply = stopping ? await _server.StopAsync() : await _server.StartAsync();
            // The server takes a moment to go down after /stop answers.
            if (stopping && reply.Ok)
                await Task.Delay(1500);
            var running = await _server.IsRunningAsync();
            return (reply, running);
        }, result =>
        {
            ServerBusy = false;
            ServerRunning = result.running;
            ShowMessage(result.reply.Ok
                ? (stopping ? "Server stopped" : "Server started")
                : $"{(stopping ? "Stop" : "Start")} failed: {result.reply.Error}");
        });
    }

    // One tap would power off a tracker mid-session, so it takes two, like Power off all.
    private void PowerOff(TrackerItem item)
    {
        if (!item.PowerOffArmed)
        {
            Disarm();
            _armedSerial = item.RawSerial;
            _armedUntil = DateTime.UtcNow + ConfirmTime;
            item.PowerOffArmed = true;
            return;
        }
        Disarm();
        Send(item.RawSerial, "power-off", $"Power off sent to {item.RoleText}");
    }

    // Opening a row closes the others, so the list stays short.
    private void Toggle(TrackerItem item)
    {
        var open = !item.IsExpanded;
        foreach (var other in Trackers)
            other.IsExpanded = false;
        item.IsExpanded = open;
        _expandedSerial = open ? item.RawSerial : "";
        if (!open && item.PowerOffArmed)
            Disarm();
    }

    private void Disarm()
    {
        _armedSerial = "";
        foreach (var item in Trackers)
            item.PowerOffArmed = false;
    }

    private void PowerOffAll()
    {
        if (!PowerOffAllArmed)
        {
            PowerOffAllArmed = true;
            _powerOffAllArmedUntil = DateTime.UtcNow + ConfirmTime;
            return;
        }
        PowerOffAllArmed = false;
        Send("all", "power-off", "Power off sent to all trackers");
    }

    private void Send(string target, string command, string done)
    {
        if (_server is null)
            return;
        Run(() => _server.TrackerCommandAsync(target, command),
            reply => ShowMessage(reply.Ok ? done : $"Failed: {Describe(reply.Error)}"));
    }

    private void Run<T>(Func<Task<T>> work, Action<T> done)
    {
        Task.Run(async () =>
        {
            try
            {
                var result = await work();
                Dispatcher.UIThread.Post(() => done(result));
            }
            catch (Exception ex)
            {
                Log.Error(ex.ToString());
                Dispatcher.UIThread.Post(() =>
                {
                    ServerBusy = false;
                    ShowMessage($"Failed: {ex.Message}");
                });
            }
        });
    }

    private void ShowMessage(string text)
    {
        Message = text;
        _messageUntil = DateTime.UtcNow + MessageTime;
        Log.Info(text);
    }

    private static string Describe(string error) => error switch
    {
        "unknown_serial" => "the server does not know this tracker yet",
        "no_connected_target" => "no tracker connected",
        "server not running" => "the server is not running",
        _ => error,
    };

    private void RaiseServer()
    {
        Raise(nameof(IsServerUp));
        Raise(nameof(ServerText));
        Raise(nameof(ServerButtonText));
        Raise(nameof(EmptyText));
        RefreshCommands();
    }

    private void RefreshCommands()
    {
        foreach (var command in new[] { ServerToggleCommand, PowerOffAllCommand })
            ((Command?)command)?.RaiseCanExecuteChanged();
        foreach (var item in Trackers)
        {
            ((Command)item.IdentifyCommand).RaiseCanExecuteChanged();
            ((Command)item.PowerOffCommand).RaiseCanExecuteChanged();
        }
    }

    private void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    private bool Set<T>(ref T field, T value, [CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
            return false;
        field = value;
        Raise(name!);
        return true;
    }
}

internal sealed class Command(Action execute, Func<bool> canExecute) : ICommand
{
    public event EventHandler? CanExecuteChanged;
    public bool CanExecute(object? parameter) => canExecute();
    public void Execute(object? parameter) => execute();
    public void RaiseCanExecuteChanged() => CanExecuteChanged?.Invoke(this, EventArgs.Empty);
}
