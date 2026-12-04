"""The service's own log files: where they go, what they are called, and how many runs are kept.

Each run writes, in the log folder:
    utk_keepalive_<time>.ndjson            the event log (plus .1, .2, ... parts when it grows)
    keepalive_<time>.stdout.log / .stderr.log   console output, when running in the background
Starting a run removes the files of runs older than the last log_keep_runs (this one included).
Other files in the folder are left alone.
"""

from __future__ import annotations

import os
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path

RUN_PATTERNS = (
    re.compile(r"^utk_keepalive_(\d{8}_\d{6})\.ndjson(\.\d+)?$"),
    re.compile(r"^keepalive_(\d{8}_\d{6})\.(stdout|stderr)\.log$"),
)


@dataclass
class RunLogs:
    event_log: Path
    stdout: Path
    stderr: Path
    removed: int = 0


def remove_old_runs(log_dir: Path, keep_earlier: int) -> int:
    """Removes the files of all but the newest keep_earlier runs. Files still open are skipped."""
    removed = 0
    try:
        names = [entry.name for entry in log_dir.iterdir() if entry.is_file()]
    except OSError:
        return 0
    for pattern in RUN_PATTERNS:
        runs: dict[str, list[str]] = {}
        for name in names:
            match = pattern.match(name)
            if match:
                runs.setdefault(match.group(1), []).append(name)
        for run in sorted(runs, reverse=True)[keep_earlier:]:
            for name in runs[run]:
                try:
                    (log_dir / name).unlink()
                    removed += 1
                except OSError:
                    pass  # another running service still writes it
    return removed


def start_run(log_dir: Path, keep_runs: int) -> RunLogs:
    """Names this run's files and removes old runs (keep_runs 0 keeps everything)."""
    log_dir.mkdir(parents=True, exist_ok=True)
    removed = remove_old_runs(log_dir, keep_runs - 1) if keep_runs > 0 else 0
    stamp = time.strftime("%Y%m%d_%H%M%S")
    return RunLogs(
        event_log=log_dir / f"utk_keepalive_{stamp}.ndjson",
        stdout=log_dir / f"keepalive_{stamp}.stdout.log",
        stderr=log_dir / f"keepalive_{stamp}.stderr.log",
        removed=removed,
    )


def redirect_console(stdout_path: Path, stderr_path: Path) -> None:
    """Sends this process's stdout and stderr (including output from C code) to files.

    Replacing file descriptors 1 and 2 also closes whatever the launcher handed in, so its
    capture file is no longer held open.
    """
    for path, fd, name in ((stdout_path, 1, "stdout"), (stderr_path, 2, "stderr")):
        stream = open(path, "a", encoding="utf-8", buffering=1, errors="backslashreplace")
        old = getattr(sys, name)
        if old is not None:
            try:
                old.flush()
            except (OSError, ValueError):
                pass
        try:
            os.dup2(stream.fileno(), fd)
        except OSError:
            pass  # no such descriptor (no console at all): the Python stream below still works
        setattr(sys, name, stream)
