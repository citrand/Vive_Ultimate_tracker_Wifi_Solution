# Changelog

Changes that matter to people using this project. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). Changes not released yet collect
under "Unreleased".

## [Unreleased]

### Added

- A SteamVR dashboard overlay (beta), in `overlay\`: a "UTK Trackers" tab
  that shows each tracker's role, state and battery, and can start or stop
  the server, identify a tracker, and power off one tracker or all of them.
  It needs the .NET 10 Runtime, and it is built from source for now; see
  `overlay\README.md`. Its look and behaviour may still change.

### Changed

- Flashing the tracker firmware is not needed: system versions 168 and 169
  are tested and 178 is reported to work, and the version a tracker ships with
  may depend on when it was bought. The README and usage guides say how to
  check yours, and describe flashing the firmware package (from the original
  repository's release) as one way to deal with a tracker that does not work.

## [1.0.0] - 2026-12-04

The first release since the handover.

### Added

- `LICENSE`: the license terms, the original author and repository, and the
  handover to citrand on 2026-12-01.
- Battery level of each tracker in SteamVR and in the GUI device list. The
  tracker icons leave room for SteamVR's battery display.
- Low battery alerts from the GUI, as a Windows notification and/or an
  XSOverlay notification, once per tracker at a set level (default 5 %).
- Identify: blink a tracker's LED from the GUI, the CLI, or SteamVR tools
  that send haptic pulses (such as Space Calibrator).
- Power off trackers from SteamVR's "Turn off", the GUI device list, or the
  CLI. SteamVR's own standby right after a tracker appears does not power
  it off.
- An HTTP API for the service (status, devices, power off, identify, stop),
  protected by a key in `configs/http_api_key.txt`.
- A service config file, `configs/server.json` (empty by default; every
  setting and its default is in `server/server.defaults.json`).
- New `.cmd` files in `app\`: `restart`, `devices`, `tracker_info`,
  `poweroff_all`, and `firewall` (asks to run as Administrator).
- A bundled SteamVR driver in `steamvr_driver\prebuilt`, so Visual Studio,
  CMake and the OpenVR SDK are no longer needed to run the project.

### Changed

- The README's license sections now point to `LICENSE` instead of repeating
  the terms.
- Trackers appear in SteamVR under their own serial number, and only once
  they connect. All trackers share one driver port, so names and poses stay
  matched across restarts, reconnects and IP changes. A tracker that drops
  shows as disconnected until SteamVR restarts.
- The service registers the SteamVR driver and writes its settings when it
  starts. The driver is installed to `steamvr_driver\build\utk_wifi_tracker`;
  BuildDriver (run by `start.cmd` and Start Service) uses the bundled driver
  when it matches the sources and builds only when needed.
- Logs go to `logs\`, settings to `configs\`. The service keeps the logs of
  its last 10 runs (`log_keep_runs`); each app run writes its own log to
  `logs\app\` (newest 50 kept) with WiFi passwords masked. Normal runs log
  much less; detailed logs need Debug mode (`-DebugLog`).
- ApplyWifi checks every adb step, reads the written settings back, and
  picks this PC's IP from the tracker's WiFi, Mobile Hotspot or the default
  route, stopping with the candidates when that is ambiguous.
- The GUI device list reads the service directly instead of parsing its log,
  so the window no longer freezes.
- The app is a PowerShell module behind one CLI, `UTK-WiFiOnly-App.ps1`.
- Powering off "all" trackers with none connected now does nothing instead
  of failing.

### Removed

- The Max trackers setting (the driver allows up to 16 trackers).
- The GUI binding mode selector, Legacy mode, `tracker_bindings.json`, and
  the legacy and experimental service options.
- `scripts\`, `server\start_utk_keepalive_service.ps1` and
  `steamvr_driver\register_driver.ps1`.

### Fixed

- Debug mode no longer fails to start the service.
- SteamVR no longer keeps loading an older copy of the driver from another
  folder: the service unregisters other copies when it starts. SteamVR loads
  only the first driver of a name and skipped the new one.
- Driver registration no longer fails when a Steam library is on a drive
  that is not connected
  ([zihaodream#2](https://github.com/zihaodream/Vive_Ultimate_tracker_Wifi_Solution/issues/2)).
- Rebuilding the driver no longer fails on a CMake cache made in another
  folder or with another Visual Studio version.
- Driver log lines no longer repeat the driver name.
- Creating the firewall rule no longer reports a failure when Windows
  returns an error but has made the rule.

## 2026-12-01 - Handover

zihaodream, the original author, handed the project over to citrand, who
continues its development (commit 1c9081d). For changes before this date, see
the history of the original repository:
https://github.com/zihaodream/Vive_Ultimate_tracker_Wifi_Solution

[Unreleased]: https://github.com/citrand/Vive_Ultimate_tracker_Wifi_Solution/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/citrand/Vive_Ultimate_tracker_Wifi_Solution/releases/tag/v1.0.0
