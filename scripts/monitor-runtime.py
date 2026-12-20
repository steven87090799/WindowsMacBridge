#!/usr/bin/env python3
"""Bounded, privacy-preserving resource sample for the installed app.

Records process liveness, CPU time, RSS and occasional physical footprint only.
No keyboard events, clipboard data, window titles or document names are read.
"""

from __future__ import annotations

import argparse
import csv
import ctypes
import resource
import os
import plistlib
from pathlib import Path
import re
import subprocess
import time
from datetime import datetime, timezone


APP_PATH = "/Applications/WindowsMacBridge.app/Contents/MacOS/WindowsMacBridge"
FINDER_PATH = "/Applications/WindowsMacBridge.app/Contents/PlugIns/WindowsMacBridgeFinderSync.appex/Contents/MacOS/WindowsMacBridgeFinderSync"
SHARED_DAEMON = ("/Library/Application Support/org.pqrs/Karabiner-DriverKit-VirtualHIDDevice/Applications/"
                 "Karabiner-VirtualHIDDevice-Daemon.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Daemon")
HID_PATH = "/Library/Application Support/WindowsMacBridge/WindowsMacBridge.app/Contents/MacOS/WindowsMacBridge"
PHYSICAL_RE = re.compile(r"^Physical footprint:\s+(\S+)", re.MULTILINE)


_sample_deadline: float | None = None


def command(*args: str, timeout: int = 10) -> subprocess.CompletedProcess[str]:
    budget = timeout if _sample_deadline is None else min(timeout, _sample_deadline - time.monotonic())
    if budget <= 0:
        raise subprocess.TimeoutExpired(args, 0)
    return subprocess.run(args, capture_output=True, text=True, timeout=budget, check=False,
                          env=dict(os.environ, LC_ALL="C"))


def app_pids(executable: str = APP_PATH) -> list[int]:
    pattern = f"^{re.escape(executable)}( |$)"
    result = command("pgrep", "-f", pattern)
    if result.returncode == 1:
        return []
    if result.returncode != 0:
        raise OSError("process inventory unavailable")
    return sorted({int(value) for value in result.stdout.splitlines() if int(value) > 0})


class RUsageV0(ctypes.Structure):
    # Darwin <sys/resource.h>, RUSAGE_INFO_V0. No command line or file listing.
    _fields_ = [("uuid", ctypes.c_ubyte * 16)] + [(key, ctypes.c_uint64) for key in (
        "user", "system", "package_wakeups", "interrupt_wakeups", "pageins", "wired",
        "resident", "physical", "start", "exit")]


def process_identity(pid: int, expected_path: str) -> tuple[str, str]:
    """Prefer the running image UUID and kernel birth time to the installed plist."""
    try:
        lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        path = ctypes.create_string_buffer(4096)
        usage = RUsageV0()
        if lib.proc_pidpath(pid, path, len(path)) <= 0:
            return "", ""
        if os.fsdecode(path.value) != expected_path:
            raise ValueError("process path changed")
        if lib.proc_pid_rusage(pid, 0, ctypes.byref(usage)) != 0 or not usage.start:
            return "", ""
        return str(usage.start), bytes(usage.uuid).hex() if any(usage.uuid) else ""
    except (OSError, AttributeError):
        return "", ""


def role_paths(args: argparse.Namespace) -> dict[str, str]:
    paths = {"main": APP_PATH}
    if args.include_finder:
        paths["finder-extension"] = FINDER_PATH
    if args.include_helpers:
        paths["hid-helper"] = HID_PATH
        paths["recovery"] = APP_PATH.rsplit("/", 2)[0] + "/Helpers/WindowsMacBridgeRecovery"
        paths["ocr"] = APP_PATH.rsplit("/", 2)[0] + "/Helpers/WindowsMacBridgeTextWorker"
        paths["shared-virtual-hid"] = SHARED_DAEMON
    if args.include_window_server:
        paths["window-server"] = "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"
    return paths


def installed_metadata(path: str) -> tuple[str, str, str]:
    # These fields describe the on-disk bundle only, never the running image.
    try:
        with (Path(path).parents[1] / "Info.plist").open("rb") as info:
            metadata = plistlib.load(info)
        return tuple(str(metadata.get(key, "")) for key in
                     ("CFBundleShortVersionString", "CFBundleVersion", "WMBGitRevision"))
    except (OSError, ValueError, plistlib.InvalidFileException):
        return "", "", ""


def sampler_cpu() -> tuple[float, float]:
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    return round(time.process_time(), 6), round(children.ru_utime + children.ru_stime, 6)


def cpu_seconds(value: str) -> float:
    days, separator, value_without_days = value.partition("-")
    day_seconds = int(days) * 86_400 if separator else 0
    value = value_without_days if separator else value
    parts = value.split(":")
    total = 0.0
    for part in parts:
        total = total * 60 + float(part)
    return total + day_seconds


def interval_cpu(previous: tuple[int, float, float] | None,
                 pid: int, elapsed: float, cpu: float) -> float | str:
    if previous is None or previous[0] != pid or elapsed <= previous[1] or cpu < previous[2]:
        return ""
    return round(100 * (cpu - previous[2]) / (elapsed - previous[1]), 4)


def system_sample() -> tuple[str | float, str | float, str | float]:
    """On-demand system context; top collects totals only, no process listing."""
    try:
        top = command("top", "-l", "1", "-n", "0", timeout=10).stdout
        cpu = re.search(r"CPU usage:\s+([\d.]+)% user,\s+([\d.]+)% sys", top)
        swap = command("sysctl", "-n", "vm.swapusage").stdout
        used = re.search(r"used\s*=\s*([\d.]+)M", swap)
        vm = command("vm_stat").stdout
        size = re.search(r"page size of (\d+) bytes", vm)
        compressed = re.search(r"Pages occupied by compressor:\s+(\d+)", vm)
        return (round(float(cpu[1]) + float(cpu[2]), 2) if cpu else "",
                float(used[1]) if used else "",
                round(int(size[1]) * int(compressed[1]) / 1_048_576, 2) if size and compressed else "")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return "", "", ""


def sample(elapsed: float, footprint: bool, executable: str, pid: int | None,
           absent: str = "down") -> list[str | int | float]:
    timestamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
    def missing(status: str) -> list[str | int | float]:
        return [timestamp, round(elapsed, 3), status, pid or "", "", "", "", "", "", "", ""]
    if pid is None:
        return missing(absent)
    try:
        before = process_identity(pid, executable)
        result = command("ps", "-p", str(pid), "-o", "time=,rss=,state=,lstart=")
        fields = result.stdout.strip().split(maxsplit=3)
        if result.returncode != 0 or len(fields) != 4:
            return missing("disappeared" if result.returncode == 1 else "sample_error")
        cpu, rss, state, launched = fields
        physical = ""
        if footprint and all(before):
            try:
                vmmap = command("vmmap", "-summary", str(pid), timeout=15)
                match = PHYSICAL_RE.search(vmmap.stdout) if vmmap.returncode == 0 else None
                physical = match.group(1) if match else ""
            except (OSError, subprocess.TimeoutExpired):
                pass
        if before != process_identity(pid, executable):
            return missing("identity_changed")
        return [timestamp, round(elapsed, 3), "running" if all(before) else "identity_unknown", pid,
                cpu_seconds(cpu), int(rss), state, physical, launched, *before]
    except subprocess.TimeoutExpired:
        return missing("sample_timeout")
    except (OSError, ValueError, IndexError):
        return missing("sample_error")


def main() -> None:
    global _sample_deadline
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--duration-seconds", type=int, default=10_800)
    parser.add_argument("--interval-seconds", type=int, default=60)
    parser.add_argument("--footprint-every", type=int, default=5)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--phase", default="unspecified", help="Label interaction, idle or another measured phase")
    parser.add_argument("--include-helpers", action="store_true", help="Observe installed helper binaries separately")
    parser.add_argument("--include-window-server", action="store_true", help="Whole-session WindowServer, not app attribution")
    parser.add_argument("--include-finder", action="store_true")
    parser.add_argument("--include-system", action="store_true", help="System totals only when footprint is sampled")
    args = parser.parse_args()
    if not 1 <= args.interval_seconds <= 3_600 or not 1 <= args.duration_seconds <= 259_200:
        parser.error("duration or interval outside bounded range")
    if not 1 <= args.footprint_every <= 1_000:
        parser.error("footprint frequency outside bounded range")

    args.output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    start = time.monotonic()
    deadline = start + args.duration_seconds
    previous: dict[str, tuple[int, float, float]] = {}
    paths = role_paths(args)
    with os.fdopen(fd, "w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["utc", "elapsed_s", "status", "pid", "cpu_time_s",
                         "rss_kib", "state", "physical_footprint", "role", "phase",
                         "installed_version", "installed_build", "installed_git_revision", "interval_cpu_percent",
                         "system_cpu_busy_percent", "system_swap_used_mib", "system_compressed_mib",
                         "process_started_local", "sampler_elapsed_ms", "sampler_cpu_s", "sampler_children_cpu_s",
                         "process_start_abstime", "running_image_uuid"])
        count = 0
        while True:
            now = time.monotonic()
            _sample_deadline = min(now + max(1, args.interval_seconds), deadline + 15)
            measure_footprint = count % args.footprint_every == 0 or now >= deadline
            system = system_sample() if args.include_system and measure_footprint else ("", "", "")
            roles = []
            for role, path in paths.items():
                try:
                    pids = app_pids(path)
                    roles.extend((role, path, pid, "down") for pid in pids or [None])
                except (OSError, ValueError, subprocess.TimeoutExpired):
                    roles.append((role, path, None, "inventory_unknown"))
            active_keys: set[str] = set()
            installed = {}
            for role, executable, process_id, absent in roles:
                row = sample(time.monotonic() - start, measure_footprint, executable, process_id, absent)
                launched, birth, image = row[8:]
                meta = ("", "", "")
                cpu_percent: str | float = ""
                if row[2] in ("running", "identity_unknown") and role != "window-server":
                    if executable not in installed:
                        installed[executable] = installed_metadata(executable)
                    meta = installed[executable]
                if row[2] == "running" and launched and birth and image:
                    pid, elapsed, cpu = int(row[3]), float(row[1]), float(row[4])
                    key = f"{role}:{pid}:{birth}:{image}"
                    active_keys.add(key)
                    cpu_percent = interval_cpu(previous.get(key), pid, elapsed, cpu)
                    previous[key] = (pid, elapsed, cpu)
                writer.writerow(row[:8] + [role, args.phase, *meta, cpu_percent, *system, launched,
                                           round((time.monotonic() - now) * 1000, 2), *sampler_cpu(), birth, image])
            previous = {key: value for key, value in previous.items() if key in active_keys}
            file.flush()
            count += 1
            _sample_deadline = None
            if now >= deadline or time.monotonic() >= deadline + 15:
                break
            count = max(count, int((time.monotonic() - start) // args.interval_seconds) + 1)
            next_at = min(start + count * args.interval_seconds, deadline)
            time.sleep(max(0, next_at - time.monotonic()))


if __name__ == "__main__":
    main()
