# UTK WiFi Bridge Usage Guide

This guide is for normal testing and daily use. In this document, Ultimate
Tracker is abbreviated as UTK.

## Initial Preparation

1. UTK is recommended to use system version 169. This project was developed and
   tested on that version. Other versions may have unknown issues; versions 168
   and 169 have been tested as usable, while version 178 has not been tested
   yet.
2. Before using this WiFi-only solution, you must first use the official
   receiver solution and VIVE Hub to complete map scanning for each UTK.

3.-First-time configuration requires ADB environment. 
(Install ADB environment on your PC first. Chinese guide:  https://blog.csdn.net/QXXXD/article/details/151830144
  English guide:  https://www.xda-developers.com/install-adb-windows-macos-linux/
  See the "Add ADB to your Path environment variables" section.)

## Recommended Entry Point

Use the GUI first:

```text
app\UTK-WiFiOnly-GUI.cmd
```

This opens the graphical interface used to initialize the PC IP, start the
service, and write UTK WiFi-only configuration.

## Recommended Network

Recommended link:

```text
UTK -> 5GHz WiFi router -> PC -> SteamVR
```

Recommendations:

- Use 5GHz WiFi.
- Keep the PC and UTK on the same LAN.
- Use a fixed LAN IP for the PC to avoid rewriting UTK configuration every time
  DHCP assigns a different PC IP.

## GUI Buttons

`Initialize`

Reads the current PC LAN IP, fills `Local PC IP`, and attempts to request
administrator privileges to configure the current network adapter with a static
IP.

`Start Service`

Installs the SteamVR OpenVR driver when it is missing or out of date, then starts
the keepalive / pose bridge. When the service starts it picks the UDP port the
SteamVR driver listens on, writes it into the driver's settings, and registers
the driver with SteamVR. `Add firewall rule (UAC)` also allows the tracker
ports in Windows Firewall (it asks for administrator rights).

`Flash WiFi`

Writes UTK WiFi-only configuration through ADB. You only need this for first
configuration, WiFi changes, PC IP changes, or after device recovery.

`Status`

Shows current service status, listening ports, and tracker connection
information.

`Stop`

Stops the PC-side service.

`Debug mode`

Only for packet capture, troubleshooting, and reverse analysis. Do not enable
it for normal VR use, because it increases logging volume and runtime load.

`Device`

Shows the number of connected trackers and their corresponding IP addresses.
`Power off selected` powers off the selected device, and `Power off all` powers
off all connected devices.

`Dongle Mode`

Switches the device back to official receiver mode(using ViveHub). This is usually used when
you need to update maps through the official VIVE Hub software.

## First-time Usage Flow

1. Prepare a 5GHz WiFi router.
2. Connect the PC to that router.
3. Double-click `app\UTK-WiFiOnly-GUI.cmd`.
4. Click `Initialize` in the GUI. It reads the current PC LAN IP and attempts
   to set that IP as static on the current network adapter.
5. Enter the router WiFi SSID and password.
6. Confirm that `Local PC IP` is the PC's LAN IP under that router.
7. If this is the first time SteamVR loads this project's driver, close SteamVR
   first.
8. Click `Start Service` to start the PC-side keepalive / pose bridge and
   register the SteamVR driver.
9. If the UTK has not yet been written with WiFi-only parameters, connect ADB
   and click `Flash WiFi`.
10. Start SteamVR and confirm whether the tracker appears.

For daily use, you usually only need to:

1. Double-click `app\UTK-WiFiOnly-GUI.cmd`.
2. Click `Start Service` in the GUI.
3. Turn on the UTK.
4. Watch the UTK LED state:
   - Blinking blue: not connected yet.
   - Breathing green: connected, but currently lost tracking.
   - Double-blinking green: running normally.
5. Start SteamVR.

You only need to run `Flash WiFi` again when the WiFi name, WiFi password, PC
IP changes, or after the device has been restored to official receiver mode.

## Command Line

`app\UTK-WiFiOnly-App.ps1 -Action <name>` does one thing per run (each run is
logged to `logs\app\`). The `.cmd` files in `app\` chain the usual steps:

```text
start.cmd               BuildDriver -> StartService -> Status
start_pose_forward.cmd  start.cmd with -DebugLog
restart.cmd             StopService -> start.cmd
stop.cmd, status.cmd, flash_wifi.cmd, restore_dongle.cmd
devices.cmd             Devices
tracker_info.cmd        TrackerInfo (the tracker on USB)
poweroff_all.cmd        PowerOff -Target all
firewall.cmd            Firewall (asks to run as Administrator)
```

Actions:

```text
StartService   start the service (it sets up and registers the SteamVR driver)
StopService    stop the service
BuildDriver    install the SteamVR driver when missing or out of date (-Force: always build)
Firewall       allow the tracker ports in Windows Firewall (run as Administrator)
Status, Devices, DevicesJson, DevicesTsv
PowerOff, Identify          -Target <serial | IP | all>
ApplyWifi                   -Ssid, -Password (left out: keep the tracker's saved one), -ServerIp
RestoreDongle               -KeepWifiOnlyEndpoint keeps SSID/password for switching back
TrackerInfo                 read-only state of the tracker on USB (ADB)
```

## FAQ

### Do I need the official receiver?

The realtime tracking link does not need the official receiver. However, first
use must be completed through VIVE Hub and the official receiver for pairing,
connection, and map scanning.

### Do I need to run Flash WiFi every time?

No. You only need to rewrite configuration for first setup, WiFi changes, PC IP
changes, or after the device has been restored.

### Why is a fixed PC IP recommended?

The PC IP is written into the UTK WiFi-only configuration. If the router assigns
a new IP to the PC, the UTK will still try to connect to the old IP, causing
connection failure.

### Can this break the 5-tracker limit?

One goal of this project is to let multiple UTKs enter SteamVR through a normal
WiFi router. The current driver keeps 10 tracker slots by default, and the
internal design leaves room for more slots.

### What if the device cannot connect to the PC after Flash WiFi?

1. Check whether the WiFi name or password is wrong. If there is an error,
   enter the correct information and run `Flash WiFi` again.
2. If the WiFi name and password are correct, the write process may have failed.
   Use `Dongle Mode` to clear the WiFi-only configuration and switch back to
   official receiver mode.
3. If the device still cannot recover, use the `APQ8053_ROM_FB.zip` firmware
   package to restore the system.

### What if I need to update or rescan the map?

Use `Dongle Mode` to switch back to official receiver mode, then update the map
through VIVE Hub. After the map update is complete, use `Flash WiFi` again to
write the device back to WiFi-only mode.

## SteamVR Driver

SteamVR loads the driver from `steamvr_driver\build\utk_wifi_tracker` (not in
git). `BuildDriver` (run by `start.cmd` and `Start Service`) puts it there:

- It copies the driver bundled in the repository (`steamvr_driver\prebuilt`)
  when that one was built from the current driver sources. No build tools are
  needed for this.
- It builds the driver when the sources changed and this PC has Visual Studio
  C++ (or CMake) and the OpenVR SDK in `external\openvr`. Without them it uses
  the bundled driver and warns that the source changes are not in it.

The service registers this folder with SteamVR when it starts. SteamVR loads
only one driver of a name, so the service also unregisters any other copy of
this driver, such as an older version extracted to another folder.

For developers: after changing the driver sources (`steamvr_driver\src`,
`resources`, `CMakeLists.txt`, the manifest), update the bundled driver and
commit `steamvr_driver\prebuilt` with the change. The pre-commit hook stops a
commit when they do not match:

```powershell
powershell -File steamvr_driver\build_driver.ps1 -UpdatePrebuilt
```

To run a driver built somewhere else (with `build_driver.ps1 -BuildDir <folder>`,
Visual Studio or CMake), point the service at it in `configs\server.json`
instead of registering it with `vrpathreg` yourself. Use an absolute path to
the package folder, the one that holds `driver.vrdrivermanifest`:

```json
{ "steamvr_driver_package": "D:\\work\\utk_build\\utk_wifi_tracker" }
```

On its next start the service writes its settings into that folder, registers
it, and unregisters `steamvr_driver\build\utk_wifi_tracker` and any other
copy, all in one go, since SteamVR loads only one driver of a name. If SteamVR
is running, it picks up the change when it restarts. (The service checks the
registrations only when it starts, so a copy you register with `vrpathreg`
while it runs stays until the service starts again.) `BuildDriver` still
installs only to `steamvr_driver\build`; rebuild your own folder yourself,
with SteamVR closed. Remove the setting to go back to the default.

## Current Runtime Chain

Default chain:

```text
UTK compact UDP 0x25
  -> PC UDP 9005
  -> Python keepalive / pose bridge
  -> binary UTKP + tracker serial (UTKS) 127.0.0.1:5557
  -> SteamVR OpenVR driver
  -> SteamVR Tracker
```

The driver's UDP port is chosen by the service when it starts
(`pose_forward_serial_route: "auto"`): the first free port from
`steamvr_udp_start_port` (5557), or, while SteamVR is running, the port the
running driver already uses. The service writes it into
`steamvr_driver\build\utk_wifi_tracker\resources\settings\default.vrsettings`
and registers that driver package with SteamVR. Setting
`pose_forward_serial_route` to `HOST:PORT` instead leaves the driver alone.

Service settings live in `configs\server.json` (created empty on first start;
the app never edits it). Any setting left out uses the server default. Keys are
the server option names; `python server\utk_keepalive_server.py --help` lists
them, and `server\server.defaults.json` lists every setting with its default.
Example:

```json
{
  "http_api_bind": "127.0.0.1",
  "http_api_port": 19006,
  "paced_target_hz": 50
}
```

Main defaults:

```text
udp_pose_port:       9005
ack_on_connect:      true
forward_burst_mode:  paced
paced_target_hz:     50
paced_max_delay_ms:  45
pose_forward_format: binary
control_api_bind:    127.0.0.1   (JSON Lines API for the SteamVR driver, port 19005)
http_api_bind:       127.0.0.1   (HTTP API, port 19006)
```

## HTTP API

The running service answers on `http://127.0.0.1:19006` (see `http_api_bind` /
`http_api_port`). Every request needs the API key:

```text
Authorization: Bearer <key>
```

The key is `http_api_key` in the config, or else the contents of
`configs\http_api_key.txt`, which is created with a random key on first start.
The app and GUI find the address and key through `configs\server.runtime.json`,
which the running service writes and removes when it exits.

```powershell
$key = (Get-Content configs\http_api_key.txt -Raw).Trim()
curl.exe -H "Authorization: Bearer $key" http://127.0.0.1:19006/devices
curl.exe -X POST -H "Authorization: Bearer $key" http://127.0.0.1:19006/trackers/all/identify
```

Endpoints: `GET /status`, `GET /devices`, `POST /trackers/{serial|ip|all}/power-off`,
`POST /trackers/{serial|ip|all}/identify`, `POST /stop`.

For developers: `server\server.defaults.json` is generated from the server code
(`python server\utk_keepalive_server.py --write-defaults`). The pre-commit hook
in `.githooks` stops a commit when it is out of date; enable it once per clone:

```powershell
git config core.hooksPath .githooks
```

## Space Calibration

After UTK appears in SteamVR, space calibration is still required.

You can use the open-source calibration project:

[hyblocker/OpenVR-SpaceCalibrator](https://github.com/hyblocker/OpenVR-SpaceCalibrator)

## Log Locations

The service writes its own logs to `logs\` (setting `log_dir`), one set per
run. Starting it removes the logs of runs older than the last 10 (setting
`log_keep_runs`; 0 keeps everything). The app and GUI keep their own
operation logs in `logs\app\` (the last 50).

If you need to report an issue, provide these files first:

```text
logs\app\app_*.log          (one per app/GUI operation: Start, Flash WiFi, Stop, ...)
logs\utk_keepalive_*.ndjson (service events)
logs\keepalive_*.stderr.log (service errors)
SteamVR vrserver.txt
```

If the service fails to start, the reason is in that start's `logs\app\app_*.log`.

Before publicly posting logs, remove WiFi names, passwords, device serial
numbers, personal paths, and public network information.

## Firmware Package Usage

If you need to flash or restore UTK system version 169, download the firmware
package from this project's GitHub Release attachments and prepare the required
PC drivers yourself.

Release attachment name:

```text
APQ8053_ROM_FB.zip
```

Local organized firmware package path:

```text
firmware_package\APQ8053_ROM_FB.zip
```

This directory is ignored by `.gitignore` by default and will not be committed
to the source repository. When publishing, upload `APQ8053_ROM_FB.zip` as a
GitHub Release attachment.

Your PC needs:

```text
ADB driver
bootloader / fastboot driver
```

Driver installation differs between PCs and Windows environments. Search for
and install the required drivers yourself. Before flashing, confirm that the
device can be recognized correctly in both ADB mode and bootloader / fastboot
mode.

Basic flashing flow:

1. Download `APQ8053_ROM_FB.zip` from this project's GitHub Release
   attachments, or use the local `firmware_package\APQ8053_ROM_FB.zip`.
2. Extract the firmware package to a directory with an English-only path.
3. Connect the UTK to the PC.
4. Check whether the device drivers are working, and confirm that ADB /
   bootloader devices can be detected.
5. In the extracted firmware package directory, run:

```text
apq8053_flash_rom.bat
```

6. Wait for the flashing script to finish.
7. After flashing is complete, reboot the device according to the package
   prompt.

Notes:

- Flashing is risky. It may cause the device to fail to boot, fail to connect,
  lose data, or become damaged.
- Do not unplug USB, shut down the PC, or force-stop the script during flashing.
- Make sure the downloaded package matches the UTK 169 version described by
  this project.
- Firmware flashing issues are not automatically handled by this project.
