"""Point the SteamVR driver at this server when it starts.

The server sends every tracker's poses to one UDP port of the SteamVR driver. With the pose route
set to "auto", the server picks that port, writes it (and the control API port) into the driver's
settings, and registers the driver package with SteamVR, so the two always agree.

Putting the driver package in place is not done here: the app's BuildDriver builds it, or copies
the bundled one (steamvr_driver/prebuilt).
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

DRIVER_NAME = "utk_wifi_tracker"  # the "name" in driver.vrdrivermanifest
DRIVER_KEY = "driver_utk_wifi_tracker"
DRIVER_DLL = Path("bin") / "win64" / "driver_utk_wifi_tracker.dll"
DRIVER_MANIFEST = "driver.vrdrivermanifest"
SETTINGS_RELATIVE = Path("resources") / "settings" / "default.vrsettings"
# The driver listens here (udp_bind_host); the server sends there.
DRIVER_HOST = "127.0.0.1"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


@dataclass
class DriverSetup:
    udp_port: int
    port_reason: str
    package: str
    settings_file: str | None = None
    settings_changed: bool = False
    registration: str = "skipped"  # already, added, failed, skipped
    steamvr_running: bool = False
    unregistered: list[str] = field(default_factory=list)  # other copies of this driver removed
    warnings: list[str] = field(default_factory=list)

    def as_json(self) -> dict[str, object]:
        return {
            "udp_port": self.udp_port,
            "port_reason": self.port_reason,
            "package": self.package,
            "settings_file": self.settings_file,
            "settings_changed": self.settings_changed,
            "registration": self.registration,
            "steamvr_running": self.steamvr_running,
            "unregistered": list(self.unregistered),
            "warnings": list(self.warnings),
        }


def same_path(a: str | Path, b: str | Path) -> bool:
    return os.path.normcase(os.path.abspath(str(a))) == os.path.normcase(os.path.abspath(str(b)))


def read_json(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def steamvr_running() -> bool:
    """True while vrserver runs: it has the driver loaded with the settings it started with."""
    if sys.platform != "win32":
        return False
    try:
        result = subprocess.run(
            ["tasklist", "/FI", "IMAGENAME eq vrserver.exe", "/FO", "CSV", "/NH"],
            capture_output=True,
            text=True,
            timeout=10,
            creationflags=NO_WINDOW,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return "vrserver.exe" in result.stdout.lower()


def udp_port_free(port: int) -> bool:
    # Windows lets a specific address bind next to another program's wildcard socket (and the
    # other way round), so a port only counts as free when both binds work.
    for host in (DRIVER_HOST, "0.0.0.0"):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.bind((host, port))
        except OSError:
            return False
        finally:
            sock.close()
    return True


def choose_udp_port(start_port: int, installed: dict | None, running: bool) -> tuple[int, str]:
    if running:
        port = ((installed or {}).get(DRIVER_KEY) or {}).get("udp_port")
        if isinstance(port, int) and 0 < port < 65536:
            # The running driver already listens there and reads its settings only at start.
            return port, "SteamVR is running with this port"
    for port in range(max(1, start_port), 65536):
        if udp_port_free(port):
            return port, "free" if port == start_port else f"first free port after {start_port}"
    raise OSError(f"no free UDP port from {start_port}")


def write_driver_settings(source: Path, target: Path, values: dict[str, object]) -> bool:
    """Writes the driver's settings: the source defaults with values on top. True if it changed."""
    base = read_json(source) or read_json(target) or {}
    section = base.get(DRIVER_KEY)
    if not isinstance(section, dict):
        section = {}
        base[DRIVER_KEY] = section
    section.update(values)
    if read_json(target) == base:
        return False  # same settings (maybe formatted differently): leave the file alone
    text = json.dumps(base, indent=2) + "\n"
    target.parent.mkdir(parents=True, exist_ok=True)
    temp = target.with_name(target.name + ".tmp")
    temp.write_text(text, encoding="utf-8", newline="\n")
    os.replace(temp, target)
    return True


def openvr_paths_file() -> Path | None:
    local = os.environ.get("LOCALAPPDATA")
    return Path(local) / "openvr" / "openvrpaths.vrpath" if local else None


def steam_roots() -> list[Path]:
    roots: list[Path] = []
    for value in (os.environ.get("STEAM"), os.environ.get("SteamPath")):
        if value:
            roots.append(Path(value))
    if sys.platform == "win32":
        import winreg

        for hive, key in (
            (winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam"),
            (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Valve\Steam"),
            (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Valve\Steam"),
        ):
            for name in ("SteamPath", "InstallPath"):
                try:
                    with winreg.OpenKey(hive, key) as handle:
                        roots.append(Path(winreg.QueryValueEx(handle, name)[0]))
                except OSError:
                    pass
    roots += [Path(r"C:\Program Files (x86)\Steam"), Path(r"C:\Program Files\Steam")]
    return roots


def find_vrpathreg(openvr_paths: dict | None) -> Path | None:
    candidates: list[Path] = []
    # The runtime SteamVR itself recorded is the one to use.
    for runtime in (openvr_paths or {}).get("runtime") or []:
        candidates.append(Path(runtime))
    for root in steam_roots():
        candidates.append(root / "steamapps" / "common" / "SteamVR")
        try:
            libraries = (root / "steamapps" / "libraryfolders.vdf").read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for match in re.finditer(r'"path"\s+"([^"]+)"', libraries):
            candidates.append(Path(match.group(1).replace("\\\\", "\\")) / "steamapps" / "common" / "SteamVR")
    for candidate in candidates:
        exe = candidate / "bin" / "win64" / "vrpathreg.exe"
        if exe.is_file():
            return exe
    return None


def run_vrpathreg(exe: Path, *arguments: str) -> tuple[int, str]:
    try:
        result = subprocess.run(
            [str(exe), *arguments],
            capture_output=True,
            text=True,
            timeout=30,
            creationflags=NO_WINDOW,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return -1, str(exc)
    return result.returncode, (result.stdout + result.stderr).strip()


def is_other_copy(item: str, package: Path) -> bool:
    """True for a registered folder that holds this driver but is not package: a copy from an
    older version or another download, which SteamVR would load next to this one."""
    path = Path(item)
    if same_path(path, package):
        return False
    if not path.exists():
        # Left behind by a deleted folder of this project: SteamVR cannot load it anyway.
        return path.name == DRIVER_NAME
    manifest = read_json(path / DRIVER_MANIFEST)
    return bool(manifest) and manifest.get("name") == DRIVER_NAME


def register_driver(package: Path, legacy_packages: list[Path], setup: DriverSetup) -> None:
    paths_file = openvr_paths_file()
    openvr_paths = read_json(paths_file) if paths_file else None
    registered = [str(item) for item in ((openvr_paths or {}).get("external_drivers") or [])]
    legacy = [Path(item) for item in registered if is_other_copy(item, package)]
    legacy += [path for path in legacy_packages if any(same_path(path, item) for item in registered)
               and not any(same_path(path, other) for other in legacy)]
    if any(same_path(package, item) for item in registered) and not legacy:
        setup.registration = "already"
        return
    exe = find_vrpathreg(openvr_paths)
    if exe is None:
        setup.registration = "failed"
        setup.warnings.append("SteamVR (vrpathreg.exe) was not found, so the driver was not registered.")
        return
    for path in legacy:
        # An older copy registered from another folder would load next to this one.
        code, output = run_vrpathreg(exe, "removedriver", str(path))
        if code == 0:
            setup.unregistered.append(str(path))
        else:
            setup.warnings.append(f"Could not unregister the old driver {path}: {output or code}")
    if any(same_path(package, item) for item in registered):
        setup.registration = "already"
        return
    code, output = run_vrpathreg(exe, "adddriver", str(package))
    if code == 0:
        setup.registration = "added"
    else:
        setup.registration = "failed"
        setup.warnings.append(f"vrpathreg adddriver failed ({code}): {output}")


def setup_driver(
    package: Path,
    source_settings: Path,
    legacy_packages: list[Path],
    start_port: int,
    control_api_port: int,
    control_api_reachable: bool,
    debug_log: bool,
) -> DriverSetup:
    package = package.resolve()
    target = package / SETTINGS_RELATIVE
    running = steamvr_running()
    port, reason = choose_udp_port(start_port, read_json(target), running)
    setup = DriverSetup(udp_port=port, port_reason=reason, package=str(package), steamvr_running=running)

    if control_api_port > 0 and not control_api_reachable:
        setup.warnings.append(
            "control_api_bind is not reachable from 127.0.0.1, where the SteamVR driver connects: "
            "Turn off and identify from SteamVR will not reach the service (use 127.0.0.1 or 0.0.0.0)."
        )
    built = (package / DRIVER_DLL).is_file() and (package / DRIVER_MANIFEST).is_file()
    if not built:
        setup.warnings.append(
            f"The SteamVR driver is not installed ({package / DRIVER_DLL} is missing): "
            "run the app CLI -Action BuildDriver (it uses the bundled driver when this PC cannot build), "
            "then start the service again."
        )
        return setup

    values = {
        "enable": True,
        "udp_bind_host": DRIVER_HOST,
        "udp_port": port,
        "stale_timeout_seconds": 2.0,
        # The driver sends SteamVR "Turn off" and identify requests here; 0 turns that off.
        "control_api_port": control_api_port,
        "debug_log": debug_log,
    }
    try:
        setup.settings_changed = write_driver_settings(source_settings, target, values)
        setup.settings_file = str(target)
    except OSError as exc:
        setup.warnings.append(f"Could not write the driver settings {target}: {exc}")
    if setup.settings_changed and running:
        setup.warnings.append("SteamVR is running: the changed driver settings apply after SteamVR restarts.")

    register_driver(package, legacy_packages, setup)
    if setup.registration == "added" and running:
        setup.warnings.append("SteamVR is running: it loads the newly registered driver after SteamVR restarts.")
    return setup
