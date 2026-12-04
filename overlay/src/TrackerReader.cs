using System.Text;
using Valve.VR;

namespace UtkOverlay;

internal enum TrackerState
{
    Tracking,
    Lost,
    Disconnected,
}

/// <param name="Role">SteamVR's tracker role, as "Manage Trackers" stores it (e.g. "TrackerRole_Waist"); "" if never set.</param>
/// <param name="IconPath">The status icon SteamVR shows for this tracker in this state, as a file path; "" if none.</param>
internal sealed record TrackerStatus(string Serial, TrackerState State, int BatteryPercent, bool Charging, string Role = "", string IconPath = "");

/// <summary>
/// Reads the trackers that the UTK WiFi SteamVR driver has added, straight from SteamVR.
/// </summary>
internal sealed class TrackerReader
{
    // Set by steamvr_driver/src/tracker_device_driver.cpp on every tracker it adds.
    private const string DriverTrackingSystem = "utk_wifi_tracker";

    private readonly TrackedDevicePose_t[] _poses = new TrackedDevicePose_t[OpenVR.k_unMaxTrackedDeviceCount];
    private readonly StringBuilder _buffer = new(256);

    public IReadOnlyList<TrackerStatus> Read()
    {
        var system = OpenVR.System;
        system.GetDeviceToAbsoluteTrackingPose(ETrackingUniverseOrigin.TrackingUniverseStanding, 0f, _poses);

        var result = new List<TrackerStatus>();
        for (uint index = 0; index < OpenVR.k_unMaxTrackedDeviceCount; index++)
        {
            // A device SteamVR has seen keeps its class after it disconnects.
            if (system.GetTrackedDeviceClass(index) == ETrackedDeviceClass.Invalid)
                continue;
            if (ReadString(index, ETrackedDeviceProperty.Prop_TrackingSystemName_String) != DriverTrackingSystem)
                continue;

            var serial = ReadString(index, ETrackedDeviceProperty.Prop_SerialNumber_String);
            var state = !system.IsTrackedDeviceConnected(index) ? TrackerState.Disconnected
                : _poses[index].bPoseIsValid ? TrackerState.Tracking
                : TrackerState.Lost;

            var error = ETrackedPropertyError.TrackedProp_Success;
            var battery = system.GetFloatTrackedDeviceProperty(index, ETrackedDeviceProperty.Prop_DeviceBatteryPercentage_Float, ref error);
            var percent = error == ETrackedPropertyError.TrackedProp_Success ? (int)MathF.Round(battery * 100f) : -1;
            error = ETrackedPropertyError.TrackedProp_Success;
            var charging = system.GetBoolTrackedDeviceProperty(index, ETrackedDeviceProperty.Prop_DeviceIsCharging_Bool, ref error)
                && error == ETrackedPropertyError.TrackedProp_Success;

            result.Add(new TrackerStatus(serial, state, percent, charging, ReadRole(serial), ReadIcon(index, state)));
        }

        result.Sort((a, b) => string.CompareOrdinal(a.Serial, b.Serial));
        return result;
    }

    // SteamVR's "Manage Trackers" keeps each tracker's role in the "trackers" settings section,
    // keyed by the device path: /devices/<tracking system>/<serial>.
    private string ReadRole(string serial)
    {
        if (serial.Length == 0)
            return string.Empty;
        var error = EVRSettingsError.None;
        _buffer.Clear();
        OpenVR.Settings.GetString("trackers", $"/devices/{DriverTrackingSystem}/{serial}", _buffer, (uint)_buffer.Capacity, ref error);
        return error == EVRSettingsError.None ? _buffer.ToString() : string.Empty;
    }

    // The icon shapes SteamVR shows for the tracker (TrackerIcons colours them): the device's own icon
    // properties, which the driver's resources/driver.vrresources supplies. Names look like
    // "{utk_wifi_tracker}/icons/tracker_status_ready.png"; SteamVR resolves them to files.
    private string ReadIcon(uint index, TrackerState state)
    {
        var (property, fallback) = state switch
        {
            TrackerState.Tracking => (ETrackedDeviceProperty.Prop_NamedIconPathDeviceReady_String, "tracker_status_ready.png"),
            // SteamVR draws "connected, not tracking" from the plain icon too, in its own colour.
            TrackerState.Lost => (ETrackedDeviceProperty.Prop_NamedIconPathDeviceOff_String, "tracker_status_off.png"),
            _ => (ETrackedDeviceProperty.Prop_NamedIconPathDeviceOff_String, "tracker_status_off.png"),
        };
        var name = ReadString(index, property);
        if (name.Length == 0)
            name = $"{{{DriverTrackingSystem}}}/icons/{fallback}";
        if (_iconPaths.TryGetValue(name, out var path))
            return path;

        var buffer = new StringBuilder(1024);
        OpenVR.Resources.GetResourceFullPath(name, "", buffer, (uint)buffer.Capacity);
        path = File.Exists(buffer.ToString()) ? buffer.ToString() : string.Empty;
        if (path.Length == 0)
            Log.Info($"No file for tracker icon {name}");
        _iconPaths[name] = path;
        return path;
    }

    private readonly Dictionary<string, string> _iconPaths = new();

    private string ReadString(uint index, ETrackedDeviceProperty property)
    {
        var error = ETrackedPropertyError.TrackedProp_Success;
        _buffer.Clear();
        OpenVR.System.GetStringTrackedDeviceProperty(index, property, _buffer, (uint)_buffer.Capacity, ref error);
        return error == ETrackedPropertyError.TrackedProp_Success ? _buffer.ToString() : string.Empty;
    }
}
