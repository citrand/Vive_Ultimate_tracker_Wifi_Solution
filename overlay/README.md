# UTK WiFi Overlay

A SteamVR dashboard overlay for the VIVE Ultimate Trackers connected through this project's
WiFi driver: each tracker's role, tracking state and battery, and buttons to start the
server or identify and power off trackers.

Status: **beta**. It works, but its look and behaviour may still change.

## What it shows

Open the SteamVR dashboard and pick the **UTK Trackers** tab. Point with the laser and pull
the trigger to press a button; push the thumbstick to scroll the list.
The layout follows a Windows Settings page: a server card, then an expander card per
tracker (eight fit at once); tap a tracker to open its actions.

Each tracker the driver has added appears with:

- its **role** from SteamVR's "Manage Trackers" (Waist, Left foot, ...), and its serial
- its icon as SteamVR's dashboard draws it: grey when not connected, yellow when
  connected but not tracking (SteamVR outlines it; yellow reads better in a headset), filled
  with a gradient when tracking (the shape comes from the driver's icons)
- **Tracking**: connected and SteamVR has a valid pose
- **Lost**: connected but no valid pose
- **Disconnected**: SteamVR has seen it, but it is gone now
- battery level, with the charging icon while charging

Tracker state, battery and role come from SteamVR (devices whose tracking system is
`utk_wifi_tracker`; roles from the `trackers` settings section).

### Dashboard buttons

- **Server** card, **Start server / Stop server**: start runs `app\UTK-WiFiOnly-App.ps1 -Action StartService
  -StopViveTrackerServer`; stop asks the running server to stop, and takes two taps.
- **Identify** (LED) and **Power off** inside each tracker's card. Power off takes two taps: the
  first turns it into a red **Confirm** for 3 seconds.
- **Power off trackers**, on the server card: turns every tracker off, also two taps.

These use the server's HTTP API, the same one the desktop GUI uses (address and key from
`configs\server.runtime.json`). The overlay finds the project folder by looking upward from
its exe for `app\UTK-WiFiOnly-App.ps1`, so keep the overlay inside the project folder.

## Build

Needs the .NET 10 SDK.

```powershell
cd overlay
dotnet publish -c Release -o publish
```

`publish/` then holds `UtkOverlay.exe` and `openvr_api.dll`. Keep the two together.

The exe runs on the installed .NET 10 runtime (the SDK includes it; on a PC without the SDK,
install the .NET 10 Runtime). For an exe that needs no runtime installed, at about 45 MB:

```powershell
dotnet publish -c Release -o publish -p:SelfContained=true
```

The OpenVR binding and `openvr_api.dll` come from `../external/openvr`, the same SDK copy
the SteamVR driver uses.

## How it is built

The panels are [Avalonia](https://avaloniaui.net/) views (`src/Ui/*.axaml`) drawn off-screen
with Skia. Each frame is handed to SteamVR as pixels, and the dashboard's laser-pointer
events are fed back to Avalonia as mouse input.

The look is Fluent / WinUI 3 dark theme, to sit well next to the other SteamVR tools, which
are WinUI-based; sizes are scaled up for reading in a headset.

- `src/Ui/Tokens.axaml`: the design tokens (WinUI's dark-theme colours, type sizes, spacing,
  corner radius) and the VR rules on top of WinUI's. Change the look here.
- `src/Ui/Styles.axaml`: restyles Avalonia's Fluent controls with those tokens, after WinUI's
  standard and accent buttons, cards and list selection.
- `src/Ui/DashboardView.axaml` and `ThumbnailView.axaml` (the dashboard tab icon): the panels.

To look at the panels without a headset, render them with sample trackers to PNG files:

```powershell
.\UtkOverlay.exe --snapshot C:\path\to\folder
```

## Run

Start SteamVR, then run `UtkOverlay.exe`. It has no window; it quits when SteamVR quits.

To start it with SteamVR every time:

```powershell
.\UtkOverlay.exe --register
```

This writes `UtkOverlay.vrmanifest` next to the exe and registers it with SteamVR (with
auto-launch on). Run it again after moving the folder. To undo:

```powershell
.\UtkOverlay.exe --unregister
```

Messages go to `UtkOverlay.log` next to the exe.
