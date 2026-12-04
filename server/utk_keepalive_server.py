#!/usr/bin/env python3
"""Hold UTK WiFi-only TCP connections open without ViveTrackerServer."""

from __future__ import annotations

import argparse
import asyncio
import json
import hmac
import ipaddress
import math
import os
import re
import secrets
import signal
import socket
import struct
import sys
import time
import urllib.parse
from collections import defaultdict, deque
from dataclasses import dataclass
from pathlib import Path
from typing import TextIO

from run_logs import redirect_console, start_run
from steamvr_driver_setup import setup_driver


def parse_ports(value: str) -> list[int]:
    ports: list[int] = []
    for item in value.split(","):
        item = item.strip()
        if not item:
            continue
        ports.append(int(item, 10))
    if not ports:
        raise argparse.ArgumentTypeError("at least one port is required")
    return ports


def parse_host_port(value: str) -> tuple[str, int] | str | None:
    value = value.strip()
    if not value:
        return None
    if value.lower() == "auto":
        return "auto"
    if ":" not in value:
        raise argparse.ArgumentTypeError("expected HOST:PORT")
    host, port_text = value.rsplit(":", 1)
    if not host:
        raise argparse.ArgumentTypeError("missing host")
    return host, int(port_text, 10)


REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG_DIR = REPO_ROOT / "configs"
DRIVER_DIR = REPO_ROOT / "steamvr_driver"
DEFAULT_ACK_PAYLOADS = "ANI0,ATW,ACF50,ATS{unix},WcCN,FW2,pAS_TS0,pAS_LT0,ATM21"
# Options that only make sense on the command line, never in a config file.
# Every setting with its default, kept in git as a reference for config files.
# The pre-commit hook in .githooks checks that it matches build_parser().
DEFAULTS_FILE = Path(__file__).resolve().parent / "server.defaults.json"
COMMAND_LINE_ONLY = {"config", "print_config", "print_defaults", "write_defaults", "background"}
SECRET_OPTIONS = {"http_api_key"}


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Settings come from the defaults, then --config, then the command line (last wins).",
    )
    flag = argparse.BooleanOptionalAction

    group = parser.add_argument_group("configuration")
    group.add_argument(
        "--config",
        type=Path,
        default=None,
        metavar="PATH",
        help="JSON file with settings (keys are option names, e.g. \"http_api_port\"); "
        "command-line options override it. The service never writes this file. "
        "server/server.defaults.json lists every setting with its default",
    )
    group.add_argument("--print-config", action="store_true", help="print the effective settings as JSON and exit")
    group.add_argument("--print-defaults", action="store_true", help="print every setting with its default and exit")
    group.add_argument(
        "--write-defaults",
        action="store_true",
        help="rewrite server/server.defaults.json from the defaults in this file and exit",
    )
    group.add_argument(
        "--runtime-file",
        type=Path,
        default=None,
        metavar="PATH",
        help="where the running service publishes its pid and API addresses for the GUI and CLI "
        "(default: server.runtime.json next to --config, else configs/server.runtime.json); "
        "removed on exit",
    )

    group = parser.add_argument_group("trackers")
    group.add_argument("--bind", default="0.0.0.0", help="address the tracker TCP and UDP ports listen on")
    group.add_argument(
        "--ports", type=parse_ports, default=[9005, 3680, 8053, 15680], help="comma-separated tracker TCP ports"
    )
    group.add_argument("--udp-pose-port", type=int, default=9005, help="tracker UDP pose port; 0 disables")
    group.add_argument(
        "--ack-payloads",
        type=parse_payload_list,
        default=DEFAULT_ACK_PAYLOADS,
        help="comma-separated commands sent to each tracker on TCP 9005; {unix} becomes the current time",
    )
    group.add_argument(
        "--ack-on-connect",
        action=flag,
        default=True,
        help="send --ack-payloads as soon as TCP 9005 connects (otherwise after the first data)",
    )
    group.add_argument("--ack-slot-size", type=int, default=128, help="slot size of command frames")

    group = parser.add_argument_group("pose output to the SteamVR driver")
    group.add_argument(
        "--pose-forward-serial-route",
        type=parse_host_port,
        default="auto",
        metavar="HOST:PORT",
        help="UDP address of the SteamVR driver; every tracker is sent there tagged with its serial. "
        "\"auto\": pick a free port from --steamvr-udp-start-port, write it into the driver's settings "
        "and register the driver with SteamVR. HOST:PORT leaves the driver alone; empty disables pose output",
    )
    group.add_argument(
        "--steamvr-udp-start-port",
        type=int,
        default=5557,
        help="auto route: first UDP port tried for the SteamVR driver",
    )
    group.add_argument(
        "--steamvr-driver-package",
        type=Path,
        default=None,
        metavar="PATH",
        help="auto route: the built driver package to configure and register "
        "(default: steamvr_driver/build/utk_wifi_tracker in this repository, put there by the app's BuildDriver)",
    )
    group.add_argument("--pose-forward-format", choices=("json", "binary"), default="binary", help="pose packet format")
    group.add_argument(
        "--pose-forward-peer-ip", default="", help="only forward poses from this tracker IP; empty forwards all"
    )
    group.add_argument(
        "--pose-forward-include-zero", action=flag, default=True, help="forward poses whose x/y/z are all zero"
    )
    group.add_argument(
        "--minimal-pose-json", action=flag, default=True, help="json format only: send just the fields the driver uses"
    )
    group.add_argument(
        "--forward-burst-mode",
        choices=("all", "latest", "paced"),
        default="paced",
        help="send every frame of a burst, only the newest, or pace them over time",
    )
    group.add_argument("--paced-target-hz", type=float, default=50.0, help="paced mode: output rate; 0 follows the device")
    group.add_argument("--paced-max-delay-ms", type=float, default=45.0, help="paced mode: longest delay of a frame")
    group.add_argument(
        "--paced-backlog-collapse-ms",
        type=float,
        default=8.0,
        help="paced mode: when this far behind, drop queued frames and send the newest",
    )

    group = parser.add_argument_group("APIs")
    group.add_argument(
        "--control-api-bind",
        default="127.0.0.1",
        help="address of the JSON Lines API used by the SteamVR driver (no authentication: keep it on loopback)",
    )
    group.add_argument("--control-api-port", type=int, default=19005, help="JSON Lines API port; 0 disables")
    group.add_argument("--http-api-bind", default="127.0.0.1", help="address of the HTTP API")
    group.add_argument("--http-api-port", type=int, default=19006, help="HTTP API port; 0 disables")
    group.add_argument(
        "--http-api-key",
        default="",
        help="key HTTP clients must send as \"Authorization: Bearer <key>\"; "
        "empty uses --http-api-key-file",
    )
    group.add_argument(
        "--http-api-key-file",
        type=Path,
        default=None,
        metavar="PATH",
        help="file holding the HTTP API key, created with a random key when missing "
        "(default: http_api_key.txt next to --config, else configs/http_api_key.txt)",
    )

    group = parser.add_argument_group("logging")
    group.add_argument(
        "--log-dir",
        type=Path,
        default=None,
        metavar="PATH",
        help="folder for this service's logs: utk_keepalive_<time>.ndjson per run, plus "
        "keepalive_<time>.stdout.log / .stderr.log with --background (default: logs/ in the repository; "
        "a relative path is taken from the repository)",
    )
    group.add_argument(
        "--log-keep-runs",
        type=int,
        default=10,
        help="starting the service removes the logs of runs older than the last N (this one included) "
        "from --log-dir; 0 keeps everything",
    )
    group.add_argument(
        "--out",
        type=Path,
        default=None,
        metavar="PATH",
        help="write the event log to this file instead of a new file in --log-dir",
    )
    group.add_argument(
        "--background",
        action="store_true",
        help="running without a console (how the app starts the service): once it is listening, stdout "
        "and stderr go to files in --log-dir and events are not echoed",
    )
    group.add_argument(
        "--debug-log",
        action=flag,
        default=False,
        help="log detailed diagnostics (per-receive events, raw hex, full periodic stats)",
    )
    group.add_argument(
        "--realtime",
        action=flag,
        default=True,
        help="live use: no per-receive events and no flush after each log line",
    )
    group.add_argument("--full-payload-hex", action=flag, default=False, help="debug: log whole received payloads")
    group.add_argument("--preview-bytes", type=int, default=64, help="hex bytes shown per logged payload")
    group.add_argument("--console-echo", action=flag, default=True, help="print events to stdout")
    group.add_argument("--console-recv-limit", type=int, default=-1, help="receive events to print; -1 prints all")
    group.add_argument(
        "--log-max-mb",
        type=float,
        default=64.0,
        help="move the log to <out>.1, <out>.2, ... at this size and continue; 0 never splits",
    )
    group.add_argument("--latency-stats-seconds", type=float, default=1.0, help="periodic stats interval; 0 disables")
    group.add_argument(
        "--stale-peer-seconds",
        type=float,
        default=30.0,
        help="drop gone trackers from periodic stats after this long; 0 keeps them",
    )
    return parser


def parse_payload_list(value: object) -> str:
    if isinstance(value, list):
        value = ",".join(str(item) for item in value)
    return ",".join(item.strip() for item in str(value).split(",") if item.strip())


def config_value(action: argparse.Action, key: str, value: object) -> object:
    """Turn one config-file value into what the command-line option would have produced."""
    if isinstance(action, (argparse.BooleanOptionalAction, argparse._StoreTrueAction)):
        if not isinstance(value, bool):
            raise ValueError(f"{key}: expected true or false")
        return value
    if value is None:
        if action.default is None:
            return None
        if action.type is parse_host_port:
            return None
        raise ValueError(f"{key}: null is not allowed")
    if isinstance(value, bool):
        raise ValueError(f"{key}: expected a {action.type.__name__ if action.type else 'string'}, not true/false")
    if action.dest == "ports" and isinstance(value, list):
        value = ",".join(str(item) for item in value)
    if action.dest == "ack_payloads":
        return parse_payload_list(value)
    if isinstance(value, (list, dict)):
        raise ValueError(f"{key}: unexpected {type(value).__name__}")
    converter = action.type or str
    try:
        result = converter(str(value)) if converter in (parse_ports, parse_host_port, Path, str) else converter(value)
    except (TypeError, ValueError, argparse.ArgumentTypeError) as exc:
        raise ValueError(f"{key}: {exc}") from None
    if action.choices and result not in action.choices:
        raise ValueError(f"{key}: must be one of {', '.join(action.choices)}")
    return result


def config_error(message: str) -> None:
    print(f"utk_keepalive_server: {message}", file=sys.stderr, flush=True)
    raise SystemExit(2)


def load_config(parser: argparse.ArgumentParser, path: Path) -> dict[str, object]:
    try:
        raw = json.loads(path.read_text(encoding="utf-8-sig") or "{}")
    except FileNotFoundError:
        config_error(f"config file not found: {path}")
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        config_error(f"cannot read config {path}: {exc}")
    if not isinstance(raw, dict):
        config_error(f"config {path}: expected a JSON object")
    actions = {action.dest: action for action in parser._actions if action.dest not in COMMAND_LINE_ONLY}
    actions.pop("help", None)
    values: dict[str, object] = {}
    for key, value in raw.items():
        dest = str(key).strip().lstrip("-").replace("-", "_")
        if dest.startswith("_") or str(key).startswith("//"):
            continue  # comments, e.g. "_note" or "//"
        if dest not in actions:
            config_error(f"config {path}: unknown setting \"{key}\"")
        try:
            values[dest] = config_value(actions[dest], str(key), value)
        except ValueError as exc:
            config_error(f"config {path}: {exc}")
    return values


def settings_as_json(args: argparse.Namespace, parser: argparse.ArgumentParser, redact: bool = True) -> dict[str, object]:
    """Settings by option name, as a config file would hold them."""
    result: dict[str, object] = {}
    for action in parser._actions:
        dest = action.dest
        if dest in COMMAND_LINE_ONLY or dest == "help":
            continue
        value = getattr(args, dest)
        if isinstance(value, Path):
            value = str(value)
        elif isinstance(value, tuple):
            value = f"{value[0]}:{value[1]}"
        if redact and dest in SECRET_OPTIONS and value:
            value = "(set)"
        result[dest] = value
    return result


def resolve_http_api_key(args: argparse.Namespace) -> tuple[str, str]:
    """Return (key, where it came from); creates the key file with a random key when needed."""
    if args.http_api_key:
        return args.http_api_key, "config"
    path: Path = args.http_api_key_file
    try:
        key = path.read_text(encoding="utf-8-sig").strip()
    except FileNotFoundError:
        key = ""
    if not key:
        key = secrets.token_urlsafe(32)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(key + "\n", encoding="utf-8")
        return key, "generated"
    return key, "file"


def write_json_file(path: Path, data: dict[str, object]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")
    os.replace(temp, path)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = build_parser()
    pre, _ = parser.parse_known_args(argv)
    if pre.config is not None:
        parser.set_defaults(**load_config(parser, pre.config))
    args = parser.parse_args(argv)
    base_dir = args.config.resolve().parent if args.config is not None else DEFAULT_CONFIG_DIR
    if args.runtime_file is None:
        args.runtime_file = base_dir / "server.runtime.json"
    if args.http_api_key_file is None:
        args.http_api_key_file = base_dir / "http_api_key.txt"
    args.settings = settings_as_json(args, parser)
    if args.steamvr_driver_package is None:
        args.steamvr_driver_package = DRIVER_DIR / "build" / "utk_wifi_tracker"
    args.log_dir = REPO_ROOT / (args.log_dir if args.log_dir is not None else "logs")
    if args.background:
        args.console_echo = False
    return args


def default_settings() -> dict[str, object]:
    parser = build_parser()
    return settings_as_json(parser.parse_args([]), parser)


class EventLog:
    def __init__(
        self,
        path: Path | None,
        console_recv_limit: int = -1,
        flush_each_write: bool = True,
        debug: bool = False,
        console_echo: bool = True,
        max_bytes: int = 0,
    ) -> None:
        self._path = path
        self._file: TextIO | None = None
        self._console_recv_limit = console_recv_limit
        self._console_recv_count = 0
        self._flush_each_write = flush_each_write
        self.debug_enabled = debug
        self._console_echo = console_echo
        self._max_bytes = max_bytes
        self._file_bytes = 0
        if path:
            path.parent.mkdir(parents=True, exist_ok=True)
            self._file = path.open("a", encoding="utf-8")
            self._file_bytes = self._file.tell()

    def _next_part_path(self) -> Path:
        assert self._path is not None
        index = 1
        while True:
            candidate = self._path.with_name(f"{self._path.name}.{index}")
            if not candidate.exists():
                return candidate
            index += 1

    def _rotate(self) -> None:
        # The active path stays the same (the GUI tails the file named by --out);
        # the full file becomes the next numbered part. Parts are never deleted here:
        # removing old runs is the app's log rotation setting.
        assert self._file is not None and self._path is not None
        self._file.close()
        try:
            os.replace(self._path, self._next_part_path())
        except OSError:
            # Another process holds the file without delete sharing: keep appending
            # to it and try again after another max_bytes.
            pass
        self._file = self._path.open("a", encoding="utf-8")
        self._file_bytes = 0

    def debug(self, event: dict[str, object]) -> None:
        """Write an event only when --debug-log is enabled."""
        if self.debug_enabled:
            self.write(event)

    def write(self, event: dict[str, object]) -> None:
        event = {"time_ns": time.time_ns(), **event}
        if not self.debug_enabled:
            # Raw bytes are only useful for protocol captures.
            event.pop("preview_hex", None)
            event.pop("payload_hex", None)
        line = json.dumps(event, separators=(",", ":"))
        should_print = self._console_echo
        if should_print and event.get("event") == "recv" and self._console_recv_limit >= 0:
            self._console_recv_count += 1
            should_print = self._console_recv_count <= self._console_recv_limit
        if should_print:
            print(line, flush=True)
        if self._file:
            self._file.write(line + "\n")
            self._file_bytes += len(line) + 1
            if self._flush_each_write:
                self._file.flush()
            if self._max_bytes > 0 and self._file_bytes >= self._max_bytes:
                self._rotate()

    def close(self) -> None:
        if self._file:
            self._file.flush()
            self._file.close()


def tune_socket(sock: socket.socket) -> None:
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)


def build_slot(payload: str, slot_size: int) -> bytes:
    raw = payload.encode("ascii")
    if len(raw) > 255:
        raise ValueError(f"ACK payload too long: {payload!r}")
    frame = b"\x01" + bytes([len(raw)]) + raw
    if len(frame) > slot_size:
        raise ValueError(f"ACK frame larger than slot: {payload!r}")
    return frame + (b"\x00" * (slot_size - len(frame)))


def iter_ascii_control_slots(data: bytes):
    cursor = 0
    while cursor + 2 <= len(data):
        if data[cursor] == 0x01:
            length = data[cursor + 1]
            end = cursor + 2 + length
            if 0 < length <= 0x7E and end <= len(data):
                raw = data[cursor + 2 : end]
                try:
                    text = raw.decode("ascii")
                except UnicodeDecodeError:
                    text = ""
                if text and all(0x20 <= ord(ch) <= 0x7E for ch in text):
                    yield text
                    cursor += 0x80 if cursor + 0x80 <= len(data) else end
                    continue
        cursor += 0x80 if cursor % 0x80 == 0 and cursor + 0x80 <= len(data) else 1


def control_command_family(command: str) -> str:
    upper = command.upper()
    if upper.startswith(("ATS", "ACF", "NAI")):
        return "settime"
    if upper.startswith(("APS", "APF", "ATM", "ATM1")):
        return "setpower"
    if upper.startswith(("ANI", "ATW", "FW", "PAS", "WC", "WH", "WS")):
        return "wifi_control"
    return "other"


# Tracker identity replies (serials, hardware, firmware) read by the GUI device list.
IDENTITY_COMMAND_PREFIXES = ("recv:NADS", "recv:NASS", "recv:NAPI", "recv:NAV")


class Scheme5ControlObserver:
    def __init__(self) -> None:
        self._peers: dict[str, dict[str, object]] = defaultdict(self._new_peer_state)

    @staticmethod
    def _new_peer_state() -> dict[str, object]:
        return {
            "tcp_connected": False,
            "tcp_connected_count": 0,
            "tcp_disconnect_count": 0,
            "tcp_recv_count": 0,
            "tcp_control_frames_total": 0,
            "tcp_control_commands": {},
            "tcp_control_families": {},
            "wifi_info_ready_or_not_required": False,
            "settime_sent_or_observed": False,
            "setpower_sent_or_observed": False,
            "starttracker_sent_or_observed": False,
            "udp_enabled": False,
            "udp_datagrams_total": 0,
            "udp30_packets_total": 0,
            "raw_0225_udp_packets_total": 0,
            "compact_udp25_packets_total": 0,
            "udp_heartbeat_packets_total": 0,
            "raw_0225_tcp_frames": 0,
            "raw_0225_udp_frames": 0,
            "official_udp30_frames": 0,
            "last_tcp_port": None,
            "last_packet_class": None,
            "last_control_command": None,
            "last_tcp_connect_ns": None,
            "last_tcp_recv_ns": None,
            "last_udp_pose_ns": None,
            "tcp_keepalive_gap_ms": None,
            "last_update_ns": None,
        }

    @staticmethod
    def _age_ms(state: dict[str, object], key: str, now_ns: int) -> float | None:
        value = state.get(key)
        if value is None:
            return None
        return round((now_ns - int(value)) / 1_000_000.0, 3)

    @staticmethod
    def _readiness_phase(
        state: dict[str, object],
        last_tcp_recv_age_ms: float | None,
        last_udp_pose_age_ms: float | None,
    ) -> tuple[str, str | None]:
        tcp_connected = bool(state["tcp_connected"])
        tcp_control_seen = int(state["tcp_control_frames_total"]) > 0
        settime_seen = bool(state["settime_sent_or_observed"])
        setpower_seen = bool(state["setpower_sent_or_observed"])
        wifi_seen = bool(state["wifi_info_ready_or_not_required"])
        udp_seen = bool(state["udp_enabled"])
        tcp_fresh = last_tcp_recv_age_ms is not None and last_tcp_recv_age_ms <= 2_000.0
        udp_fresh = last_udp_pose_age_ms is not None and last_udp_pose_age_ms <= 250.0

        if not tcp_connected:
            return "tcp_disconnected", "tcp_9005_not_connected"
        if not tcp_control_seen:
            return "tcp_connected_wait_control", "no_tcp_control_frames_observed"
        if not settime_seen:
            return "tcp_control_seen_wait_settime", "settime_not_observed"
        if not (setpower_seen or wifi_seen):
            return "tcp_control_seen_wait_udp_ready_edge", "setpower_or_wifi_control_not_observed"
        if udp_seen and udp_fresh:
            return "udp_pose_active", None
        if tcp_fresh and not udp_seen:
            return "tcp_alive_udp_absent", "no_udp_pose_datagrams_observed"
        if tcp_fresh and last_udp_pose_age_ms is not None and not udp_fresh:
            return "tcp_alive_udp_stale", "udp_pose_stale"
        if not tcp_fresh:
            return "tcp_control_stale", "tcp_recv_stale"
        return "tcp_control_ready_wait_udp", "udp_pose_not_fresh"

    def observe_tcp_connect(self, peer: str, port: int, now_ns: int) -> None:
        state = self._peers[peer]
        state["last_tcp_port"] = port
        state["last_update_ns"] = now_ns
        if port == 9005:
            state["tcp_connected"] = True
            state["tcp_connected_count"] = int(state["tcp_connected_count"]) + 1
            state["last_tcp_connect_ns"] = now_ns

    def observe_tcp_disconnect(self, peer: str, port: int, now_ns: int) -> None:
        state = self._peers[peer]
        state["last_update_ns"] = now_ns
        if port == 9005:
            state["tcp_connected"] = False
            state["tcp_disconnect_count"] = int(state["tcp_disconnect_count"]) + 1

    def observe_tcp_recv(self, peer: str, port: int, data: bytes, now_ns: int) -> None:
        state = self._peers[peer]
        state["last_tcp_port"] = port
        state["last_update_ns"] = now_ns
        if port != 9005:
            return
        last_tcp_recv_ns = state.get("last_tcp_recv_ns")
        if last_tcp_recv_ns is not None:
            state["tcp_keepalive_gap_ms"] = round((now_ns - int(last_tcp_recv_ns)) / 1_000_000.0, 3)
        state["last_tcp_recv_ns"] = now_ns
        state["tcp_recv_count"] = int(state["tcp_recv_count"]) + 1
        for command in iter_ascii_control_slots(data):
            self.observe_control_command(peer, command, "recv", now_ns)

    def observe_control_command(self, peer: str, command: str, direction: str, now_ns: int) -> None:
        state = self._peers[peer]
        family = control_command_family(command)
        commands = state["tcp_control_commands"]
        assert isinstance(commands, dict)
        families = state["tcp_control_families"]
        assert isinstance(families, dict)
        key = f"{direction}:{command}"
        commands[key] = int(commands.get(key, 0)) + 1
        family_key = f"{direction}:{family}"
        families[family_key] = int(families.get(family_key, 0)) + 1
        state["tcp_control_frames_total"] = int(state["tcp_control_frames_total"]) + 1
        state["last_control_command"] = command
        state["last_update_ns"] = now_ns
        if family == "settime":
            state["settime_sent_or_observed"] = True
        elif family == "setpower":
            state["setpower_sent_or_observed"] = True
        elif family == "wifi_control":
            state["wifi_info_ready_or_not_required"] = True
        if command.upper().startswith(("STARTTRACKER", "START_TRACKER")):
            state["starttracker_sent_or_observed"] = True

    def observe_pose_stats(
        self,
        peer: str,
        stats: dict[str, object],
        packet_class: str | None,
        now_ns: int,
    ) -> None:
        state = self._peers[peer]
        source_frames = stats.get("source_frames", {})
        if not isinstance(source_frames, dict):
            source_frames = {}
        state["raw_0225_tcp_frames"] = int(state["raw_0225_tcp_frames"]) + int(source_frames.get("raw_0225_tcp", 0))
        state["raw_0225_udp_frames"] = int(state["raw_0225_udp_frames"]) + int(source_frames.get("raw_0225_udp", 0))
        state["official_udp30_frames"] = int(state["official_udp30_frames"]) + int(source_frames.get("official_udp30", 0))
        if packet_class is not None:
            state["udp_datagrams_total"] = int(state["udp_datagrams_total"]) + 1
            state["last_packet_class"] = packet_class
            if packet_class == "official_udp30":
                state["udp30_packets_total"] = int(state["udp30_packets_total"]) + 1
            elif packet_class == "raw_0225":
                state["raw_0225_udp_packets_total"] = int(state["raw_0225_udp_packets_total"]) + 1
            elif packet_class == "compact_udp25":
                state["compact_udp25_packets_total"] = int(state["compact_udp25_packets_total"]) + 1
            elif packet_class == "udp_heartbeat_8":
                state["udp_heartbeat_packets_total"] = int(state["udp_heartbeat_packets_total"]) + 1
        if int(stats.get("frames", 0)) > 0 and packet_class is not None:
            state["udp_enabled"] = True
            state["last_udp_pose_ns"] = now_ns
        state["last_update_ns"] = now_ns

    def prune_stale(self, now_ns: int, stale_seconds: float) -> None:
        # Each reconnect uses a new ephemeral source port, so disconnected peer:port
        # entries would otherwise pile up and be re-logged on every snapshot forever.
        if stale_seconds <= 0:
            return
        stale_ns = int(stale_seconds * 1_000_000_000)
        for peer in list(self._peers):
            state = self._peers[peer]
            if state["tcp_connected"]:
                continue
            last_update_ns = state.get("last_update_ns")
            if last_update_ns is None or now_ns - int(last_update_ns) > stale_ns:
                del self._peers[peer]

    def snapshots(
        self,
        now_ns: int,
        stale_seconds: float = 0,
        detailed: bool = True,
    ) -> list[dict[str, object]]:
        self.prune_stale(now_ns, stale_seconds)
        events = []
        for peer in sorted(self._peers):
            state = self._peers[peer]
            last_update_age_ms = self._age_ms(state, "last_update_ns", now_ns)
            last_tcp_recv_age_ms = self._age_ms(state, "last_tcp_recv_ns", now_ns)
            last_udp_pose_age_ms = self._age_ms(state, "last_udp_pose_ns", now_ns)
            readiness_phase, readiness_blocker = self._readiness_phase(
                state,
                last_tcp_recv_age_ms,
                last_udp_pose_age_ms,
            )
            if not detailed:
                # Only what the GUI device list reads (state, ages, identity replies).
                commands = state["tcp_control_commands"]
                assert isinstance(commands, dict)
                events.append(
                    {
                        "event": "scheme5_control_state",
                        "peer": peer,
                        "readiness_phase": readiness_phase,
                        "readiness_blocker": readiness_blocker,
                        "tcp_connected": state["tcp_connected"],
                        "last_tcp_port": state["last_tcp_port"],
                        "last_control_command": state["last_control_command"],
                        "tcp_control_commands": {
                            key: count for key, count in commands.items() if key.startswith(IDENTITY_COMMAND_PREFIXES)
                        },
                        "last_tcp_recv_age_ms": last_tcp_recv_age_ms,
                        "last_udp_pose_age_ms": last_udp_pose_age_ms,
                    }
                )
                continue
            events.append(
                {
                    "event": "scheme5_control_state",
                    "peer": peer,
                    "properties_ready": False,
                    "hmd_ip_ready": False,
                    "readiness_phase": readiness_phase,
                    "readiness_blocker": readiness_blocker,
                    **state,
                    "last_update_age_ms": last_update_age_ms,
                    "last_tcp_recv_age_ms": last_tcp_recv_age_ms,
                    "last_udp_pose_age_ms": last_udp_pose_age_ms,
                }
            )
        return events


def iter_0225_frames_from_stream(buffer: bytearray, data: bytes):
    buffer.extend(data)
    while True:
        start = buffer.find(b"\x02\x25")
        if start < 0:
            # Keep one byte in case the next recv starts with 0x25.
            del buffer[:-1]
            return
        if start > 0:
            del buffer[:start]
        if len(buffer) < 128:
            return
        frame = bytes(buffer[:128])
        del buffer[:128]
        yield frame


def official_udp30_to_0225_frame(packet: bytes) -> bytes | None:
    """Convert the official 0x30 UDP wrapper into the existing inner pose frame."""
    if len(packet) != 0x80 or len(packet) <= 0x2A or packet[5] != 0x30:
        return None
    frame = bytearray(0x80)
    frame[0:2] = b"\x02\x25"
    frame[2] = packet[6]
    frame[3] = packet[7]
    frame[4:0x2A] = packet[8:0x2E]
    return bytes(frame)


def compact_udp25_to_0225_frame(packet: bytes) -> bytes | None:
    """Convert the 43-byte device-side UDP 0x25 compact pose into a 02 25 frame."""
    if len(packet) != 43 or packet[5] != 0x25:
        return None
    frame = bytearray(0x80)
    frame[0] = 0x02
    frame[1:39] = packet[5:43]
    return bytes(frame)


def classify_pose_packet(data: bytes) -> str:
    if len(data) >= 2 and data[0:2] == b"\x02\x25":
        return "raw_0225"
    if official_udp30_to_0225_frame(data) is not None:
        return "official_udp30"
    if compact_udp25_to_0225_frame(data) is not None:
        return "compact_udp25"
    if len(data) == 8 and data[4:6] == b"\x00\x02":
        return "udp_heartbeat_8"
    return "unknown"


def iter_pose_frames_from_datagram(data: bytes):
    converted = official_udp30_to_0225_frame(data)
    if converted is not None:
        yield converted, "official_udp30"
        return
    converted = compact_udp25_to_0225_frame(data)
    if converted is not None:
        yield converted, "compact_udp25"
        return
    cursor = 0
    while True:
        start = data.find(b"\x02\x25", cursor)
        if start < 0:
            return
        if start + 128 <= len(data):
            yield data[start : start + 128], "raw_0225_udp"
            cursor = start + 128
        else:
            return


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return math.nan
    ordered = sorted(values)
    return ordered[int((len(ordered) - 1) * pct)]


def half_float(frame: bytes, offset: int) -> float:
    return struct.unpack("<e", frame[offset : offset + 2])[0]


def quat_norm(q: tuple[float, float, float, float]) -> float:
    return sum(v * v for v in q) ** 0.5


def status_name_from_nibble(status_nibble: int) -> str:
    if status_nibble in (0x02, 0x04):
        return "valid_position"
    if status_nibble == 0x03:
        return "invalid_position"
    return "unknown"


BATTERY_RESEND_NS = 5_000_000_000


def battery_percent_from_frame(frame: bytes) -> int | None:
    """Battery % carried by status frames.

    Frames whose type byte (frame[3]) has bit 7 clear are status frames sent about
    twice a second; (type & 0x7F) * 2 is the battery level in 2 % steps
    (0x27 -> 78 %, 0x32 -> 100 %). See docs/battery_research.md.
    """
    if len(frame) < 4:
        return None
    flags = frame[3]
    if flags & 0x80:
        return None
    percent = (flags & 0x7F) * 2
    return percent if percent <= 100 else None


SERIAL_ENVELOPE_MAGIC = b"UTKS"
SERIAL_ENVELOPE_VERSION = 1
_SAFE_SERIAL = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


def is_safe_serial(serial: str) -> bool:
    # SteamVR uses the serial as a device key and in file names.
    return bool(_SAFE_SERIAL.match(serial))


def build_serial_envelope(serial: str, inner: bytes) -> bytes:
    """UTKS envelope: magic, version, serial length, ASCII serial, then the inner UTKP/UTKB/JSON packet."""
    raw = serial.encode("ascii")
    return struct.pack("<4sBB", SERIAL_ENVELOPE_MAGIC, SERIAL_ENVELOPE_VERSION, len(raw)) + raw + inner


def flags_label(flags: int) -> str:
    if flags == 0x80:
        return "normal_stream"
    if flags == 0x81:
        return "peripheral_status_bit0_invalid_observed"
    if flags == 0x30:
        return "checkpoint_internal_0x60"
    if flags == 0x31:
        return "checkpoint_internal_0x62"
    return "unknown"


def parse_pose_frame(
    frame: bytes,
    event_time_ns: int,
    peer: str,
    device_time_ticks: int,
    minimal_payload: bool,
) -> dict[str, object] | None:
    x, y, z = struct.unpack("<fff", frame[4:16])
    q = (
        half_float(frame, 16),
        half_float(frame, 18),
        half_float(frame, 20),
        half_float(frame, 22),
    )
    h24 = half_float(frame, 24)
    h26 = half_float(frame, 26)
    h28 = half_float(frame, 28)
    h30 = half_float(frame, 30)
    h32 = half_float(frame, 32)
    h34 = half_float(frame, 34)
    u36 = struct.unpack("<H", frame[36:38])[0]
    u38 = struct.unpack("<H", frame[38:40])[0]
    u38_lo = u38 & 0xFF
    status_nibble = u38_lo & 0x0F
    payload: dict[str, object] = {
        "time_ns": event_time_ns,
        "seq": frame[2],
        "x": x,
        "y": y,
        "z": z,
        "qx": q[0],
        "qy": q[1],
        "qz": q[2],
        "qw": q[3],
        "vx_raw": h24,
        "vy_raw": h26,
        "vz_raw": h28,
        "wx_raw": h30,
        "wy_raw": h32,
        "wz_raw": h34,
        "device_time": u36,
        "device_time_ticks": device_time_ticks,
        "pose_status": status_nibble,
    }
    if minimal_payload:
        return payload

    u38_hi = (u38 >> 8) & 0xFF
    flags = frame[3]
    flags_bit7 = (flags >> 7) & 1
    flags_bit6 = (flags >> 6) & 1
    flags_low6 = flags & 0x3F
    state_u40 = struct.unpack("<H", frame[40:42])[0]
    position_valid_by_tail38 = status_nibble in (0x02, 0x04)
    position_invalid_by_tail38 = status_nibble == 0x03
    payload.update(
        {
            "source": "utk_9005_0225",
            "peer": peer,
            "qnorm": quat_norm(q),
            "flags": flags,
            "peripheral_flag_raw": flags,
            "flags_label": flags_label(flags),
            "flags_bit7_peripheral_status": bool(flags_bit7),
            "flags_bit6_internal": bool(flags_bit6),
            "flags_low6": flags_low6,
            "flags_internal_value": flags_low6 * 2 if not flags_bit7 else None,
            "tail36_raw": u36,
            "tail38_raw": u38,
            "tail38_hi": u38_hi,
            "tail38_hi_raw": u38_hi,
            "tail38_lo": u38_lo,
            "tail38_status_byte": u38_lo,
            "tail38_status_hi_nibble": (u38_lo >> 4) & 0x0F,
            "pose_timestamp_index": u36,
            "position_valid_by_tail38": position_valid_by_tail38,
            "body_state_raw": state_u40,
            "status_nibble": status_nibble,
            "pose_status_raw": u38_lo,
            "status_name": status_name_from_nibble(status_nibble),
            "position_invalid_by_tail38": position_invalid_by_tail38,
            "u36": u36,
            "device_time_u16": u36,
            "u38": u38,
            "u38_hi": u38_hi,
            "u38_lo": u38_lo,
            "state_u40": state_u40,
            "h24": h24,
            "h26": h26,
            "h28": h28,
            "h30": h30,
            "h32": h32,
            "h34": h34,
            "u40": state_u40,
        }
    )
    return payload


@dataclass
class PeerTimeMapper:
    """Track a peer's wrapped 16-bit device time and estimate PC pose time."""

    reset_count: int = 0
    rejected_sample_count: int = 0
    pose_time_outlier_count: int = 0
    last_peer: str = ""
    last_u16: int | None = None
    unwrapped_ticks: int = 0
    last_anchor_ticks: int | None = None
    last_anchor_time_ns: int | None = None
    ns_per_tick: float = 10_000.0
    last_rejected_reason: str = ""

    def reset_for_peer(self, peer: str) -> None:
        if self.last_peer == peer:
            return
        if self.last_peer:
            self.reset_count += 1
        self.last_peer = peer
        self.last_u16 = None
        self.unwrapped_ticks = 0
        self.last_anchor_ticks = None
        self.last_anchor_time_ns = None
        self.ns_per_tick = 10_000.0
        self.last_rejected_reason = "peer_changed"

    def unwrap(self, value: int) -> int:
        value &= 0xFFFF
        if self.last_u16 is None:
            self.last_u16 = value
            self.unwrapped_ticks = value
            return self.unwrapped_ticks
        delta = (value - self.last_u16) & 0xFFFF
        if delta > 0x8000:
            delta -= 0x10000
        self.unwrapped_ticks += delta
        self.last_u16 = value
        return self.unwrapped_ticks

    def update_anchor(self, latest_ticks: int, recv_time_ns: int) -> None:
        self.last_rejected_reason = ""
        if self.last_anchor_ticks is not None and self.last_anchor_time_ns is not None:
            tick_delta = latest_ticks - self.last_anchor_ticks
            time_delta_ns = recv_time_ns - self.last_anchor_time_ns
            if time_delta_ns > 500_000_000:
                self.reset_count += 1
                self.last_anchor_ticks = latest_ticks
                self.last_anchor_time_ns = recv_time_ns
                self.last_rejected_reason = "long_gap_reset"
                return
            if tick_delta > 0 and 1_000_000 <= time_delta_ns <= 250_000_000:
                sample_ns_per_tick = time_delta_ns / tick_delta
                if 5_000.0 <= sample_ns_per_tick <= 20_000.0:
                    self.ns_per_tick = (self.ns_per_tick * 0.90) + (sample_ns_per_tick * 0.10)
                else:
                    self.rejected_sample_count += 1
                    self.last_rejected_reason = "bad_ns_per_tick"
            elif tick_delta <= 0 or time_delta_ns < 0:
                self.rejected_sample_count += 1
                self.last_rejected_reason = "non_monotonic_anchor"
        self.last_anchor_ticks = latest_ticks
        self.last_anchor_time_ns = recv_time_ns

    def estimate_pose_time_ns(self, ticks: int, latest_ticks: int, recv_time_ns: int) -> int:
        age_ticks = max(0, latest_ticks - ticks)
        estimated_ns = int(round(recv_time_ns - (age_ticks * self.ns_per_tick)))
        age_ns = recv_time_ns - estimated_ns
        if age_ns < -10_000_000 or age_ns > 120_000_000:
            self.pose_time_outlier_count += 1
            self.last_rejected_reason = "pose_age_outlier"
            clamped_age_ns = min(max(age_ns, 0), 120_000_000)
            return recv_time_ns - clamped_age_ns
        return estimated_ns

    def counters_snapshot(self) -> dict[str, object]:
        return {
            "time_mapper_reset_count": self.reset_count,
            "time_mapper_rejected_sample_count": self.rejected_sample_count,
            "pose_time_outlier_count": self.pose_time_outlier_count,
            "device_time_ns_per_tick": round(self.ns_per_tick, 3),
            "time_mapper_last_rejected_reason": self.last_rejected_reason or None,
        }


@dataclass
class PeerLatencyWindow:
    recv_count: int = 0
    frame_count: int = 0
    valid_frame_count: int = 0
    invalid_frame_count: int = 0
    udp_send_count: int = 0
    skipped_burst_count: int = 0
    paced_scheduled_count: int = 0
    paced_dropped_count: int = 0
    last_recv_time_ns: int | None = None
    last_udp_send_time_ns: int | None = None
    recv_intervals_ms: deque[float] = None  # type: ignore[assignment]
    udp_intervals_ms: deque[float] = None  # type: ignore[assignment]
    burst_sizes: deque[int] = None  # type: ignore[assignment]
    estimated_pose_ages_ms: deque[float] = None  # type: ignore[assignment]
    paced_delays_ms: deque[float] = None  # type: ignore[assignment]

    def __post_init__(self) -> None:
        self.recv_intervals_ms = deque(maxlen=4096)
        self.udp_intervals_ms = deque(maxlen=4096)
        self.burst_sizes = deque(maxlen=4096)
        self.estimated_pose_ages_ms = deque(maxlen=4096)
        self.paced_delays_ms = deque(maxlen=4096)
        self.time_mapper_reset_count = 0
        self.time_mapper_rejected_sample_count = 0
        self.pose_time_outlier_count = 0
        self.last_time_mapper_reason: str | None = None
        self.device_time_ns_per_tick: float | None = None
        self.source_frame_counts: defaultdict[str, int] = defaultdict(int)
        self.pose_status_counts: defaultdict[str, int] = defaultdict(int)
        self.peripheral_flag_counts: defaultdict[str, int] = defaultdict(int)
        self.tail38_hi_counts: defaultdict[str, int] = defaultdict(int)
        # Latest battery % from status frames; kept across windows.
        self.battery_percent: int | None = None

    def observe_recv(self, recv_time_ns: int, stats: dict[str, object]) -> None:
        self.recv_count += 1
        self.frame_count += int(stats.get("frames", 0))
        self.valid_frame_count += int(stats.get("valid_frames", 0))
        self.invalid_frame_count += int(stats.get("invalid_frames", 0))
        source_frames = stats.get("source_frames", {})
        if isinstance(source_frames, dict):
            for source, count in source_frames.items():
                if isinstance(source, str) and isinstance(count, int):
                    self.source_frame_counts[source] += count
        for key, counter in (
            ("pose_status_counts", self.pose_status_counts),
            ("peripheral_flag_counts", self.peripheral_flag_counts),
            ("tail38_hi_counts", self.tail38_hi_counts),
        ):
            values = stats.get(key, {})
            if isinstance(values, dict):
                for value, count in values.items():
                    if isinstance(value, str) and isinstance(count, int):
                        counter[value] += count
        if stats.get("battery_percent") is not None:
            self.battery_percent = int(stats["battery_percent"])  # type: ignore[arg-type]
        self.burst_sizes.append(int(stats.get("frames", 0)))
        if self.last_recv_time_ns is not None:
            self.recv_intervals_ms.append((recv_time_ns - self.last_recv_time_ns) / 1_000_000.0)
        self.last_recv_time_ns = recv_time_ns

    def observe_udp_send(self, send_time_ns: int, estimated_pose_time_ns: int | None) -> None:
        self.udp_send_count += 1
        if self.last_udp_send_time_ns is not None:
            self.udp_intervals_ms.append((send_time_ns - self.last_udp_send_time_ns) / 1_000_000.0)
        self.last_udp_send_time_ns = send_time_ns
        if estimated_pose_time_ns is not None:
            self.estimated_pose_ages_ms.append((send_time_ns - estimated_pose_time_ns) / 1_000_000.0)

    def observe_skipped_burst(self, count: int) -> None:
        self.skipped_burst_count += count

    def observe_paced(self, scheduled: int, dropped: int, delays_ms: list[float]) -> None:
        self.paced_scheduled_count += scheduled
        self.paced_dropped_count += dropped
        self.paced_delays_ms.extend(delays_ms)

    def observe_time_mapper(self, mapper: PeerTimeMapper) -> None:
        self.time_mapper_reset_count = mapper.reset_count
        self.time_mapper_rejected_sample_count = mapper.rejected_sample_count
        self.pose_time_outlier_count = mapper.pose_time_outlier_count
        self.last_time_mapper_reason = mapper.last_rejected_reason or self.last_time_mapper_reason
        self.device_time_ns_per_tick = mapper.ns_per_tick

    def reset_window(self) -> None:
        self.recv_count = 0
        self.frame_count = 0
        self.valid_frame_count = 0
        self.invalid_frame_count = 0
        self.udp_send_count = 0
        self.skipped_burst_count = 0
        self.paced_scheduled_count = 0
        self.paced_dropped_count = 0
        self.recv_intervals_ms.clear()
        self.udp_intervals_ms.clear()
        self.burst_sizes.clear()
        self.estimated_pose_ages_ms.clear()
        self.paced_delays_ms.clear()
        self.source_frame_counts.clear()
        self.pose_status_counts.clear()
        self.peripheral_flag_counts.clear()
        self.tail38_hi_counts.clear()

    def compact_snapshot(self, peer: str, now_ns: int) -> dict[str, object]:
        # Only what the GUI device list reads.
        return {
            "event": "latency_stats",
            "peer": peer,
            "frame_count": self.frame_count,
            "valid_frame_count": self.valid_frame_count,
            "pose_status_counts": dict(sorted(self.pose_status_counts.items())),
            "battery_percent": self.battery_percent,
            "last_recv_age_ms": (
                round((now_ns - self.last_recv_time_ns) / 1_000_000.0, 3)
                if self.last_recv_time_ns is not None
                else None
            ),
        }

    def snapshot(self, peer: str, now_ns: int, window_seconds: float) -> dict[str, object]:
        recv_intervals = list(self.recv_intervals_ms)
        udp_intervals = list(self.udp_intervals_ms)
        bursts = list(self.burst_sizes)
        pose_ages = list(self.estimated_pose_ages_ms)
        paced_delays = list(self.paced_delays_ms)
        return {
            "event": "latency_stats",
            "peer": peer,
            "window_seconds": round(window_seconds, 3),
            "recv_count": self.recv_count,
            "frame_count": self.frame_count,
            "valid_frame_count": self.valid_frame_count,
            "invalid_frame_count": self.invalid_frame_count,
            "raw_0225_tcp_frames": self.source_frame_counts.get("raw_0225_tcp", 0),
            "raw_0225_udp_frames": self.source_frame_counts.get("raw_0225_udp", 0),
            "official_udp30_frames": self.source_frame_counts.get("official_udp30", 0),
            "compact_udp25_frames": self.source_frame_counts.get("compact_udp25", 0),
            "source_frame_counts": dict(sorted(self.source_frame_counts.items())),
            "pose_status_counts": dict(sorted(self.pose_status_counts.items())),
            "peripheral_flag_counts": dict(sorted(self.peripheral_flag_counts.items())),
            "tail38_hi_counts": dict(sorted(self.tail38_hi_counts.items())),
            "udp_send_count": self.udp_send_count,
            "skipped_burst_count": self.skipped_burst_count,
            "paced_scheduled_count": self.paced_scheduled_count,
            "paced_dropped_count": self.paced_dropped_count,
            "time_mapper_reset_count": self.time_mapper_reset_count,
            "time_mapper_rejected_sample_count": self.time_mapper_rejected_sample_count,
            "pose_time_outlier_count": self.pose_time_outlier_count,
            "time_mapper_last_rejected_reason": self.last_time_mapper_reason,
            "device_time_ns_per_tick": round(self.device_time_ns_per_tick, 3)
            if self.device_time_ns_per_tick is not None
            else None,
            "recv_interval_ms_p50": round(percentile(recv_intervals, 0.50), 3) if recv_intervals else None,
            "recv_interval_ms_p90": round(percentile(recv_intervals, 0.90), 3) if recv_intervals else None,
            "recv_interval_ms_p99": round(percentile(recv_intervals, 0.99), 3) if recv_intervals else None,
            "udp_interval_ms_p50": round(percentile(udp_intervals, 0.50), 3) if udp_intervals else None,
            "udp_interval_ms_p90": round(percentile(udp_intervals, 0.90), 3) if udp_intervals else None,
            "udp_interval_ms_p99": round(percentile(udp_intervals, 0.99), 3) if udp_intervals else None,
            "frames_per_recv_p50": round(percentile([float(value) for value in bursts], 0.50), 3) if bursts else None,
            "frames_per_recv_p90": round(percentile([float(value) for value in bursts], 0.90), 3) if bursts else None,
            "frames_per_recv_max": max(bursts) if bursts else None,
            "pose_age_ms_p50": round(percentile(pose_ages, 0.50), 3) if pose_ages else None,
            "pose_age_ms_p90": round(percentile(pose_ages, 0.90), 3) if pose_ages else None,
            "pose_age_ms_p99": round(percentile(pose_ages, 0.99), 3) if pose_ages else None,
            "paced_delay_ms_p50": round(percentile(paced_delays, 0.50), 3) if paced_delays else None,
            "paced_delay_ms_p90": round(percentile(paced_delays, 0.90), 3) if paced_delays else None,
            "paced_delay_ms_p99": round(percentile(paced_delays, 0.99), 3) if paced_delays else None,
            "battery_percent": self.battery_percent,
            "last_recv_age_ms": (
                round((now_ns - self.last_recv_time_ns) / 1_000_000.0, 3)
                if self.last_recv_time_ns is not None
                else None
            ),
        }


class PoseForwarder:
    def __init__(
        self,
        serial_route: tuple[str, int] | None,
        include_zero: bool,
        peer_ip: str = "",
        burst_mode: str = "all",
        minimal_payload: bool = False,
        paced_max_delay_ms: float = 30.0,
        paced_target_hz: float = 60.0,
        paced_backlog_collapse_ms: float = 8.0,
        forward_format: str = "json",
    ) -> None:
        # peer_ip -> tracker serial (from NADS<serial> on the control channel)
        self._serials: dict[str, str] = {}
        # Every tracker goes to this one SteamVR driver port, tagged with its serial.
        self._serial_route = serial_route
        self._include_zero = include_zero
        self._peer_ip = peer_ip.strip()
        self._burst_mode = burst_mode
        self._minimal_payload = minimal_payload
        self._forward_format = forward_format
        self._paced_max_delay_ms = max(0.0, paced_max_delay_ms)
        self._paced_target_hz = max(0.0, paced_target_hz)
        self._paced_backlog_collapse_ms = max(0.0, paced_backlog_collapse_ms)
        self._paced_next_send_ns: dict[str, int] = {}
        self._sock: socket.socket | None = None
        self._time_mappers: dict[str, PeerTimeMapper] = {}
        self._latency_windows: dict[str, PeerLatencyWindow] = defaultdict(PeerLatencyWindow)
        self.forwarded = 0
        self.skipped_zero = 0
        self.battery_sent = 0
        # peer_ip -> (battery_percent, last_sent_monotonic_ns)
        self._battery: dict[str, tuple[int, int]] = {}
        self.skipped_burst = 0
        if serial_route:
            self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)

    @property
    def enabled(self) -> bool:
        return self._sock is not None and self._serial_route is not None

    def serial_for_peer(self, peer: str) -> str | None:
        return self._serials.get(peer.split(":", 1)[0])

    def ip_for_serial(self, serial: str) -> str | None:
        for ip, known in self._serials.items():
            if known == serial:
                return ip
        return None

    def target_for_peer(self, peer: str) -> tuple[str, int] | None:
        # Nothing is sent until the tracker's serial is known: the driver keys devices by it.
        if self._serial_route and peer.split(":", 1)[0] in self._serials:
            return self._serial_route
        return None

    def observe_identity(self, peer: str, data: bytes, buffer: bytearray) -> None:
        # Tracker serial (NADS<serial>) tags every packet sent to the SteamVR driver
        # in serial-route mode, so each tracker becomes the device with its own SN.
        buffer.extend(data)
        while len(buffer) >= 2:
            if buffer[0] != 1 or not 0 < buffer[1] <= 126:
                del buffer[0]
                continue
            length = buffer[1]
            if len(buffer) < length + 2:
                break
            command = bytes(buffer[2:2 + length]).decode("ascii", errors="replace")
            del buffer[:length + 2]
            if command.startswith("NADS") and is_safe_serial(command[4:]):
                ip = peer.split(":", 1)[0]
                serial = command[4:]
                for previous_ip in list(self._serials):
                    if self._serials[previous_ip] == serial:
                        del self._serials[previous_ip]
                self._serials[ip] = serial

    def forget_identity(self, peer_ip: str) -> None:
        self._serials.pop(peer_ip, None)

    def send_packet(self, packet: bytes, target: tuple[str, int], peer: str) -> bool:
        """Send one driver packet; in serial-route mode wrap it in the UTKS serial envelope."""
        assert self._sock is not None
        if self._serial_route:
            serial = self.serial_for_peer(peer)
            if not serial:
                return False
            packet = build_serial_envelope(serial, packet)
        self._sock.sendto(packet, target)
        return True

    @staticmethod
    def parse_frame_stats(frame: bytes) -> dict[str, int]:
        u38 = struct.unpack("<H", frame[38:40])[0]
        status_nibble = (u38 & 0xFF) & 0x0F
        peripheral_flag = frame[3]
        tail38_hi = (u38 >> 8) & 0xFF
        return {
            "valid_frames": 1 if status_nibble in (0x02, 0x04) else 0,
            "invalid_frames": 1 if status_nibble == 0x03 else 0,
            "pose_status": status_nibble,
            "peripheral_flag": peripheral_flag,
            "tail38_hi": tail38_hi,
        }

    def forward_frames(
        self,
        event_time_ns: int,
        peer: str,
        frames: list[tuple[bytes, str]],
    ) -> dict[str, object]:
        stats: dict[str, object] = {
            "frames": 0,
            "valid_frames": 0,
            "invalid_frames": 0,
            "source_frames": {},
            "pose_status_counts": {},
            "peripheral_flag_counts": {},
            "tail38_hi_counts": {},
        }
        peer_ip = peer.split(":", 1)[0]
        if self._peer_ip and peer_ip != self._peer_ip:
            return stats
        pending_payloads: list[tuple[dict[str, object], tuple[str, int], int]] = []
        latest_frame: bytes | None = None
        latest_source = ""
        latest_target: tuple[str, int] | None = None
        latest_ticks: int | None = None
        latest_skipped = 0
        time_mapper = self._time_mappers.setdefault(peer_ip, PeerTimeMapper())
        time_mapper.reset_for_peer(peer)

        for frame, source in frames:
            stats["frames"] = int(stats["frames"]) + 1
            source_frames = stats["source_frames"]
            assert isinstance(source_frames, dict)
            source_frames[source] = int(source_frames.get(source, 0)) + 1
            frame_stats = self.parse_frame_stats(frame)
            stats["valid_frames"] = int(stats["valid_frames"]) + frame_stats["valid_frames"]
            stats["invalid_frames"] = int(stats["invalid_frames"]) + frame_stats["invalid_frames"]
            for stats_key, value_key in (
                ("pose_status_counts", "pose_status"),
                ("peripheral_flag_counts", "peripheral_flag"),
                ("tail38_hi_counts", "tail38_hi"),
            ):
                counts = stats[stats_key]
                assert isinstance(counts, dict)
                value = int(frame_stats[value_key])
                label = f"0x{value:02x}"
                counts[label] = int(counts.get(label, 0)) + 1
            battery_percent = battery_percent_from_frame(frame)
            if battery_percent is not None:
                stats["battery_percent"] = battery_percent
                self.observe_battery(peer, battery_percent)
            x, y, z = struct.unpack("<fff", frame[4:16])
            if not self._include_zero and x == 0.0 and y == 0.0 and z == 0.0:
                self.skipped_zero += 1
                continue
            u36 = struct.unpack("<H", frame[36:38])[0]
            device_time_ticks = time_mapper.unwrap(u36)
            if not self.enabled:
                continue
            target = self.target_for_peer(peer)
            assert self._sock is not None
            if target is None:
                continue
            if self._burst_mode == "latest":
                if latest_frame is not None:
                    latest_skipped += 1
                latest_frame = frame
                latest_source = source
                latest_target = target
                latest_ticks = device_time_ticks
            else:
                payload = parse_pose_frame(
                    frame,
                    event_time_ns,
                    peer,
                    device_time_ticks,
                    self._minimal_payload,
                )
                if payload is not None:
                    payload["transport_source"] = source
                    pending_payloads.append((payload, target, device_time_ticks))

        if self._burst_mode == "latest" and latest_frame is not None and latest_target is not None and latest_ticks is not None:
            payload = parse_pose_frame(
                latest_frame,
                event_time_ns,
                peer,
                latest_ticks,
                self._minimal_payload,
            )
            if payload is not None:
                payload["transport_source"] = latest_source
                pending_payloads.append((payload, latest_target, latest_ticks))

        if pending_payloads:
            latest_ticks = pending_payloads[-1][2]
            time_mapper.update_anchor(latest_ticks, event_time_ns)
            for payload, _, ticks in pending_payloads:
                payload["pc_estimated_pose_time_ns"] = time_mapper.estimate_pose_time_ns(
                    ticks, latest_ticks, event_time_ns
                )
                payload["device_time_ns_per_tick"] = round(time_mapper.ns_per_tick, 3)
            self._latency_windows[peer].observe_time_mapper(time_mapper)
            if self._burst_mode == "latest":
                skipped = latest_skipped
                self.skipped_burst += skipped
                if skipped:
                    self._latency_windows[peer].observe_skipped_burst(skipped)
                latest_payload, latest_target, _ = pending_payloads[-1]
                self.send_pose_payload(latest_payload, latest_target, peer)
            elif self._burst_mode == "paced":
                self.schedule_paced_payloads(peer, pending_payloads, time_mapper, event_time_ns)
            else:
                for payload, payload_target, _ in pending_payloads:
                    self.send_pose_payload(payload, payload_target, peer)
        return stats

    def close(self) -> None:
        if self._sock:
            self._sock.close()

    @staticmethod
    def build_binary_pose_payload(payload: dict[str, object]) -> bytes:
        return struct.pack(
            "<4sBBHHQQq13f",
            b"UTKP",
            1,
            int(payload.get("seq", 0)) & 0xFF,
            int(payload.get("pose_status", 0)) & 0xFFFF,
            int(payload.get("device_time", 0)) & 0xFFFF,
            int(payload.get("time_ns", 0)) & 0xFFFFFFFFFFFFFFFF,
            int(payload.get("pc_estimated_pose_time_ns", 0)) & 0xFFFFFFFFFFFFFFFF,
            int(payload.get("device_time_ticks", 0)),
            float(payload.get("x", 0.0)),
            float(payload.get("y", 0.0)),
            float(payload.get("z", 0.0)),
            float(payload.get("qx", 0.0)),
            float(payload.get("qy", 0.0)),
            float(payload.get("qz", 0.0)),
            float(payload.get("qw", 1.0)),
            float(payload.get("vx_raw", 0.0)),
            float(payload.get("vy_raw", 0.0)),
            float(payload.get("vz_raw", 0.0)),
            float(payload.get("wx_raw", 0.0)),
            float(payload.get("wy_raw", 0.0)),
            float(payload.get("wz_raw", 0.0)),
        )

    @staticmethod
    def build_battery_packet(battery_percent: int, charging: bool = False) -> bytes:
        # 8 bytes: "UTKB", version, percent (0-100), flags (bit0 = charging), reserved.
        # Older drivers ignore it: it is neither a UTKP pose nor a JSON pose.
        return struct.pack("<4sBBBx", b"UTKB", 1, battery_percent & 0xFF, 0x01 if charging else 0x00)

    def observe_battery(self, peer: str, battery_percent: int) -> None:
        """Forward the tracker's battery level when it changes, and every few seconds."""
        if not self.enabled:
            return
        peer_ip = peer.split(":", 1)[0]
        now_ns = time.monotonic_ns()
        previous = self._battery.get(peer_ip)
        if previous is not None and previous[0] == battery_percent and now_ns - previous[1] < BATTERY_RESEND_NS:
            return
        target = self.target_for_peer(peer)
        if target is None or self._sock is None:
            return
        # The tracker stops charging while it is tracking, so charging is always false here.
        if not self.send_packet(self.build_battery_packet(battery_percent), target, peer):
            return
        self._battery[peer_ip] = (battery_percent, now_ns)
        self.battery_sent += 1

    def send_pose_payload(self, payload: dict[str, object], target: tuple[str, int], peer: str) -> None:
        assert self._sock is not None
        if self._forward_format == "binary":
            packet = self.build_binary_pose_payload(payload)
        else:
            packet = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        if not self.send_packet(packet, target, peer):
            return
        self.forwarded += 1
        if peer:
            self._latency_windows[peer].observe_udp_send(
                time.monotonic_ns(),
                int(payload["pc_estimated_pose_time_ns"]) if "pc_estimated_pose_time_ns" in payload else None,
            )

    def schedule_pose_payload(self, payload: dict[str, object], target: tuple[str, int], peer: str, delay_ms: float) -> None:
        if delay_ms <= 0:
            self.send_pose_payload(payload, target, peer)
            return
        loop = asyncio.get_running_loop()
        loop.call_later(delay_ms / 1000.0, self.send_pose_payload, payload, target, peer)

    def schedule_paced_payloads(
        self,
        peer: str,
        payloads: list[tuple[dict[str, object], tuple[str, int], int]],
        time_mapper: PeerTimeMapper,
        recv_time_ns: int,
    ) -> None:
        if not payloads:
            return

        target_interval_ns = 0
        if self._paced_target_hz > 0:
            target_interval_ns = int(round(1_000_000_000.0 / self._paced_target_hz))

        observed_interval_ns = 0
        if len(payloads) >= 2:
            tick_spans = [
                payloads[index][2] - payloads[index - 1][2]
                for index in range(1, len(payloads))
                if payloads[index][2] > payloads[index - 1][2]
            ]
            if tick_spans:
                observed_interval_ns = int(round(percentile([float(v) for v in tick_spans], 0.50) * time_mapper.ns_per_tick))

        interval_ns = max(target_interval_ns, observed_interval_ns, 1)
        max_delay_ns = int(round(self._paced_max_delay_ms * 1_000_000.0))
        keep_count = len(payloads)
        if max_delay_ns > 0:
            keep_count = min(keep_count, max(1, int(max_delay_ns // interval_ns) + 1))
        kept_payloads = payloads[-keep_count:]
        dropped = len(payloads) - len(kept_payloads)

        next_send_ns = self._paced_next_send_ns.get(peer, recv_time_ns)
        if next_send_ns < recv_time_ns:
            next_send_ns = recv_time_ns
        backlog_ns = max(0, next_send_ns - recv_time_ns)
        collapse_ns = int(round(self._paced_backlog_collapse_ms * 1_000_000.0))
        if collapse_ns > 0 and backlog_ns > collapse_ns:
            dropped += len(kept_payloads) - 1
            kept_payloads = kept_payloads[-1:]
            next_send_ns = recv_time_ns
        if max_delay_ns > 0 and next_send_ns - recv_time_ns > max_delay_ns:
            dropped += len(kept_payloads) - 1
            kept_payloads = kept_payloads[-1:]
            next_send_ns = recv_time_ns

        delays_ms: list[float] = []
        for payload, target, _ in kept_payloads:
            delay_ns = max(0, next_send_ns - recv_time_ns)
            if max_delay_ns > 0 and delay_ns > max_delay_ns:
                dropped += 1
                continue
            delay_ms = delay_ns / 1_000_000.0
            payload["paced_delay_ms"] = round(delay_ms, 3)
            payload["paced_target_hz"] = round(self._paced_target_hz, 3) if self._paced_target_hz > 0 else 0
            delays_ms.append(delay_ms)
            self.schedule_pose_payload(payload, target, peer, delay_ms)
            next_send_ns += interval_ns

        self._paced_next_send_ns[peer] = next_send_ns
        self._latency_windows[peer].observe_paced(len(delays_ms), dropped, delays_ms)

    def observe_recv_stats(self, peer: str, recv_time_ns: int, stats: dict[str, object]) -> None:
        if (
            int(stats.get("frames", 0)) <= 0
            and int(stats.get("valid_frames", 0)) <= 0
            and int(stats.get("invalid_frames", 0)) <= 0
        ):
            return
        self._latency_windows[peer].observe_recv(recv_time_ns, stats)

    def latency_snapshots(
        self,
        now_ns: int,
        window_seconds: float,
        stale_seconds: float = 0,
        detailed: bool = True,
    ) -> list[dict[str, object]]:
        snapshots = []
        if stale_seconds > 0:
            stale_ns = int(stale_seconds * 1_000_000_000)
            for peer in list(self._latency_windows):
                window = self._latency_windows[peer]
                last_ns = max(window.last_recv_time_ns or 0, window.last_udp_send_time_ns or 0)
                idle = window.recv_count == 0 and window.udp_send_count == 0
                if idle and now_ns - last_ns > stale_ns:
                    del self._latency_windows[peer]
        for peer in sorted(self._latency_windows):
            window = self._latency_windows[peer]
            if detailed:
                snapshots.append(window.snapshot(peer, now_ns, window_seconds))
            else:
                snapshots.append(window.compact_snapshot(peer, now_ns))
            window.reset_window()
        return snapshots

    def peek_latency_snapshots(self, now_ns: int) -> list[dict[str, object]]:
        """Compact per-peer stats without resetting the windows the stats log reports."""
        return [self._latency_windows[peer].compact_snapshot(peer, now_ns) for peer in sorted(self._latency_windows)]

    def forward_recv(self, event_time_ns: int, peer: str, data: bytes, stream_buffer: bytearray) -> dict[str, object]:
        frames = [(frame, "raw_0225_tcp") for frame in iter_0225_frames_from_stream(stream_buffer, data)]
        return self.forward_frames(event_time_ns, peer, frames)

    def forward_datagram(self, event_time_ns: int, peer: str, data: bytes) -> dict[str, object]:
        return self.forward_frames(event_time_ns, peer, list(iter_pose_frames_from_datagram(data)))


async def send_one_shot_control(
    writer: asyncio.StreamWriter,
    payload: str,
    slot_size: int,
    log: EventLog,
    control_observer: Scheme5ControlObserver,
    peer: str,
    preview_bytes: int,
    direction: str = "send_ui",
) -> None:
    frame = build_slot(payload, slot_size)
    writer.write(frame)
    await writer.drain()
    control_observer.observe_control_command(peer, payload, direction, time.monotonic_ns())
    log.write(
        {
            "event": "send_ui_control",
            "peer": peer,
            "port": 9005,
            "payload": payload,
            "bytes": len(frame),
            "preview_hex": frame[:preview_bytes].hex(" "),
        }
    )


# One-shot commands the control API can send to trackers.
# AHT1,1,1,1 is what VIVE Hub's TrackerOnWifi::Identify sends: the tracker blinks its LED.
CONTROL_API_COMMANDS = {
    "power_off": "APF",
    "apf": "APF",
    "identify": "AHT1,1,1,1",
}
# One AHT blink is easy to miss next to the tracker's normal connection blinking,
# so identify repeats it. A request may override the count and, for experiments,
# the four AHT values (VIVE Hub always sends 1,1,1,1; their meaning is not known).
IDENTIFY_DEFAULT_REPEAT = 3
IDENTIFY_MAX_REPEAT = 10
IDENTIFY_INTERVAL_SECONDS = 1.0
# asyncio keeps only weak references to tasks; hold repeats until they finish.
_background_tasks: set[asyncio.Task] = set()
_AHT_VALUES = re.compile(r"^\d{1,5}(,\d{1,5}){3}$")


def identify_command(request: dict) -> str | None:
    """The AHT command for an identify request, or None if its values are malformed."""
    values = request.get("aht")
    if values is None:
        return CONTROL_API_COMMANDS["identify"]
    values = str(values).replace(" ", "")
    if not _AHT_VALUES.match(values) or any(int(v) > 65535 for v in values.split(",")):
        return None
    return "AHT" + values


def identify_repeat(request: dict) -> int:
    try:
        repeat = int(request.get("repeat", IDENTIFY_DEFAULT_REPEAT))
    except (TypeError, ValueError):
        repeat = IDENTIFY_DEFAULT_REPEAT
    return max(1, min(IDENTIFY_MAX_REPEAT, repeat))


async def repeat_control(
    targets: list[tuple[str, str, asyncio.StreamWriter]],
    command: str,
    times: int,
    slot_size: int,
    log: EventLog,
    control_observer: Scheme5ControlObserver,
    preview_bytes: int,
) -> None:
    for _ in range(times):
        await asyncio.sleep(IDENTIFY_INTERVAL_SECONDS)
        for _target_ip, peer, target_writer in targets:
            if target_writer.is_closing():
                continue
            try:
                await send_one_shot_control(
                    target_writer, command, slot_size, log, control_observer, peer, preview_bytes
                )
            except (ConnectionError, OSError, RuntimeError):
                pass


_IDENTITY_FIELDS = (("recv:NADS", "TrackerSN"), ("recv:NASS", "DeviceSN"), ("recv:NAPI", "Hardware"), ("recv:NAV", "Firmware"))


def build_device_rows(
    control_snapshots: list[dict[str, object]],
    pose_snapshots: list[dict[str, object]],
) -> list[dict[str, object]]:
    """One row per tracker IP, with the columns the GUI device list shows.

    Mirrors what UTK-WiFiOnly-App.ps1 used to rebuild from the log, read from memory instead.
    """
    devices: dict[str, dict[str, object]] = {}
    online_ports: dict[str, set[str]] = defaultdict(set)
    seen_ports: dict[str, set[str]] = defaultdict(set)

    def device(peer: object) -> dict[str, object]:
        ip, _, port = str(peer).partition(":")
        if port:
            seen_ports[ip].add(port)
        return devices.setdefault(
            ip,
            {
                "IP": ip,
                "TcpPort": None,
                "State": "seen",
                "TrackerSN": "",
                "DeviceSN": "",
                "Hardware": "",
                "Firmware": "",
                "BatteryPercent": None,
                "LastPoseAgeMs": None,
                "LastRecvAgeMs": None,
                "PoseStatus": "",
                "LastCommand": "",
            },
        )

    for snap in control_snapshots:
        row = device(snap["peer"])
        ip, _, port = str(snap["peer"]).partition(":")
        if snap.get("tcp_connected"):
            online_ports[ip].add(port)
        commands = snap.get("tcp_control_commands") or {}
        assert isinstance(commands, dict)
        tcp_port = snap.get("last_tcp_port")
        if tcp_port and (int(tcp_port) == 9005 or commands or not row["TcpPort"]):  # type: ignore[arg-type]
            row["TcpPort"] = int(tcp_port)  # type: ignore[arg-type]
        if snap.get("readiness_phase"):
            row["State"] = snap["readiness_phase"]
        if snap.get("last_udp_pose_age_ms") is not None:
            row["LastPoseAgeMs"] = snap["last_udp_pose_age_ms"]
        if snap.get("last_tcp_recv_age_ms") is not None:
            row["LastRecvAgeMs"] = snap["last_tcp_recv_age_ms"]
        if snap.get("last_control_command"):
            row["LastCommand"] = snap["last_control_command"]
        for name in commands:
            for prefix, field in _IDENTITY_FIELDS:
                if str(name).startswith(prefix):
                    row[field] = str(name)[len(prefix):]
                    break

    for snap in pose_snapshots:
        row = device(snap["peer"])
        if snap.get("last_recv_age_ms") is not None:
            row["LastPoseAgeMs"] = snap["last_recv_age_ms"]
        if snap.get("battery_percent") is not None:
            row["BatteryPercent"] = snap["battery_percent"]
        counts = snap.get("pose_status_counts") or {}
        assert isinstance(counts, dict)
        if counts:
            row["PoseStatus"] = ",".join(f"{name}:{count}" for name, count in counts.items())
        if int(snap.get("valid_frame_count") or 0) > 0:  # type: ignore[arg-type]
            row["State"] = "udp_pose_active"

    # Only trackers connected now: a live TCP connection or poses in the current stats window.
    # Disconnected peers stay in memory for --stale-peer-seconds and are not listed.
    ips = [ip for ip in devices if ip in online_ports or devices[ip]["State"] == "udp_pose_active"]
    rows = []
    for ip in sorted(ips, key=lambda value: tuple(int(part) if part.isdigit() else 0 for part in value.split("."))):
        row = devices[ip]
        if ip in online_ports and row["State"] != "udp_pose_active":
            row["State"] = "tcp_established"
            if row["LastPoseAgeMs"] is None:
                row["LastPoseAgeMs"] = 0
        ports = online_ports[ip] if ip in online_ports else seen_ports[ip]
        row["PeerPort"] = ",".join(sorted(ports, key=lambda value: int(value) if value.isdigit() else 0))
        battery = row["BatteryPercent"]
        row["Battery"] = f"{battery}%" if battery is not None else ""
        rows.append(row)
    return rows


class ServerControl:
    """Everything a running service can be asked to do.

    The JSON Lines control API (for the SteamVR driver) and the HTTP API (for people, the
    GUI and the CLI) only translate requests into these calls.
    """

    def __init__(
        self,
        args: argparse.Namespace,
        log: EventLog,
        control_observer: Scheme5ControlObserver,
        pose_forwarder: "PoseForwarder",
        active_control_writers: dict[str, dict[asyncio.StreamWriter, str]],
        stop: asyncio.Event,
    ) -> None:
        self._args = args
        self._log = log
        self._control_observer = control_observer
        self._pose_forwarder = pose_forwarder
        self._active_control_writers = active_control_writers
        self._stop = stop
        self._started_at = time.time()
        self._started_ns = time.monotonic_ns()
        self.started_at_text = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(self._started_at))

    def devices(self) -> list[dict[str, object]]:
        now_ns = time.monotonic_ns()
        return build_device_rows(
            self._control_observer.snapshots(now_ns, 0, detailed=False),
            self._pose_forwarder.peek_latency_snapshots(now_ns),
        )

    def status(self) -> dict[str, object]:
        args = self._args
        serial_route = args.pose_forward_serial_route
        return {
            "ok": True,
            "pid": os.getpid(),
            "started_at": self.started_at_text,
            "uptime_seconds": round((time.monotonic_ns() - self._started_ns) / 1e9, 1),
            "log": str(args.out),
            "stdout_log": str(args.stdout_log) if args.stdout_log else None,
            "stderr_log": str(args.stderr_log) if args.stderr_log else None,
            "debug_log": bool(args.debug_log),
            "config_file": str(args.config) if args.config else None,
            "ports": {
                "tracker_tcp": list(args.ports),
                "tracker_udp_pose": args.udp_pose_port,
                "control_api": args.control_api_port,
                "http_api": args.http_api_port,
            },
            "binds": {"tracker": args.bind, "control_api": args.control_api_bind, "http_api": args.http_api_bind},
            "pose_forward": {
                "format": args.pose_forward_format,
                "burst_mode": args.forward_burst_mode,
                "serial_route": f"{serial_route[0]}:{serial_route[1]}" if serial_route else None,
            },
            "steamvr_driver": getattr(args, "steamvr_driver", None),
            "connected_trackers": len(self.devices()),
            "settings": args.settings,
        }

    async def send_command(
        self, action: str, ip: str = "", serial: str = "", options: dict | None = None
    ) -> dict[str, object]:
        """Send "power_off" (alias "apf") or "identify" to one tracker (by IP or serial) or to all."""
        options = options or {}
        action = action.strip().lower()
        if action not in CONTROL_API_COMMANDS:
            return {"ok": False, "error": "unsupported_action"}
        command = CONTROL_API_COMMANDS[action]
        repeat = 1
        if action == "identify":
            command = identify_command(options)
            repeat = identify_repeat(options)
            if command is None:
                return {"ok": False, "error": "bad_aht_values"}
        if serial and not ip:
            ip = self._pose_forwarder.ip_for_serial(serial) or ""
            if not ip:
                return {"ok": False, "error": "unknown_serial", "serial": serial}

        targets: list[tuple[str, str, asyncio.StreamWriter]] = []
        if ip and ip.lower() != "all":
            for target_writer, peer in self._active_control_writers.get(ip, {}).items():
                targets.append((ip, peer, target_writer))
        else:
            for target_ip in sorted(self._active_control_writers):
                for target_writer, peer in self._active_control_writers[target_ip].items():
                    targets.append((target_ip, peer, target_writer))
        if not targets:
            return {"ok": False, "error": "no_connected_target", "ip": ip}

        slot_size = self._args.ack_slot_size
        preview_bytes = self._args.preview_bytes
        sent: list[str] = []
        for target_ip, peer, target_writer in targets:
            await send_one_shot_control(
                target_writer, command, slot_size, self._log, self._control_observer, peer, preview_bytes
            )
            if target_ip not in sent:
                sent.append(target_ip)
        if repeat > 1:
            # The reply does not wait for the repeats.
            task = asyncio.create_task(
                repeat_control(
                    targets, command, repeat - 1, slot_size, self._log, self._control_observer, preview_bytes
                )
            )
            _background_tasks.add(task)
            task.add_done_callback(_background_tasks.discard)
        return {"ok": True, "sent": sent, "command": command, "repeat": repeat}

    def request_stop(self) -> None:
        """Shut the service down shortly, after the caller's reply has gone out."""
        self._log.write({"event": "stop_requested"})
        asyncio.get_running_loop().call_later(0.2, self._stop.set)


async def handle_control_api(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    control: ServerControl,
) -> None:
    """JSON Lines entry for the SteamVR driver: one JSON line in, one JSON line out.

    Kept to the actions the driver sends ("identify", "power_off"/"apf"); everything
    else goes through the HTTP API.
    """
    try:
        raw = await asyncio.wait_for(reader.readline(), timeout=3.0)
        try:
            request = json.loads(raw.decode("utf-8-sig").strip())
        except (UnicodeDecodeError, json.JSONDecodeError):
            request = {}
        if not isinstance(request, dict):
            request = {}
        response = await control.send_command(
            str(request.get("action", "")),
            ip=str(request.get("ip", "")).strip(),
            serial=str(request.get("serial", "")).strip(),
            options=request,
        )
        writer.write((json.dumps(response, separators=(",", ":")) + "\n").encode("utf-8"))
        await writer.drain()
    finally:
        writer.close()
        await writer.wait_closed()


HTTP_MAX_BODY_BYTES = 4096
HTTP_REASONS = {
    200: "OK",
    202: "Accepted",
    400: "Bad Request",
    401: "Unauthorized",
    403: "Forbidden",
    404: "Not Found",
    405: "Method Not Allowed",
    409: "Conflict",
    413: "Payload Too Large",
}
HTTP_ERROR_STATUS = {"unknown_serial": 404, "no_connected_target": 409, "bad_aht_values": 400}
HTTP_ENDPOINTS = [
    "GET /status",
    "GET /devices",
    "POST /trackers/{serial|ip|all}/power-off",
    "POST /trackers/{serial|ip|all}/identify  (optional JSON body: {\"repeat\": 3})",
    "POST /stop",
]
_IPV4 = re.compile(r"^\d{1,3}(\.\d{1,3}){3}$")


async def route_http_request(
    method: str, path: str, headers: dict[str, str], body: dict, control: ServerControl
) -> tuple[int, dict[str, object]]:
    parts = [part for part in path.split("/") if part]
    if parts == []:
        if method != "GET":
            return 405, {"ok": False, "error": "method_not_allowed", "allow": "GET"}
        return 200, {"ok": True, "endpoints": HTTP_ENDPOINTS}
    if parts in (["status"], ["devices"]):
        if method != "GET":
            return 405, {"ok": False, "error": "method_not_allowed", "allow": "GET"}
        if parts == ["status"]:
            return 200, control.status()
        return 200, {"ok": True, "devices": control.devices()}
    if parts == ["stop"]:
        if method != "POST":
            return 405, {"ok": False, "error": "method_not_allowed", "allow": "POST"}
        control.request_stop()
        return 202, {"ok": True, "stopping": True}
    if len(parts) == 3 and parts[0] == "trackers" and parts[2] in ("power-off", "identify"):
        if method != "POST":
            return 405, {"ok": False, "error": "method_not_allowed", "allow": "POST"}
        target = urllib.parse.unquote(parts[1]).strip()
        action = "power_off" if parts[2] == "power-off" else "identify"
        if target.lower() == "all" or _IPV4.match(target):
            result = await control.send_command(action, ip=target, options=body)
        else:
            result = await control.send_command(action, serial=target, options=body)
        return (200 if result.get("ok") else HTTP_ERROR_STATUS.get(str(result.get("error")), 400)), result
    return 404, {"ok": False, "error": "not_found", "endpoints": HTTP_ENDPOINTS}


async def handle_http_api(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter, control: ServerControl, api_key: str
) -> None:
    """HTTP entry for people, the GUI and the CLI: one request per connection, JSON replies.

    Every request must carry "Authorization: Bearer <key>". Requests with an Origin header
    (a web page in a browser; curl and PowerShell send none) are refused as well.
    """
    try:
        try:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=5.0)
        except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
            return
        lines = head.decode("latin-1").split("\r\n")
        request_line = lines[0].split(" ")
        headers: dict[str, str] = {}
        for line in lines[1:]:
            name, sep, value = line.partition(":")
            if sep:
                headers[name.strip().lower()] = value.strip()

        status, reply = 400, {"ok": False, "error": "bad_request"}
        extra_headers = ""
        scheme, _, presented = headers.get("authorization", "").partition(" ")
        if len(request_line) != 3:
            pass
        elif scheme.lower() != "bearer" or not hmac.compare_digest(
            presented.strip().encode("utf-8"), api_key.encode("utf-8")
        ):
            status, reply = 401, {"ok": False, "error": "unauthorized"}
            extra_headers = 'WWW-Authenticate: Bearer realm="utk"\r\n'
        elif "origin" in headers:
            status, reply = 403, {"ok": False, "error": "browser_requests_not_allowed"}
        else:
            body: dict = {}
            try:
                length = int(headers.get("content-length", "0") or "0")
            except ValueError:
                length = -1
            if length < 0:
                pass
            elif length > HTTP_MAX_BODY_BYTES:
                status, reply = 413, {"ok": False, "error": "body_too_large"}
            else:
                raw_body = await asyncio.wait_for(reader.readexactly(length), timeout=5.0) if length else b""
                parsed: object = {}
                if raw_body.strip():
                    try:
                        parsed = json.loads(raw_body.decode("utf-8-sig"))
                    except (UnicodeDecodeError, json.JSONDecodeError):
                        parsed = None
                if isinstance(parsed, dict):
                    body = parsed
                    method = request_line[0].upper()
                    path = urllib.parse.urlsplit(request_line[1]).path
                    status, reply = await route_http_request(method, path, headers, body, control)
                else:
                    status, reply = 400, {"ok": False, "error": "body_must_be_a_json_object"}

        payload = json.dumps(reply, separators=(",", ":")).encode("utf-8")
        writer.write(
            (
                f"HTTP/1.1 {status} {HTTP_REASONS.get(status, 'Error')}\r\n"
                "Content-Type: application/json; charset=utf-8\r\n"
                f"Content-Length: {len(payload)}\r\n"
                "Cache-Control: no-store\r\n"
                f"{extra_headers}"
                "Connection: close\r\n\r\n"
            ).encode("latin-1")
            + payload
        )
        await writer.drain()
    except (ConnectionError, OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
        pass
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except (ConnectionError, OSError):
            pass


COMPACT_STATS_SECONDS = 5.0


async def latency_stats_writer(
    log: EventLog,
    pose_forwarder: PoseForwarder,
    control_observer: Scheme5ControlObserver,
    interval_seconds: float,
    stale_peer_seconds: float = 0,
) -> None:
    if interval_seconds <= 0:
        return
    detailed = log.debug_enabled
    if not detailed:
        # The compact log only feeds the GUI device list and battery alert, which
        # do not need per-second updates.
        interval_seconds = max(interval_seconds, COMPACT_STATS_SECONDS)
    while True:
        await asyncio.sleep(interval_seconds)
        now_ns = time.monotonic_ns()
        for snapshot in pose_forwarder.latency_snapshots(now_ns, interval_seconds, stale_peer_seconds, detailed):
            log.write(snapshot)
        for snapshot in control_observer.snapshots(now_ns, stale_peer_seconds, detailed):
            log.write(snapshot)


class PoseUdpProtocol(asyncio.DatagramProtocol):
    def __init__(
        self,
        log: EventLog,
        pose_forwarder: PoseForwarder,
        control_observer: Scheme5ControlObserver,
        preview_bytes: int,
        log_recv_events: bool,
    ) -> None:
        self._log = log
        self._pose_forwarder = pose_forwarder
        self._control_observer = control_observer
        self._preview_bytes = preview_bytes
        self._log_recv_events = log_recv_events

    def datagram_received(self, data: bytes, addr) -> None:  # type: ignore[no-untyped-def]
        peer = f"{addr[0]}:{addr[1]}"
        recv_time_ns = time.monotonic_ns()
        packet_class = classify_pose_packet(data)
        if self._log_recv_events:
            self._log.write(
                {
                    "event": "udp_recv",
                    "peer": peer,
                    "bytes": len(data),
                    "packet_class": packet_class,
                    "preview_hex": data[: self._preview_bytes].hex(" "),
                }
            )
        pose_stats = self._pose_forwarder.forward_datagram(recv_time_ns, peer, data)
        self._pose_forwarder.observe_recv_stats(peer, recv_time_ns, pose_stats)
        self._control_observer.observe_pose_stats(peer, pose_stats, packet_class, recv_time_ns)


async def handle_client(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    log: EventLog,
    preview_bytes: int,
    full_payload_hex: bool,
    ack_payloads: list[str],
    ack_on_connect: bool,
    ack_slot_size: int,
    pose_forwarder: PoseForwarder,
    control_observer: Scheme5ControlObserver,
    active_control_writers: dict[str, dict[asyncio.StreamWriter, str]],
    log_recv_events: bool,
) -> None:
    sock = writer.get_extra_info("socket")
    local = writer.get_extra_info("sockname")
    remote = writer.get_extra_info("peername")
    port = int(local[1])
    peer = f"{remote[0]}:{remote[1]}"

    if sock:
        tune_socket(sock)

    connect_time_ns = time.monotonic_ns()
    control_observer.observe_tcp_connect(peer, port, connect_time_ns)
    log.write({"event": "connect", "peer": peer, "port": port})
    if port == 9005:
        active_control_writers.setdefault(remote[0], {})[writer] = peer
    total = 0
    ack_sent = False
    pose_stream_buffer = bytearray()
    identity_buffer = bytearray()
    if port == 9005:
        pose_forwarder.forget_identity(remote[0])

    async def send_acks(event_name: str) -> None:
        # "{unix}" is the current time, filled in when the ACK is sent.
        unix_now = str(int(time.time()))
        for template in ack_payloads:
            payload = template.replace("{unix}", unix_now)
            frame = build_slot(payload, ack_slot_size)
            writer.write(frame)
            await writer.drain()
            control_observer.observe_control_command(peer, payload, event_name, time.monotonic_ns())
            log.write(
                {
                    "event": event_name,
                    "peer": peer,
                    "port": port,
                    "payload": payload,
                    "bytes": len(frame),
                    "preview_hex": frame[:preview_bytes].hex(" "),
                }
            )

    try:
        if port == 9005 and ack_payloads and ack_on_connect:
            await send_acks("send_ack_connect")
            ack_sent = True
        while True:
            data = await reader.read(4096)
            if not data:
                break
            total += len(data)
            if log_recv_events:
                event: dict[str, object] = {
                    "event": "recv",
                    "peer": peer,
                    "port": port,
                    "bytes": len(data),
                    "total_bytes": total,
                    "preview_hex": data[:preview_bytes].hex(" "),
                }
                if full_payload_hex:
                    event["payload_hex"] = data.hex(" ")
                log.write(event)
            recv_time_ns = time.monotonic_ns()
            control_observer.observe_tcp_recv(peer, port, data, recv_time_ns)
            if port == 9005:
                pose_forwarder.observe_identity(peer, data, identity_buffer)
                pose_stats = pose_forwarder.forward_recv(recv_time_ns, peer, data, pose_stream_buffer)
                pose_forwarder.observe_recv_stats(peer, recv_time_ns, pose_stats)
                control_observer.observe_pose_stats(peer, pose_stats, None, recv_time_ns)
            if port == 9005 and ack_payloads and not ack_sent:
                await send_acks("send_ack")
                ack_sent = True
    except ConnectionResetError:
        log.write({"event": "reset", "peer": peer, "port": port, "total_bytes": total})
    finally:
        control_observer.observe_tcp_disconnect(peer, port, time.monotonic_ns())
        if port == 9005:
            entries = active_control_writers.get(remote[0])
            if entries is not None:
                entries.pop(writer, None)
                if not entries:
                    active_control_writers.pop(remote[0], None)
        writer.close()
        try:
            await writer.wait_closed()
        except (ConnectionError, OSError):
            pass
        log.write({"event": "disconnect", "peer": peer, "port": port, "total_bytes": total})


def is_loopback(host: str) -> bool:
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return host.lower() == "localhost"


def url_host(host: str) -> str:
    """Address a client should use for a service bound to host."""
    if host in ("0.0.0.0", ""):
        return "127.0.0.1"
    if host == "::":
        return "[::1]"
    return f"[{host}]" if ":" in host else host


async def main_async() -> int:
    args = parse_args()
    if args.print_config:
        print(json.dumps(args.settings, indent=2, ensure_ascii=False))
        return 0
    if args.print_defaults:
        print(json.dumps(default_settings(), indent=2, ensure_ascii=False))
        return 0
    if args.write_defaults:
        write_json_file(DEFAULTS_FILE, default_settings())
        print(f"wrote {DEFAULTS_FILE}")
        return 0
    run_logs = start_run(args.log_dir.resolve(), args.log_keep_runs)
    if args.out is None:
        args.out = run_logs.event_log
    # Console output files exist only in the background; a console run prints instead.
    args.stdout_log = run_logs.stdout if args.background else None
    args.stderr_log = run_logs.stderr if args.background else None
    log = EventLog(
        args.out,
        args.console_recv_limit,
        flush_each_write=not args.realtime,
        debug=args.debug_log,
        console_echo=args.console_echo,
        max_bytes=int(max(0.0, args.log_max_mb) * 1024 * 1024),
    )
    # Per-recv events are the bulk of a capture: debug only, and never in realtime mode.
    log_recv_events = args.debug_log and not args.realtime
    log.write(
        {
            "event": "config",
            "config_file": str(args.config) if args.config else None,
            "settings": args.settings,
        }
    )
    if run_logs.removed:
        log.write({"event": "log_cleanup", "removed_files": run_logs.removed, "keep_runs": args.log_keep_runs})
    api_key = ""
    if args.http_api_port > 0:
        api_key, key_source = resolve_http_api_key(args)
        log.write(
            {
                "event": "http_api_key",
                "source": key_source,
                "file": None if key_source == "config" else str(args.http_api_key_file),
            }
        )
    if args.control_api_port > 0 and not is_loopback(args.control_api_bind):
        log.write(
            {
                "event": "warning",
                "message": "the JSON Lines API has no authentication and is reachable from the network",
                "control_api_bind": args.control_api_bind,
            }
        )
    args.steamvr_driver = None
    if args.pose_forward_serial_route == "auto":
        try:
            driver = setup_driver(
                package=args.steamvr_driver_package,
                source_settings=DRIVER_DIR / "resources" / "settings" / "default.vrsettings",
                legacy_packages=[DRIVER_DIR / "build_verify" / "utk_wifi_tracker"],  # where older versions kept it
                start_port=args.steamvr_udp_start_port,
                control_api_port=args.control_api_port,
                control_api_reachable=is_loopback(args.control_api_bind) or args.control_api_bind in ("0.0.0.0", "::", ""),
                debug_log=args.debug_log,
            )
        except OSError as exc:
            print(f"utk_keepalive_server: SteamVR driver setup failed: {exc}", file=sys.stderr, flush=True)
            log.close()
            return 2
        args.pose_forward_serial_route = ("127.0.0.1", driver.udp_port)
        args.steamvr_driver = driver.as_json()
        log.write({"event": "steamvr_driver", **args.steamvr_driver})
        for message in driver.warnings:
            log.write({"event": "warning", "message": message})
    control_observer = Scheme5ControlObserver()
    active_control_writers: dict[str, dict[asyncio.StreamWriter, str]] = {}
    pose_forwarder = PoseForwarder(
        args.pose_forward_serial_route,
        args.pose_forward_include_zero,
        peer_ip=args.pose_forward_peer_ip,
        burst_mode=args.forward_burst_mode,
        minimal_payload=args.minimal_pose_json,
        paced_max_delay_ms=args.paced_max_delay_ms,
        paced_target_hz=args.paced_target_hz,
        paced_backlog_collapse_ms=args.paced_backlog_collapse_ms,
        forward_format=args.pose_forward_format,
    )
    stop = asyncio.Event()
    latency_task = asyncio.create_task(
        latency_stats_writer(
            log,
            pose_forwarder,
            control_observer,
            args.latency_stats_seconds,
            args.stale_peer_seconds,
        )
    )

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())

    servers: list[asyncio.Server] = []
    udp_transport: asyncio.DatagramTransport | None = None
    runtime_written = False
    try:
        ack_payloads = [item for item in args.ack_payloads.split(",") if item]
        if pose_forwarder.enabled:
            route = args.pose_forward_serial_route
            log.write(
                {
                    "event": "pose_forward_start",
                    "serial_route": f"{route[0]}:{route[1]}",
                    "format": args.pose_forward_format,
                    "burst_mode": args.forward_burst_mode,
                }
            )
        if args.udp_pose_port > 0:
            loop = asyncio.get_running_loop()
            udp_transport, _ = await loop.create_datagram_endpoint(
                lambda: PoseUdpProtocol(
                    log,
                    pose_forwarder,
                    control_observer,
                    args.preview_bytes,
                    log_recv_events,
                ),
                local_addr=(args.bind, args.udp_pose_port),
                family=socket.AF_INET,
            )
            log.write({"event": "udp_listen", "bind": args.bind, "port": args.udp_pose_port})
        for port in args.ports:
            server = await asyncio.start_server(
                lambda r, w: handle_client(
                    r,
                    w,
                    log,
                    args.preview_bytes,
                    args.full_payload_hex,
                    ack_payloads,
                    args.ack_on_connect,
                    args.ack_slot_size,
                    pose_forwarder,
                    control_observer,
                    active_control_writers,
                    log_recv_events,
                ),
                args.bind,
                port,
            )
            servers.append(server)
            log.write({"event": "listen", "bind": args.bind, "port": port})

        control = ServerControl(args, log, control_observer, pose_forwarder, active_control_writers, stop)
        runtime: dict[str, object] = {
            "pid": os.getpid(),
            "started_at": control.started_at_text,
            "config_file": str(args.config.resolve()) if args.config else None,
            "log": str(args.out.resolve()),
            "stdout_log": str(args.stdout_log) if args.stdout_log else None,
            "stderr_log": str(args.stderr_log) if args.stderr_log else None,
            "control_api": None,
            "http_api_url": None,
            "http_api_key_file": None,
            # What the start did to the SteamVR driver (auto route only).
            "steamvr_driver": args.steamvr_driver,
        }
        if args.control_api_port > 0:
            control_server = await asyncio.start_server(
                lambda r, w: handle_control_api(r, w, control), args.control_api_bind, args.control_api_port
            )
            servers.append(control_server)
            runtime["control_api"] = f"{url_host(args.control_api_bind)}:{args.control_api_port}"
            log.write({"event": "control_api_listen", "bind": args.control_api_bind, "port": args.control_api_port})
        if args.http_api_port > 0:
            http_server = await asyncio.start_server(
                lambda r, w: handle_http_api(r, w, control, api_key), args.http_api_bind, args.http_api_port
            )
            servers.append(http_server)
            runtime["http_api_url"] = f"http://{url_host(args.http_api_bind)}:{args.http_api_port}"
            if not args.http_api_key:
                runtime["http_api_key_file"] = str(args.http_api_key_file.resolve())
            log.write({"event": "http_api_listen", "bind": args.http_api_bind, "port": args.http_api_port})
        if args.background:
            # Started fine: from here on the console output is ours to keep. Anything earlier (a bad
            # config, a busy port) went to whatever the launcher captured.
            redirect_console(run_logs.stdout, run_logs.stderr)
        try:
            write_json_file(args.runtime_file, runtime)
            runtime_written = True
        except OSError as exc:
            log.write({"event": "warning", "message": f"cannot write runtime file: {exc}"})

        await stop.wait()
    finally:
        if runtime_written:
            try:
                # Only remove it while it still describes this process.
                if json.loads(args.runtime_file.read_text(encoding="utf-8")).get("pid") == os.getpid():
                    args.runtime_file.unlink()
            except (OSError, ValueError):
                pass
        if udp_transport is not None:
            udp_transport.close()
        for server in servers:
            server.close()
        # Since Python 3.12 wait_closed() also waits for open connections, and trackers
        # never hang up on their own: close them, and do not wait forever for the rest.
        for writers in active_control_writers.values():
            for client_writer in list(writers):
                client_writer.close()
        try:
            await asyncio.wait_for(asyncio.gather(*(server.wait_closed() for server in servers)), timeout=2.0)
        except asyncio.TimeoutError:
            pass
        if pose_forwarder.enabled:
            log.write(
                {
                    "event": "pose_forward_stop",
                    "forwarded": pose_forwarder.forwarded,
                    "skipped_zero": pose_forwarder.skipped_zero,
                    "skipped_burst": pose_forwarder.skipped_burst,
                    "battery_sent": pose_forwarder.battery_sent,
                }
            )
        latency_task.cancel()
        try:
            await latency_task
        except asyncio.CancelledError:
            pass
        pose_forwarder.close()
        log.close()
    return 0


def main() -> int:
    try:
        return asyncio.run(main_async())
    except OSError as exc:
        print(f"listen failed: {exc}", file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
