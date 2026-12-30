#!/usr/bin/env python3
"""CrimsonPath Memory Benchmark (`qa/memory_bench.py`).

Runs five standardized, read-only memory scenarios against any CrimsonPath.app
bundle (baseline or modified) and reports startup, loaded, idle, and peak
physical memory footprint (plus any helper/child processes) using macOS
`footprint` and `libproc` (`proc_pid_rusage`).

Usage:
    python3 qa/memory_bench.py <path-to-.app>
    python3 qa/memory_bench.py qa/artifacts/baseline/CrimsonPath.app --json out.json
"""

from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_qa import QaClient, pick_free_port, resolve_app_binary  # type: ignore

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PROFILE_BASE = REPO_ROOT / "qa" / "artifacts" / "prof"


class _RusageInfoV4(ctypes.Structure):
    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
        ("ri_cpu_time_qos_default", ctypes.c_uint64),
        ("ri_cpu_time_qos_maintenance", ctypes.c_uint64),
        ("ri_cpu_time_qos_background", ctypes.c_uint64),
        ("ri_cpu_time_qos_utility", ctypes.c_uint64),
        ("ri_cpu_time_qos_legacy", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_initiated", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_interactive", ctypes.c_uint64),
        ("ri_billed_system_time", ctypes.c_uint64),
        ("ri_serviced_system_time", ctypes.c_uint64),
        ("ri_logical_writes", ctypes.c_uint64),
        ("ri_lifetime_max_phys_footprint", ctypes.c_uint64),
        ("ri_instructions", ctypes.c_uint64),
        ("ri_cycles", ctypes.c_uint64),
        ("ri_billed_energy", ctypes.c_uint64),
        ("ri_serviced_energy", ctypes.c_uint64),
        ("ri_interval_max_phys_footprint", ctypes.c_uint64),
        ("ri_runnable_time", ctypes.c_uint64),
        ("_pad", ctypes.c_uint64 * 16),
    ]


_LIBSYSTEM = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
_LIBSYSTEM.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
_LIBSYSTEM.proc_pid_rusage.restype = ctypes.c_int


class _MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


_LIBSYSTEM.mach_timebase_info.argtypes = [ctypes.POINTER(_MachTimebaseInfo)]
_LIBSYSTEM.mach_timebase_info.restype = ctypes.c_int
_TIMEBASE = _MachTimebaseInfo()
_LIBSYSTEM.mach_timebase_info(ctypes.byref(_TIMEBASE))
_MACH_NUMER = int(_TIMEBASE.numer or 1)
_MACH_DENOM = int(_TIMEBASE.denom or 1)


def rusage_footprint_bytes(pid: int) -> tuple[int, int, int]:
    """Returns (phys_footprint, lifetime_max_phys_footprint, resident_size) in bytes."""
    info = _RusageInfoV4()
    ret = _LIBSYSTEM.proc_pid_rusage(pid, 4, ctypes.byref(info))
    if ret != 0:
        return (0, 0, 0)
    return (
        int(info.ri_phys_footprint),
        int(info.ri_lifetime_max_phys_footprint),
        int(info.ri_resident_size),
    )


def find_descendant_pids(root_pid: int) -> list[tuple[int, str]]:
    """Find any live child/helper processes owned by root_pid."""
    proc = subprocess.run(
        ["ps", "-eo", "pid=,ppid=,comm="],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return []
    children_map: dict[int, list[tuple[int, str]]] = {}
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            comm = parts[2]
        except ValueError:
            continue
        children_map.setdefault(ppid, []).append((pid, comm))

    result: list[tuple[int, str]] = []
    queue = [root_pid]
    seen = {root_pid}
    while queue:
        cur = queue.pop(0)
        for cpid, comm in children_map.get(cur, []):
            if cpid not in seen:
                seen.add(cpid)
                result.append((cpid, comm))
                queue.append(cpid)
    return result


def measure_footprint_cli(pid: int) -> tuple[int, int]:
    """Runs macOS `footprint -p <pid> -f bytes --noCategories`.

    Returns (phys_footprint_bytes, phys_footprint_peak_bytes).
    Falls back to libproc `proc_pid_rusage` if `footprint` fails.
    """
    proc = subprocess.run(
        ["footprint", "-p", str(pid), "-f", "bytes", "--noCategories"],
        capture_output=True,
        text=True,
        check=False,
        timeout=20,
    )
    cur_b = 0
    peak_b = 0
    if proc.returncode == 0:
        m_cur = re.search(r"phys_footprint:\s*(\d+)\s*B", proc.stdout)
        m_peak = re.search(r"phys_footprint_peak:\s*(\d+)\s*B", proc.stdout)
        if m_cur:
            cur_b = int(m_cur.group(1))
        if m_peak:
            peak_b = int(m_peak.group(1))
        if cur_b == 0:
            m_hdr = re.search(r"Footprint:\s*(\d+)\s*B", proc.stdout)
            if m_hdr:
                cur_b = int(m_hdr.group(1))
    ru_cur, ru_peak, _ = rusage_footprint_bytes(pid)
    if cur_b == 0:
        cur_b = ru_cur
    peak_b = max(peak_b, ru_peak, cur_b)
    return (cur_b, peak_b)


def measure_tree_footprint(pid: int) -> dict[str, Any]:
    main_cur, main_peak = measure_footprint_cli(pid)
    helpers: list[dict[str, Any]] = []
    helper_cur_total = 0
    helper_peak_total = 0
    for cpid, comm in find_descendant_pids(pid):
        c_cur, c_peak = rusage_footprint_bytes(cpid)[:2]
        if c_cur > 0 or c_peak > 0:
            helpers.append({"pid": cpid, "comm": comm, "footprint_b": c_cur, "peak_b": c_peak})
            helper_cur_total += c_cur
            helper_peak_total += c_peak
    return {
        "main_b": main_cur,
        "main_peak_b": main_peak,
        "helpers_b": helper_cur_total,
        "helpers_peak_b": helper_peak_total,
        "total_b": main_cur + helper_cur_total,
        "total_peak_b": main_peak + helper_peak_total,
        "helpers": helpers,
    }


def mb(nbytes: int) -> float:
    return round(nbytes / (1024.0 * 1024.0), 2)


class PeakSampler:
    def __init__(self, pid: int, interval: float = 0.1) -> None:
        self.pid = pid
        self.interval = interval
        self.peak_b = 0
        self.samples: list[int] = []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> int:
        self._stop.set()
        self._thread.join(timeout=2.0)
        return self.peak_b

    def _run(self) -> None:
        while not self._stop.is_set():
            cur, pk, _ = rusage_footprint_bytes(self.pid)
            if cur > 0:
                self.samples.append(cur)
                if cur > self.peak_b:
                    self.peak_b = cur
            if pk > self.peak_b:
                self.peak_b = pk
            self._stop.wait(self.interval)


def resolve_real_folders() -> dict[str, Path]:
    home = Path.home()
    downloads = home / "Downloads"
    icloud = home / "Library" / "Mobile Documents" / "com~apple~CloudDocs"
    documents = home / "Documents"
    applications = Path("/Applications")
    desktop_pics = Path("/System/Library/Desktop Pictures")
    if not desktop_pics.is_dir():
        desktop_pics = Path("/Library/Desktop Pictures")
    if not desktop_pics.is_dir():
        desktop_pics = documents

    for name, p in [("Downloads", downloads), ("iCloud Drive", icloud), ("Applications", applications)]:
        if not p.is_dir():
            raise FileNotFoundError(f"Required real folder missing: {name} ({p})")

    return {
        "home": home,
        "downloads": downloads,
        "icloud": icloud,
        "documents": documents if documents.is_dir() else home,
        "applications": applications,
        "desktop_pics": desktop_pics,
    }


def list_sample_image_names(folder: Path, limit: int = 8) -> list[str]:
    exts = {".png", ".jpg", ".jpeg", ".heic", ".webp", ".gif", ".pdf", ".tif", ".tiff"}
    names: list[str] = []
    try:
        for entry in sorted(folder.iterdir(), key=lambda p: p.name.lower()):
            if entry.is_file() and not entry.name.startswith(".") and entry.suffix.lower() in exts:
                names.append(entry.name)
                if len(names) >= limit:
                    break
    except OSError:
        pass
    return names


def wait_for_qa(proc: subprocess.Popen[bytes], client: QaClient, timeout: float = 25.0) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"CrimsonPath exited prematurely with code {proc.returncode}")
        try:
            if client.ping().get("ok"):
                st = client.state()
                if st.get("ok"):
                    return st
        except Exception:
            pass
        time.sleep(0.05)
    raise TimeoutError("Timed out waiting for CrimsonPath QA server")


def terminate_pid_cleanly(proc: subprocess.Popen[bytes], client: Optional[QaClient]) -> None:
    if proc.poll() is not None:
        return
    if client is not None:
        try:
            client.quit()
        except Exception:
            pass
        for _ in range(25):
            if proc.poll() is not None:
                return
            time.sleep(0.1)
    if proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=4.0)
        except Exception:
            pass
    if proc.poll() is None:
        try:
            proc.kill()
            proc.wait(timeout=3.0)
        except Exception:
            pass


def run_scenario(
    app_bin: Path,
    profile_base: Path,
    scenario_id: str,
    title: str,
    initial_root: Path,
    drive_fn: Callable[[QaClient, dict[str, Path]], dict[str, Any]],
    folders: dict[str, Path],
    settle_sec: float,
    idle_sec: float,
    extra_args: Optional[list[str]] = None,
) -> dict[str, Any]:
    prof_dir = profile_base / f"membench-{scenario_id}"
    if prof_dir.exists():
        shutil.rmtree(prof_dir)
    prof_dir.mkdir(parents=True, exist_ok=True)

    qa_port = pick_free_port()
    cmd = [
        str(app_bin),
        "--profile-dir",
        str(prof_dir),
        "--root",
        str(initial_root),
        "--qa-port",
        str(qa_port),
        "--light",
    ]
    if extra_args:
        cmd.extend(extra_args)

    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    client = QaClient("127.0.0.1", qa_port, timeout=20.0)
    sampler = PeakSampler(proc.pid, interval=0.1)
    sampler.start()

    try:
        st_start = wait_for_qa(proc, client)
        startup = measure_tree_footprint(proc.pid)

        # Let initial Metal window & directory finish first render pass
        time.sleep(0.4)
        extra_meta = drive_fn(client, folders)

        # Wait for async icons/thumbnails/metadata to settle (measure before querying QA state
        # so the TCP query itself does not wake the Metal renderer right before `footprint`).
        time.sleep(settle_sec)
        loaded = measure_tree_footprint(proc.pid)

        # Idle measurement
        time.sleep(idle_sec)
        idle = measure_tree_footprint(proc.pid)
        st_idle = client.state()

        sampled_peak_b = sampler.stop()
        peak_b = max(
            sampled_peak_b,
            startup["total_peak_b"],
            loaded["total_peak_b"],
            idle["total_peak_b"],
        )

        return {
            "id": scenario_id,
            "title": title,
            "startup_mb": mb(startup["total_b"]),
            "loaded_mb": mb(loaded["total_b"]),
            "idle_mb": mb(idle["total_b"]),
            "peak_mb": mb(peak_b),
            "startup_b": startup["total_b"],
            "loaded_b": loaded["total_b"],
            "idle_b": idle["total_b"],
            "peak_b": peak_b,
            "helpers_loaded_mb": mb(loaded["helpers_b"]),
            "helpers_idle_mb": mb(idle["helpers_b"]),
            "helpers": idle["helpers"],
            "state_start": {
                "path": st_start.get("active_path"),
                "entries": st_start.get("entry_count"),
                "windows": st_start.get("window_count"),
                "tabs": st_start.get("tab_count"),
            },
            "state_idle": {
                "path": st_idle.get("active_path"),
                "entries": st_idle.get("entry_count"),
                "view_mode": st_idle.get("view_mode"),
                "layout": st_idle.get("layout"),
                "windows": st_idle.get("window_count"),
                "tabs": st_idle.get("tab_count"),
                "closed_tabs": st_idle.get("closed_tabs_count"),
            },
            "extra": extra_meta,
        }
    finally:
        sampler.stop()
        terminate_pid_cleanly(proc, client)


def drive_single_window(client: QaClient, _folders: dict[str, Path]) -> dict[str, Any]:
    return {}


def drive_many_files_thumbs(client: QaClient, folders: dict[str, Path]) -> dict[str, Any]:
    dl = folders["downloads"]
    client.action("set_view_mode", "grid")
    time.sleep(0.8)
    samples = list_sample_image_names(dl, limit=10)
    selected_count = 0
    for name in samples:
        res = client.action("select_entry", name)
        if res.get("ok"):
            selected_count += 1
        time.sleep(0.15)
    # Switch to list and back to grid to exercise both list icons and grid thumbnails
    client.action("set_view_mode", "list")
    time.sleep(0.6)
    client.action("set_view_mode", "grid")
    time.sleep(0.8)
    return {"sample_images_selected": selected_count, "sample_images": samples[:5]}


def drive_multi_tabs_panes(client: QaClient, folders: dict[str, Path]) -> dict[str, Any]:
    # Configure 2 panes on first tab
    client.action("set_layout", "side_by_side")
    time.sleep(0.3)
    client.action("focus_pane", index=1)
    client.action("open_folder", str(folders["applications"]))
    time.sleep(0.4)

    # Open 3 more tabs pointing at real folders
    client.action("new_tab", str(folders["icloud"]))
    time.sleep(0.5)
    client.action("new_tab", str(folders["documents"]))
    time.sleep(0.5)
    client.action("new_tab", str(folders["desktop_pics"]))
    time.sleep(0.5)

    # Open 3 panes in the active tab
    client.action("set_layout", "three_columns")
    time.sleep(0.3)
    client.action("focus_pane", index=1)
    client.action("open_folder", str(folders["downloads"]))
    time.sleep(0.5)
    client.action("focus_pane", index=2)
    client.action("open_folder", str(folders["icloud"]))
    time.sleep(0.5)

    # Cycle through tabs to ensure every tab has rendered
    for _ in range(4):
        client.action("next_tab")
        time.sleep(0.35)
    return {}


def drive_nav_and_close(client: QaClient, folders: dict[str, Path]) -> dict[str, Any]:
    # Open a second window on Downloads
    client.action("new_window", str(folders["downloads"]))
    time.sleep(0.8)

    # Open multiple tabs and navigate repeatedly across real folders
    client.action("new_tab", str(folders["icloud"]))
    time.sleep(0.5)
    client.action("new_tab", str(folders["documents"]))
    time.sleep(0.5)
    client.action("new_tab", str(folders["desktop_pics"]))
    time.sleep(0.5)

    hop_sequence = [
        folders["downloads"],
        folders["icloud"],
        folders["applications"],
        folders["desktop_pics"],
        folders["documents"],
        folders["downloads"],
        folders["icloud"],
        folders["applications"],
        folders["downloads"],
        folders["desktop_pics"],
    ]
    for target in hop_sequence:
        client.action("open_folder", str(target))
        time.sleep(0.25)

    # Exercise back/forward navigation
    for _ in range(4):
        client.action("navigate_back")
        time.sleep(0.15)
    for _ in range(2):
        client.action("navigate_fwd")
        time.sleep(0.15)

    st_before_close = client.state()

    # Close all extra tabs in the second window, then close the second window
    client.action("close_other_tabs")
    time.sleep(0.3)
    client.action("close_tab")
    time.sleep(0.5)

    # If still >1 window, merge and close extra tabs so we end at 1 window, 1 tab
    st_mid = client.state()
    if int(st_mid.get("window_count", 1)) > 1:
        client.action("merge_all_windows")
        time.sleep(0.4)
    if int(client.state().get("tab_count", 1)) > 1:
        client.action("close_other_tabs")
        time.sleep(0.4)

    # Navigate remaining single window/tab back to Applications
    client.action("open_folder", str(folders["applications"]))
    time.sleep(0.4)

    return {
        "hops": len(hop_sequence) + 6,
        "before_close_windows": st_before_close.get("window_count"),
        "before_close_tabs": st_before_close.get("tab_count"),
    }


def build_scenarios(folders: dict[str, Path]) -> list[tuple[str, str, Path, Callable[[QaClient, dict[str, Path]], dict[str, Any]]]]:
    return [
        ("1_downloads", "Single window: Downloads", folders["downloads"], drive_single_window),
        ("2_icloud", "Single window: iCloud Drive", folders["icloud"], drive_single_window),
        ("3_many_files_thumbs", "Many files & thumbnails (Downloads Grid)", folders["downloads"], drive_many_files_thumbs),
        ("4_multi_tabs_panes", "Multiple tabs & panes (4 tabs, 2-3 panes)", folders["downloads"], drive_multi_tabs_panes),
        ("5_nav_and_close", "Repeated navigation, then close tabs & windows", folders["applications"], drive_nav_and_close),
    ]


def print_table(app_path: Path, results: list[dict[str, Any]]) -> None:
    print(f"\nCrimsonPath Memory Benchmark: {app_path}")
    print("=" * 94)
    hdr = f"{'Scenario':<46} {'Startup':>9} {'Loaded':>9} {'Idle':>9} {'Peak':>9} {'Helpers':>8}"
    print(hdr)
    print("-" * 94)
    for r in results:
        print(
            f"{r['title']:<46} "
            f"{r['startup_mb']:>7.1f}MB "
            f"{r['loaded_mb']:>7.1f}MB "
            f"{r['idle_mb']:>7.1f}MB "
            f"{r['peak_mb']:>7.1f}MB "
            f"{r['helpers_idle_mb']:>6.1f}MB"
        )
    print("=" * 94)
    for r in results:
        st = r["state_idle"]
        print(
            f"  [{r['id']}] path={st.get('path')} entries={st.get('entries')} "
            f"view={st.get('view_mode')} layout={st.get('layout')} "
            f"wins={st.get('windows')} tabs={st.get('tabs')}"
        )


def rusage_cpu_ns(pid: int) -> int:
    info = _RusageInfoV4()
    ret = _LIBSYSTEM.proc_pid_rusage(pid, 4, ctypes.byref(info))
    if ret != 0:
        return 0
    ticks = int(info.ri_user_time) + int(info.ri_system_time)
    return (ticks * _MACH_NUMER) // _MACH_DENOM


def measure_idle_cpu_pct(pid: int, duration_sec: float = 4.0) -> float:
    c0 = rusage_cpu_ns(pid)
    t0 = time.monotonic()
    time.sleep(duration_sec)
    c1 = rusage_cpu_ns(pid)
    t1 = time.monotonic()
    dt = max(1e-6, t1 - t0)
    return round(((c1 - c0) / (dt * 1e9)) * 100.0, 2)


def measure_footprint_categories(pid: int) -> dict[str, Any]:
    """Runs `footprint -p <pid> -f bytes` and extracts total + key category bytes."""
    proc = subprocess.run(
        ["footprint", "-p", str(pid), "-f", "bytes"],
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    cats: dict[str, int] = {
        "iosurface_b": 0,
        "ioaccelerator_b": 0,
        "malloc_b": 0,
        "unmapped_gfx_b": 0,
        "unmapped_b": 0,
    }
    cur_b = 0
    peak_b = 0
    if proc.returncode == 0:
        m_cur = re.search(r"phys_footprint:\s*(\d+)\s*B", proc.stdout)
        m_peak = re.search(r"phys_footprint_peak:\s*(\d+)\s*B", proc.stdout)
        if m_cur:
            cur_b = int(m_cur.group(1))
        if m_peak:
            peak_b = int(m_peak.group(1))
        if cur_b == 0:
            m_hdr = re.search(r"Footprint:\s*(\d+)\s*B", proc.stdout)
            if m_hdr:
                cur_b = int(m_hdr.group(1))
        for line in proc.stdout.splitlines():
            m = re.match(r"^\s*(\d+)\s+B\s+\d+\s+B\s+\d+\s+B\s+\d+\s+(.+?)\s*$", line)
            if not m:
                continue
            val = int(m.group(1))
            name = m.group(2)
            if name == "IOSurface":
                cats["iosurface_b"] += val
            elif name.startswith("IOAccelerator"):
                cats["ioaccelerator_b"] += val
            elif name.startswith("Malloc"):
                cats["malloc_b"] += val
            elif name == "Owned physical footprint (unmapped) (graphics)":
                cats["unmapped_gfx_b"] += val
            elif name == "Owned physical footprint (unmapped)":
                cats["unmapped_b"] += val
    ru_cur, ru_peak, _ = rusage_footprint_bytes(pid)
    if cur_b == 0:
        cur_b = ru_cur
    peak_b = max(peak_b, ru_peak, cur_b)
    return {
        "total_b": cur_b,
        "peak_b": peak_b,
        "total_mb": mb(cur_b),
        "peak_mb": mb(peak_b),
        "iosurface_mb": mb(cats["iosurface_b"]),
        "ioaccelerator_mb": mb(cats["ioaccelerator_b"]),
        "malloc_mb": mb(cats["malloc_b"]),
        "unmapped_gfx_mb": mb(cats["unmapped_gfx_b"]),
        "unmapped_mb": mb(cats["unmapped_b"]),
    }


def binary_supports_view_flag(app_bin: Path) -> bool:
    p = subprocess.run([str(app_bin), "--help"], capture_output=True, text=True, check=False, timeout=10)
    # Test `--view` support directly (older `before` binary rejects unknown flags with exit 2).
    p2 = subprocess.run([str(app_bin), "--view", "list", "--help"], capture_output=True, text=True, check=False, timeout=10)
    return p2.returncode == 0 and p.returncode == 0


def send_ipc_open(sock_path: Path, folder: str, retries: int = 4) -> None:
    last_err: Optional[Exception] = None
    for _ in range(retries):
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(5.0)
            s.connect(str(sock_path))
            s.sendall((folder + "\n").encode("utf-8"))
            s.close()
            return
        except Exception as exc:
            last_err = exc
            time.sleep(0.1)
    if last_err is not None:
        raise last_err


def run_noqa_multi_window(
    app_bin: Path,
    profile_base: Path,
    label: str,
    window_folders: list[str],
    view: str = "icon",
    settle_sec: float = 10.0,
    measure_cpu: bool = False,
) -> dict[str, Any]:
    """Launches CrimsonPath WITHOUT --qa-port and opens N windows via single-instance IPC."""
    prof_dir = profile_base / f"noqa-{label}-{view}-{len(window_folders)}"
    if prof_dir.exists():
        shutil.rmtree(prof_dir)
    prof_dir.mkdir(parents=True, exist_ok=True)

    cmd = [
        str(app_bin),
        "--profile-dir",
        str(prof_dir),
        "--root",
        window_folders[0],
        "--light",
    ]
    if binary_supports_view_flag(app_bin):
        cmd.extend(["--view", view])

    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    sampler = PeakSampler(proc.pid, interval=0.05)
    sampler.start()
    try:
        sock = prof_dir / "instance.sock"
        for _ in range(120):
            if proc.poll() is not None:
                raise RuntimeError(f"CrimsonPath exited prematurely ({proc.returncode})")
            if sock.exists():
                break
            time.sleep(0.05)
        time.sleep(0.8)
        after_launch = measure_footprint_categories(proc.pid)

        for folder in window_folders[1:]:
            send_ipc_open(sock, folder)
            time.sleep(0.8)

        time.sleep(settle_sec)
        settled = measure_footprint_categories(proc.pid)
        idle_cpu = measure_idle_cpu_pct(proc.pid, 4.0) if measure_cpu else None
        sampled_peak = sampler.stop()
        peak_b = max(sampled_peak, after_launch["peak_b"], settled["peak_b"], settled["total_b"])
        return {
            "label": label,
            "windows": len(window_folders),
            "view": view,
            "after_launch_mb": after_launch["total_mb"],
            "settled_mb": settled["total_mb"],
            "peak_mb": mb(peak_b),
            "categories": settled,
            "idle_cpu_pct": idle_cpu,
        }
    finally:
        sampler.stop()
        terminate_pid_cleanly(proc, None)


def run_open_close_cycles(
    app_bin: Path,
    profile_base: Path,
    folder: str,
    view: str = "icon",
    settle_sec: float = 8.0,
) -> dict[str, Any]:
    """Opens 4 windows, settles, closes 3 back to 1, settles, repeats a 2nd cycle to separate cache from leak."""
    prof_dir = profile_base / f"cycles-{view}"
    if prof_dir.exists():
        shutil.rmtree(prof_dir)
    prof_dir.mkdir(parents=True, exist_ok=True)
    port = pick_free_port()
    cmd = [
        str(app_bin),
        "--profile-dir",
        str(prof_dir),
        "--root",
        folder,
        "--qa-port",
        str(port),
        "--light",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    client = QaClient("127.0.0.1", port, timeout=20.0)
    sampler = PeakSampler(proc.pid, interval=0.1)
    sampler.start()
    try:
        wait_for_qa(proc, client)
        client.action("set_view_mode", "grid" if view == "icon" else view)
        time.sleep(settle_sec)
        base_1 = measure_footprint_categories(proc.pid)

        cycles: list[dict[str, Any]] = []
        for cyc in (1, 2):
            for _ in range(3):
                client.action("new_window", folder)
                time.sleep(0.8)
            time.sleep(settle_sec)
            open_4 = measure_footprint_categories(proc.pid)

            for _ in range(3):
                client.action("close_tab")
                time.sleep(0.5)
            st_after = client.state()
            if int(st_after.get("window_count", 1)) > 1:
                client.action("merge_all_windows")
                time.sleep(0.4)
                client.action("close_other_tabs")
                time.sleep(0.4)
            time.sleep(settle_sec)
            closed_1 = measure_footprint_categories(proc.pid)
            cycles.append({
                "cycle": cyc,
                "open_4_mb": open_4["total_mb"],
                "open_4_iosurface_mb": open_4["iosurface_mb"],
                "closed_1_mb": closed_1["total_mb"],
                "closed_1_iosurface_mb": closed_1["iosurface_mb"],
                "closed_1_malloc_mb": closed_1["malloc_mb"],
            })

        peak_b = max(sampler.stop(), base_1["peak_b"])
        return {
            "view": view,
            "base_1_mb": base_1["total_mb"],
            "base_1_iosurface_mb": base_1["iosurface_mb"],
            "base_1_malloc_mb": base_1["malloc_mb"],
            "peak_mb": mb(peak_b),
            "cycles": cycles,
            "cycle2_minus_cycle1_mb": round(cycles[1]["closed_1_mb"] - cycles[0]["closed_1_mb"], 2),
        }
    finally:
        sampler.stop()
        terminate_pid_cleanly(proc, client)


def run_finder_comparison_suite(
    after_bin: Path,
    before_bin: Optional[Path],
    profile_base: Path,
    fixture: Path,
    settle_sec: float = 10.0,
    run_finder: bool = True,
) -> dict[str, Any]:
    finder_script = REPO_ROOT / "qa" / "finder_bench.py"
    finder_rows: dict[tuple[str, int], dict[str, Any]] = {}
    if run_finder:
        for view in ("list", "icon"):
            print(f"Measuring Finder ({view}, 1 & 4 windows) on {fixture} ...", flush=True)
            out = subprocess.check_output(
                ["python3", str(finder_script), str(fixture), "--windows", "1", "4", "--view", view, "--settle", str(max(10.0, settle_sec))],
                text=True,
                timeout=240,
            )
            for item in json.loads(out):
                finder_rows[(view, int(item["windows"]))] = item

    rows: list[dict[str, Any]] = []
    for view in ("list", "icon"):
        for nw in (1, 4):
            print(f"Measuring AFTER CrimsonPath (NO-QA, {view}, {nw} win) ...", flush=True)
            after_r = run_noqa_multi_window(
                after_bin, profile_base, f"after-{view}", [str(fixture)] * nw, view=view, settle_sec=settle_sec
            )
            before_r: Optional[dict[str, Any]] = None
            if before_bin is not None:
                if view == "icon" or binary_supports_view_flag(before_bin):
                    print(f"Measuring BEFORE CrimsonPath (NO-QA, {view}, {nw} win) ...", flush=True)
                    before_r = run_noqa_multi_window(
                        before_bin, profile_base, f"before-{view}", [str(fixture)] * nw, view=view, settle_sec=settle_sec
                    )
            f_r = finder_rows.get((view, nw))
            rows.append({
                "view": view,
                "windows": nw,
                "before": before_r,
                "after": after_r,
                "finder": f_r,
            })

    print("\n=== Same-View Comparison: Before vs After vs Finder (/tmp/cp2bench/Documents, 1360x860, NO-QA) ===")
    print("=" * 116)
    print(f"{'Case':<16} {'Before Sett/Pk':>16} {'After Sett/Pk':>16} {'Finder Sett/Pk':>16} {'vs Before':>14} {'Sett vs Fnd':>13} {'Peak vs Fnd':>13}")
    print("-" * 116)
    for row in rows:
        label = f"{row['view']} {row['windows']}w"
        a = row["after"]
        b = row["before"]
        f = row["finder"]
        b_str = f"{b['settled_mb']:5.1f}/{b['peak_mb']:5.1f}" if b else "n/a (grid-def)"
        a_str = f"{a['settled_mb']:5.1f}/{a['peak_mb']:5.1f}"
        f_str = f"{f['finder_settled_mb']:5.1f}/{f['finder_peak_mb']:5.1f}" if f else "n/a"
        vs_b = f"{(a['settled_mb'] - b['settled_mb']) / b['settled_mb'] * 100:+.1f}%" if b else "n/a"
        vs_fs = ("PASS " if a["settled_mb"] < f["finder_settled_mb"] else "FAIL ") + f"({a['settled_mb'] - f['finder_settled_mb']:+.0f})" if f else "n/a"
        vs_fp = ("PASS " if a["peak_mb"] < f["finder_peak_mb"] else "FAIL ") + f"({a['peak_mb'] - f['finder_peak_mb']:+.0f})" if f else "n/a"
        print(f"{label:<16} {b_str:>16} {a_str:>16} {f_str:>16} {vs_b:>14} {vs_fs:>13} {vs_fp:>13}")
    print("=" * 116)
    return {"fixture": str(fixture), "rows": rows}


def main() -> int:
    parser = argparse.ArgumentParser(description="Measure CrimsonPath memory footprint across QA, multi-window NO-QA, and Finder comparison suites.")
    parser.add_argument("app", help="Path to CrimsonPath.app (or executable)")
    parser.add_argument("--before", default="", help="Optional baseline CrimsonPath.app for before/after comparison")
    parser.add_argument("--multi", action="store_true", help="Run NO-QA multi-window (1/4/10, same & diff folders, 2 open/close cycles, idle CPU)")
    parser.add_argument("--vs-finder", action="store_true", help="Run same-view comparison vs Finder on /tmp/cp2bench/Documents")
    parser.add_argument("--skip-finder", action="store_true", help="With --vs-finder, skip invoking qa/finder_bench.py")
    parser.add_argument("--fixture", default="/tmp/cp2bench/Documents", help="Fixture folder for Finder/multi-window comparison")
    parser.add_argument("--json", dest="json_out", default="", help="Optional path to save full JSON report")
    parser.add_argument("--profile-dir", default=str(DEFAULT_PROFILE_BASE), help="Base profile directory")
    parser.add_argument("--settle", type=float, default=3.0, help="Seconds to wait after scenario load (default: 3.0; multi uses >=10.0)")
    parser.add_argument("--idle", type=float, default=5.0, help="Seconds to wait for idle measurement (default: 5.0)")
    parser.add_argument("--scenario", default="", help="Optional substring filter to run specific QA scenario(s)")
    args = parser.parse_args()

    app_path = Path(args.app).expanduser().resolve()
    app_bin = resolve_app_binary(str(app_path))
    before_bin = resolve_app_binary(str(Path(args.before).expanduser().resolve())) if args.before else None
    folders = resolve_real_folders()
    profile_base = Path(args.profile_dir).expanduser().resolve()
    profile_base.mkdir(parents=True, exist_ok=True)
    fixture = Path(args.fixture).expanduser().resolve()

    payload: dict[str, Any] = {
        "app": str(app_path),
        "binary": str(app_bin),
        "before": args.before or None,
    }

    if args.vs_finder:
        payload["vs_finder"] = run_finder_comparison_suite(
            after_bin=app_bin,
            before_bin=before_bin,
            profile_base=profile_base,
            fixture=fixture,
            settle_sec=max(10.0, args.settle),
            run_finder=not args.skip_finder,
        )

    if args.multi:
        msettle = max(10.0, args.settle)
        diff_folders = [
            str(folders["downloads"]),
            str(fixture),
            str(folders["applications"]),
            str(folders["icloud"]),
        ]
        multi_out: dict[str, Any] = {}
        for tag, bbin in ([("before", before_bin)] if before_bin else []) + [("after", app_bin)]:
            assert bbin is not None
            print(f"\n--- Running NO-QA Multi-Window Suite for {tag.upper()} ({bbin}) ---", flush=True)
            print(f"  [{tag}] same_1 (1 win + idle CPU)...", flush=True)
            s1 = run_noqa_multi_window(bbin, profile_base, f"{tag}-same1", [str(fixture)], view="icon", settle_sec=msettle, measure_cpu=True)
            print(f"    -> launch={s1['after_launch_mb']:.1f}MB settled={s1['settled_mb']:.1f}MB peak={s1['peak_mb']:.1f}MB cpu={s1['idle_cpu_pct']}%", flush=True)
            print(f"  [{tag}] same_2 (2 wins + idle CPU)...", flush=True)
            s2 = run_noqa_multi_window(bbin, profile_base, f"{tag}-same2", [str(fixture)] * 2, view="icon", settle_sec=msettle, measure_cpu=True)
            print(f"    -> settled={s2['settled_mb']:.1f}MB peak={s2['peak_mb']:.1f}MB cpu={s2['idle_cpu_pct']}%", flush=True)
            print(f"  [{tag}] same_4 (4 wins same folder)...", flush=True)
            s4 = run_noqa_multi_window(bbin, profile_base, f"{tag}-same4", [str(fixture)] * 4, view="icon", settle_sec=msettle)
            print(f"    -> settled={s4['settled_mb']:.1f}MB peak={s4['peak_mb']:.1f}MB cats={s4['categories']}", flush=True)
            print(f"  [{tag}] same_10 (10 wins same folder)...", flush=True)
            s10 = run_noqa_multi_window(bbin, profile_base, f"{tag}-same10", [str(fixture)] * 10, view="icon", settle_sec=max(12.0, msettle))
            print(f"    -> settled={s10['settled_mb']:.1f}MB peak={s10['peak_mb']:.1f}MB cats={s10['categories']}", flush=True)
            print(f"  [{tag}] diff_4 (4 wins different folders incl. images)...", flush=True)
            d4 = run_noqa_multi_window(bbin, profile_base, f"{tag}-diff4", diff_folders, view="icon", settle_sec=msettle)
            print(f"    -> settled={d4['settled_mb']:.1f}MB peak={d4['peak_mb']:.1f}MB cats={d4['categories']}", flush=True)
            print(f"  [{tag}] open_close_cycles (2 cycles: 1->4->1->4->1)...", flush=True)
            cyc = run_open_close_cycles(bbin, profile_base, str(fixture), view="icon", settle_sec=max(8.0, args.settle))
            print(f"    -> base={cyc['base_1_mb']:.1f}MB c1_open={cyc['cycles'][0]['open_4_mb']:.1f}MB c1_closed={cyc['cycles'][0]['closed_1_mb']:.1f}MB c2_open={cyc['cycles'][1]['open_4_mb']:.1f}MB c2_closed={cyc['cycles'][1]['closed_1_mb']:.1f}MB", flush=True)
            multi_out[tag] = {
                "same_1": s1,
                "same_2": s2,
                "same_4": s4,
                "same_10": s10,
                "diff_4": d4,
                "open_close_cycles": cyc,
            }
            print(
                f"[{tag}] 1w={s1['settled_mb']:.1f}MB (pk {s1['peak_mb']:.1f}, cpu {s1['idle_cpu_pct']}%) | "
                f"2w cpu={s2['idle_cpu_pct']}% | "
                f"4w same={s4['settled_mb']:.1f}MB (pk {s4['peak_mb']:.1f}, IOSurf {s4['categories']['iosurface_mb']:.1f}, Malloc {s4['categories']['malloc_mb']:.1f}, IOAcc {s4['categories']['ioaccelerator_mb']:.1f}) | "
                f"10w same={s10['settled_mb']:.1f}MB (pk {s10['peak_mb']:.1f}) | "
                f"4w diff={d4['settled_mb']:.1f}MB (pk {d4['peak_mb']:.1f}) | "
                f"cycles c1={cyc['cycles'][0]['closed_1_mb']:.1f}MB c2={cyc['cycles'][1]['closed_1_mb']:.1f}MB (Δ={cyc['cycle2_minus_cycle1_mb']:+.1f}MB)",
                flush=True,
            )
        payload["multi"] = multi_out

    if not args.multi and not args.vs_finder:
        scenarios = build_scenarios(folders)
        if args.scenario:
            scenarios = [s for s in scenarios if args.scenario.lower() in s[0].lower() or args.scenario.lower() in s[1].lower()]
            if not scenarios:
                print(f"No scenarios matched '{args.scenario}'", file=sys.stderr)
                return 2

        results: list[dict[str, Any]] = []
        for sid, title, root, fn in scenarios:
            print(f"Running {sid}: {title} ...", flush=True)
            res = run_scenario(
                app_bin=app_bin,
                profile_base=profile_base,
                scenario_id=sid,
                title=title,
                initial_root=root,
                drive_fn=fn,
                folders=folders,
                settle_sec=args.settle,
                idle_sec=args.idle,
            )
            results.append(res)
            print(
                f"  -> startup={res['startup_mb']:.1f}MB loaded={res['loaded_mb']:.1f}MB "
                f"idle={res['idle_mb']:.1f}MB peak={res['peak_mb']:.1f}MB",
                flush=True,
            )

        print_table(app_path, results)
        payload["settle_sec"] = args.settle
        payload["idle_sec"] = args.idle
        payload["results"] = results

    if args.json_out:
        out_p = Path(args.json_out).expanduser().resolve()
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        print(f"\nSaved JSON report to {out_p}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
