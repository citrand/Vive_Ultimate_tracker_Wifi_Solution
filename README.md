This project is no longer actively developed by the original author. It is continued by citrand with permission:
https://github.com/citrand/Vive_Ultimate_tracker_Wifi_Solution

此项目已不再由原作者开发。citrand 经许可继续开发：https://github.com/citrand/Vive_Ultimate_tracker_Wifi_Solution


# Vive Ultimate Tracker WiFi-only Bridge
This project lets multiple VIVE Ultimate Trackers connect directly to a normal 5GHz WiFi router without using the official receiver. 
The PC receives tracker pose data and forwards it to SteamVR / OpenVR as tracker devices. 
The goal is to reduce UTK's dependency on official connection flows and usage limits.
The current implementation can bypass the official receiver solution's 5-tracker limit, allowing UTK devices to be used more like VIVE Tracker 3.0
devices with fewer slot restrictions.
 
VIVE Ultimate Tracker WiFi-only 多追踪器桥接工具。
本项目可以让多台 Ultimate Tracker 不通过官方接收器，直接接入普通 5GHz WiFi 路由器，由 PC 接收 Tracker 的姿态数据，再转发到 SteamVR / OpenVR Tracker 使用。
它的目标是降低UTK对官方流程和限制的依赖。
目前已经实现突破官方接收器方案的最大5点限制，使其能像tracker3.0一样无限制使用。
理论上用户可自行优化算法和流程，也可以摆脱UTK在传统方案下的使用局限性，使其在更多领域展现出使用价值。


## 使用前必读 （The English version follows the Chinese version below.）

使用前请先阅读：

[docs/使用说明.md](docs/使用说明.md)

English guide:

[Usage Guide.md](Usage%20Guide.md)

第三方教程/Third-party tutorial/第三者チュートリアル
https://blog.pikegadge.com/vive-ultimate-tracker-wifi-only-bridge-review/

The English version follows the Chinese version below.

建议使用者具备基本的网络、刷机和计算机操作知识，能够理解局域网 IP、ADB / bootloader 驱动、SteamVR driver、刷机风险和设备恢复流程。

首次配置需要 ADB（需先给自己电脑安装adb环境 中文教程 https://blog.csdn.net/QXXXD/article/details/151830144
英文教程：https://www.xda-developers.com/install-adb-windows-macos-linux/   Part：Add ADB to your Path environment variables ）。

不要在不了解流程的情况下直接刷写或启动。首次使用前请确认设备系统版本、地图扫描状态、PC 局域网 IP、WiFi 信息、SteamVR driver 状态和恢复方案。

无需刷机即可使用：168、169 系统（ROM）版本已测试可用，178 版本也有可用报告。设备出厂时的版本可能因购买时间而不同；如需确认，USB 连接后运行 `app\tracker_info.cmd`，查看 `ROM` 一行。刷机是设备无法正常工作时的应对手段之一，见 [docs/使用说明.md](docs/使用说明.md) 中的“刷机包使用说明”。


当前项目已经完成一条可用链路：

```text
VIVE Ultimate Tracker
  -> WiFi router / LAN
  -> PC UDP/TCP listener
  -> local binary pose forwarding
  -> SteamVR OpenVR driver
  -> virtual SteamVR trackers
```

## 项目状态

当前状态：可供 VR 游戏使用，实际体验已经接近 Ultimate Tracker 正常连接效果。

建议环境：

- Windows
- SteamVR
- 5GHz WiFi 路由器
- PC 和 Tracker 在同一局域网
- PC 使用固定局域网 IP
- 已安装 ADB，用于首次写入 Tracker WiFi-only 配置
- 可选：CMake / Visual Studio C++ 环境和 Valve OpenVR SDK（默认路径 `external\openvr`），用于自行构建 OpenVR driver；没有构建环境时使用仓库自带的 driver（`steamvr_driver\prebuilt`）

## 功能

- WiFi-only 配置写入
- GUI 启动器
- 本机 IP 初始化辅助
- Tracker TCP / UDP 监听
- 姿态数据解析与转发
- 多设备自动端口映射
- SteamVR / OpenVR 虚拟 Tracker 驱动
- 低延迟二进制本地转发
- 调试日志与链路状态观测

## 目录结构

```text
app/
  GUI 和一键启动入口，封装常用操作：启动/停止服务、查看状态、刷入 WiFi-only 配置、恢复 dongle 模式等。
  实际功能在 app/UtkWifiOnly/ 模块中（服务、驱动、防火墙、ADB 写入 Tracker 配置与恢复），
  GUI 和命令行只负责入口。

server/
  PC 端 keepalive / pose forwarding 服务，负责监听 tracker TCP/UDP 数据、发送控制/保活命令、解析姿态包并转发给本机驱动。

steamvr_driver/
  SteamVR OpenVR Tracker 驱动源码，包含驱动 manifest、CMake 构建脚本、注册脚本和实际 OpenVR driver 代码。

docs/
  使用教程、阶段开发日志、已知问题记录。

external/
  第三方依赖源码/头文件，目前主要是 OpenVR SDK，用于编译 SteamVR 驱动。


logs/
  运行时日志（keepalive 的 ndjson、stdout/stderr）；体积可能很大，不建议作为核心源码阅读。

configs/
  本地设置与服务状态（keepalive_process.json）。

```

## 快速开始

### 1. 准备网络

建议使用 5GHz 路由器。PC 和 Ultimate Tracker 需要连接到同一个局域网。

为了避免每次路由器重新分配 IP 后都要重新写入 Tracker 配置，建议给 PC 设置固定局域网 IP。GUI 中的初始化（Initialize）按钮会尝试读取当前 PC IP，并辅助把当前网卡配置为静态 IP。

### 2. 启动 GUI

运行：

```powershell
.\app\UTK-WiFiOnly-GUI.cmd
```

常用流程：

1. 点击 `Initialize`，读取并固定当前 PC 局域网 IP（如果ip发生变动 设备需要重新刷写ip 但固定以后应该除非是换路由器一般不会发生变化）。
2. 填入路由器 WiFi SSID 和密码。
3. 填入或确认 `Local PC IP`（这个在软件启动时会自动获取）。
4. 对每个 Tracker 执行 WiFi 写入。
5. 点击 `Start Service`。
6. 启动 SteamVR。

### 3. Tracker 接入

Tracker 写入 WiFi-only 配置后，会连接到路由器，并向 PC 的指定端口发送姿态数据。

PC 端服务会监听这些数据，解析后转发到本地 SteamVR driver 使用的 UDP 端口（默认 `127.0.0.1:5557`）。所有 Tracker 共用这一个端口，每个数据包都带有该 Tracker 的序列号（UTKS 封装）。

SteamVR driver 在收到某个序列号的第一帧姿态时，用该序列号创建一个 SteamVR Tracker；同一个 Tracker 断开后再连接，会回到同一个设备。

启动服务时，如果 driver 源码比已安装的 driver 新（`driver_build_id.txt` 不一致），会自动重新编译。SteamVR 运行中无法替换 driver，此时会给出警告，请关闭 SteamVR 后重新启动服务。

## 当前推荐运行策略

推荐使用普通路由器模式：

```text
Tracker -> 5GHz router -> PC -> SteamVR
```

当前默认策略：

- 使用 UDP pose 输入
- 本地使用 binary UTKP 转发
- paced 50 Hz 输出
- 默认不周期发送 `ATM21`
- 启动握手中保留必要控制包

测试中发现，周期性发送 `ATM21` 虽然可能延长连接活跃状态，但会在部分设备上触发 7-10 秒左右的短暂 `status=3` 丢追。因此当前默认关闭周期性 `ATM21` refresh。

## 已知限制

- 这是非官方实现，不保证适配所有固件版本（168、169 已测试可用，178 有可用报告）。
- WiFi-only 模式下，设备长时间未被使用时可能会进入待机或休眠。
- 路由器质量、5GHz 信道、无线干扰会影响稳定性。
- 当前主要面向 Windows + SteamVR。



## 免责声明

本项目是非官方社区项目，与 HTC、VIVE、Valve、SteamVR 官方无关，也未获得其认可、授权或支持。

使用本项目可能影响设备网络配置、追踪状态、SteamVR 驱动状态或设备行为，也可能因为刷写、配置错误、版本不匹配、误操作或未知兼容性问题造成设备异常、无法连接、无法恢复、数据丢失、设备损坏等严重后果。

请务必先阅读使用说明，并确认自己理解每一步操作的含义。不阅读说明、跳过准备步骤、使用错误版本、写入错误 WiFi / IP 配置、误用调试功能或自行修改参数导致的任何后果，均由使用者自行承担。

本项目不提供任何形式的保证，包括但不限于可用性、稳定性、兼容性、安全性、适销性或特定用途适用性。

## 许可说明

本项目是源码可见的非商业项目，不是 MIT / Apache / GPL 等标准开源许可证项目。
许可条款、原作者与项目移交说明见 [LICENSE](LICENSE)。

## 仓库地址

GitHub:

```text
https://github.com/zihaodream/Vive_Ultimate_tracker_Wifi_Solution
```

---

# English Version

## VIVE Ultimate Tracker WiFi-only Multi-tracker Bridge

This project lets multiple VIVE Ultimate Trackers connect directly to a normal
5GHz WiFi router without using the official receiver. The PC receives tracker
pose data and forwards it to SteamVR / OpenVR as tracker devices.

The goal is to reduce UTK's dependency on official connection flows and usage
limits. The current implementation can bypass the official receiver solution's
5-tracker limit, allowing UTK devices to be used more like VIVE Tracker 3.0
devices with fewer slot restrictions.

## Must Read Before Use

Please read the usage guide before using this project:

[Chinese Usage Guide](docs/使用说明.md)

[English Usage Guide](Usage%20Guide.md)

Users are expected to have basic networking, flashing, and computer operation
knowledge, including LAN IPs, ADB / bootloader drivers, SteamVR drivers,
flashing risks, and device recovery procedures.

- First-time configuration requires ADB. 
Install ADB on your PC first.
(Chinese guide:
https://blog.csdn.net/QXXXD/article/details/151830144
  English guide: https://www.xda-developers.com/install-adb-windows-macos-linux/
  See the "Add ADB to your Path environment variables" section.)

Do not flash or start anything before understanding the flow. Before first use,
confirm the device system version, map scan state, PC LAN IP, WiFi information,
SteamVR driver state, and recovery plan.

No firmware flashing is needed (`Flash WiFi` only writes WiFi settings over
ADB): system (ROM) versions 168 and 169 are tested, and 178 is reported to
work.
The version a tracker ships with may depend on when it was bought; to see it,
connect the tracker over USB, run `app\tracker_info.cmd` and look at the `ROM`
line. Flashing the firmware is one way to deal with a tracker that does not
work: see "Firmware Package Usage" in the [Usage Guide](Usage%20Guide.md).

## Current Chain

```text
VIVE Ultimate Tracker
  -> WiFi router / LAN
  -> PC UDP/TCP listener
  -> local binary pose forwarding
  -> SteamVR OpenVR driver
  -> virtual SteamVR trackers
```

## Project Status

Current state: usable for VR games. The real experience is already close to a
normal Ultimate Tracker connection.

Recommended environment:

- Windows
- SteamVR
- 5GHz WiFi router
- PC and tracker on the same LAN
- Fixed LAN IP for the PC
- ADB installed for first-time tracker WiFi-only configuration
- Optional: a CMake / Visual Studio C++ environment and the Valve OpenVR SDK
  (default path `external\openvr`) to build the OpenVR driver yourself; without
  them the driver bundled in `steamvr_driver\prebuilt` is used

## Features

- WiFi-only configuration writing
- GUI launcher
- Local PC IP initialization helper
- Tracker TCP / UDP listener
- Pose data parsing and forwarding
- Automatic multi-device port mapping
- SteamVR / OpenVR virtual tracker driver
- Low-latency local binary forwarding
- Debug logs and link status observation

## Directory Structure

```text
app/
  GUI and one-click launch entry points. It wraps common operations such as
  starting/stopping the service, checking status, writing WiFi-only
  configuration, and restoring dongle mode. The work itself is done by the
  app/UtkWifiOnly/ module (service, driver, firewall, writing and restoring the
  tracker's WiFi-only configuration over ADB); the GUI and the command line are
  only entry points.

server/
  PC-side keepalive / pose forwarding service. It listens for tracker TCP/UDP
  data, sends control/keepalive commands, parses pose packets, and forwards
  them to the local driver.

steamvr_driver/
  SteamVR OpenVR Tracker driver source code, including the driver manifest,
  CMake build scripts, registration script, and the actual OpenVR driver code.

docs/
  Usage guides, staged development notes, and known issue records.

external/
  Third-party dependency source/header files. Currently this is mainly the
  OpenVR SDK used to build the SteamVR driver.


logs/
  Runtime logs (keepalive ndjson, stdout/stderr). These files can become large
  and are not recommended as core source reading material.

configs/
  Local settings and service state (keepalive_process.json).
```

## Quick Start

### 1. Prepare the Network

Use a 5GHz router. The PC and Ultimate Trackers must be connected to the same
LAN.

To avoid rewriting tracker configuration whenever the router changes the PC IP,
set a fixed LAN IP for the PC. The GUI `Initialize` button will try to read the
current PC IP and help configure the current adapter as a static IP.

### 2. Start the GUI

Run:

```powershell
.\app\UTK-WiFiOnly-GUI.cmd
```

Common flow:

1. Click `Initialize` to read and fix the current PC LAN IP.
2. Enter the router WiFi SSID and password.
3. Enter or confirm `Local PC IP`; the GUI attempts to detect it automatically
   when it starts.
4. Flash WiFi configuration for each tracker.
5. Click `Start Service`.
6. Start SteamVR.

### 3. Connect Trackers

After WiFi-only configuration is written, the tracker connects to the router
and sends pose data to the specified PC port.

The PC service listens for that data, parses it, and forwards it to the local
UDP port used by the SteamVR driver (default `127.0.0.1:5557`). All trackers
share that one port; every packet carries the tracker's serial number (UTKS
envelope).

The SteamVR driver creates one SteamVR tracker per serial when that serial's
first pose arrives. A tracker that disconnects and comes back returns to the
same device.

When the service starts and the driver sources are newer than the installed
driver (`driver_build_id.txt` differs), the driver is rebuilt automatically.
SteamVR keeps the driver loaded, so while SteamVR is running the update is
skipped with a warning: close SteamVR and start the service again.

## Recommended Runtime Strategy

Recommended link:

```text
Tracker -> 5GHz router -> PC -> SteamVR
```

Current defaults:

- UDP pose input
- Local binary UTKP forwarding
- Paced 50 Hz output
- Periodic `ATM21` disabled by default
- Required control packets kept in startup handshake

Testing showed that periodic `ATM21` may keep the connection more active, but
on some devices it can trigger a short `status=3` lost-tracking period of about
7-10 seconds. Therefore periodic `ATM21` refresh is disabled by default.

## Known Limitations

- This is an unofficial implementation and is not guaranteed to support every
  firmware version (168 and 169 tested, 178 reported to work).
- In WiFi-only mode, the device may enter standby or sleep if unused for a long
  time.
- Router quality, 5GHz channel, and wireless interference affect stability.

- The project is mainly for Windows + SteamVR.

This project only publishes community-written scripts, service code, OpenVR
driver code, and required configuration.

## Disclaimer

This is an unofficial community project. It is not affiliated with HTC, VIVE,
Valve, or SteamVR, and is not approved, authorized, or supported by them.

Using this project may affect device network configuration, tracking state,
SteamVR driver state, or device behavior. Flashing, wrong configuration,
version mismatch, misuse, or unknown compatibility issues may cause device
abnormalities, connection failure, failed recovery, data loss, device damage,
or other serious consequences.

Read the usage guide first and make sure you understand each operation. Any
consequence caused by skipping instructions, using the wrong version, writing
wrong WiFi / IP configuration, misusing debug functions, or modifying
parameters is your own responsibility.

This project provides no warranty of any kind, including availability,
stability, compatibility, safety, merchantability, or fitness for a particular
purpose.

## License Notice

This project is a source-visible non-commercial project, not licensed under
standard open-source licenses such as MIT, Apache, or GPL. See [LICENSE](LICENSE)
for the license terms, the original author, and the project handover.

## Repository

GitHub:

```text
https://github.com/zihaodream/Vive_Ultimate_tracker_Wifi_Solution
```
