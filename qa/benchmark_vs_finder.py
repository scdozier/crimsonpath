#!/usr/bin/env python3
"""Reproducible Benchmark: CrimsonPath.app vs macOS Finder.

Measures bundle footprint, cold launch / window creation latency, directory
navigation & listing across 50 / 500 / 2,000 files and /Applications,
search latency (CrimsonPath ⌘K vs Spotlight mdfind), resident memory (RSS),
and batch Tidy + Undo throughput on the live macOS host.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_qa import QaClient, pick_free_port, resolve_app_binary, seed_qa_workspace  # type: ignore


def du_kb(path: Path) -> int:
    proc = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True, check=False)
    if proc.returncode == 0 and proc.stdout.strip():
        return int(proc.stdout.strip().split()[0])
    return 0


def rss_mb_for_pid(pid: int) -> float:
    proc = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, check=False)
    if proc.returncode == 0 and proc.stdout.strip():
        return round(int(proc.stdout.strip()) / 1024.0, 1)
    return 0.0


def find_finder_pid() -> int:
    proc = subprocess.run(["pgrep", "-x", "Finder"], capture_output=True, text=True, check=False)
    if proc.returncode == 0 and proc.stdout.strip():
        return int(proc.stdout.strip().splitlines()[0])
    return 0


def osascript_ms(script: str, timeout: float = 20.0) -> tuple[bool, float, str]:
    t0 = time.perf_counter()
    try:
        proc = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        return False, 0.0, "Finder did not answer: allow this app under Privacy & Security > Automation"
    dt_ms = (time.perf_counter() - t0) * 1000.0
    out = (proc.stdout or proc.stderr or "").strip()
    return proc.returncode == 0, round(dt_ms, 2), out


def seed_scale_folder(parent: Path, name: str, count: int) -> Path:
    d = parent / name
    d.mkdir(parents=True, exist_ok=True)
    exts = [".md", ".txt", ".json", ".pdf", ".png"]
    for i in range(count):
        ext = exts[i % len(exts)]
        (d / f"item_{i:04d}{ext}").write_bytes(f"CrimsonPath benchmark file #{i}\n".encode("utf-8"))
    return d


def timed_stats(samples_ms: list[float]) -> dict[str, float]:
    s = sorted(samples_ms)
    return {
        "runs": len(s),
        "median_ms": round(statistics.median(s), 2),
        "min_ms": round(s[0], 2),
        "max_ms": round(s[-1], 2),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark CrimsonPath.app vs macOS Finder")
    parser.add_argument("--app", default="build/CrimsonPath.app", help="Path to CrimsonPath.app")
    parser.add_argument("--out-dir", default="qa/artifacts", help="Output directory for JSON/MD reports")
    args = parser.parse_args()

    app_bundle = Path(args.app).resolve()
    app_bin = resolve_app_binary(str(app_bundle))
    finder_bundle = Path("/System/Library/CoreServices/Finder.app")
    finder_bin = finder_bundle / "Contents/MacOS/Finder"

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    cp_bundle_kb = du_kb(app_bundle) if app_bundle.exists() else du_kb(app_bin)
    cp_bin_kb = round(app_bin.stat().st_size / 1024)
    finder_bundle_kb = du_kb(finder_bundle)
    finder_bin_kb = round(finder_bin.stat().st_size / 1024) if finder_bin.exists() else 0

    report: dict[str, Any] = {
        "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "machine": {
            "macos": subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip(),
            "cpu": subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip(),
        },
        "footprint": {
            "crimsonpath_app_mb": round(cp_bundle_kb / 1024.0, 2),
            "crimsonpath_bin_mb": round(cp_bin_kb / 1024.0, 2),
            "finder_app_mb": round(finder_bundle_kb / 1024.0, 2),
            "finder_bin_mb": round(finder_bin_kb / 1024.0, 2),
        },
        "launch": {},
        "navigation": {},
        "search": {},
        "memory": {},
        "workflows": {},
    }

    with tempfile.TemporaryDirectory(prefix="crimsonpath-bench-") as tmp_str:
        tmp_dir = Path(tmp_str)
        home_dir = tmp_dir / "home"
        prof_dir = tmp_dir / "profile"
        prof_dir.mkdir(parents=True, exist_ok=True)
        qa_paths = seed_qa_workspace(home_dir)

        b50 = seed_scale_folder(tmp_dir, "bench_50", 50)
        b500 = seed_scale_folder(tmp_dir, "bench_500", 500)
        b2000 = seed_scale_folder(tmp_dir, "bench_2000", 2000)

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        qa_port = pick_free_port()

        # 1. Cold launch CrimsonPath -> interactive QA & rendered state
        t_launch0 = time.perf_counter()
        proc = subprocess.Popen(
            [
                str(app_bin),
                "--profile-dir",
                str(prof_dir),
                "--root",
                str(qa_paths["docs"]),
                "--qa-port",
                str(qa_port),
                "--light",
            ],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        client = QaClient("127.0.0.1", qa_port)
        launch_ms = 0.0
        for _ in range(200):
            if proc.poll() is not None:
                raise RuntimeError(f"CrimsonPath exited during launch: {proc.returncode}")
            try:
                if client.ping().get("ok"):
                    st = client.state()
                    if st.get("ok"):
                        launch_ms = round((time.perf_counter() - t_launch0) * 1000.0, 2)
                        break
            except Exception:
                pass
            time.sleep(0.01)

        try:
            # Give Metal pipeline 150ms to finish initial textures/fonts
            time.sleep(0.25)

            # Finder baseline: open 1 temporary Finder window (warm daemon) and track its exact window ID
            f_open_ok, f_open_ms, f_open_out = osascript_ms(
                f'tell application "Finder"\n'
                f'  set w to make new Finder window to (POSIX file "{qa_paths["docs"]}" as alias)\n'
                f'  set n to count of items of w\n'
                f'  return ((id of w as string) & "," & (n as string))\n'
                f'end tell'
            )
            f_win_id = None
            if f_open_ok and "," in f_open_out:
                try:
                    f_win_id = int(f_open_out.split(",", 1)[0].strip())
                except Exception:
                    f_open_ok = False
                    f_win_id = None
            report["launch"] = {
                "crimsonpath_cold_launch_ms": launch_ms,
                "finder_new_window_warm_daemon_ms": f_open_ms if f_open_ok else None,
                "finder_new_window_note": f_open_out if not f_open_ok else "Finder runs as a persistent macOS system daemon",
            }

            # 2. Navigation / Directory listing benchmark
            nav_targets = [
                ("folder_50_files", b50),
                ("folder_500_files", b500),
                ("folder_2000_files", b2000),
            ]
            if Path("/Applications").is_dir():
                nav_targets.append(("applications_system", Path("/Applications")))

            for label, folder_path in nav_targets:
                cp_runs: list[float] = []
                cp_count = 0
                for _ in range(5):
                    # Bounce via Desktop so every open_folder triggers a fresh directory read & sort
                    client.action("open_folder", str(qa_paths["desktop"]))
                    t0 = time.perf_counter()
                    client.action("open_folder", str(folder_path))
                    st = client.state()
                    cp_runs.append((time.perf_counter() - t0) * 1000.0)
                    cp_count = int(st.get("entry_count", 0))

                finder_runs: list[float] = []
                finder_count = None
                finder_ok = False
                if f_open_ok and f_win_id is not None:
                    for _ in range(3):
                        osascript_ms(
                            f'tell application "Finder" to set target of Finder window id {f_win_id} to (POSIX file "{qa_paths["desktop"]}" as alias)'
                        )
                        ok, dt_ms, out = osascript_ms(
                            f'tell application "Finder"\n'
                            f'  set target of Finder window id {f_win_id} to (POSIX file "{folder_path}" as alias)\n'
                            f'  return count of items of Finder window id {f_win_id}\n'
                            f'end tell'
                        )
                        if ok:
                            finder_ok = True
                            finder_runs.append(dt_ms)
                            try:
                                finder_count = int(out)
                            except Exception:
                                pass

                cp_stats = timed_stats(cp_runs)
                f_stats = timed_stats(finder_runs) if finder_ok and finder_runs else None
                speedup = round(f_stats["median_ms"] / cp_stats["median_ms"], 2) if (f_stats and cp_stats["median_ms"] > 0) else None
                report["navigation"][label] = {
                    "crimsonpath": {**cp_stats, "entries": cp_count},
                    "finder": ({**f_stats, "entries": finder_count} if f_stats else None),
                    "crimsonpath_speedup_x": speedup,
                }

            # 3. Search latency: CrimsonPath ⌘K (filenames + contents) vs Spotlight mdfind
            cp_search_runs: list[float] = []
            cp_hits = 0
            for _ in range(5):
                client.action("close_overlays")
                t0 = time.perf_counter()
                client.action("global_search", "Launch")
                st = client.state()
                cp_search_runs.append((time.perf_counter() - t0) * 1000.0)
                cp_hits = int(st.get("search_hits", 0))
            client.action("close_overlays")

            md_runs: list[float] = []
            md_hits = 0
            for _ in range(5):
                t0 = time.perf_counter()
                p_md = subprocess.run(["mdfind", "-onlyin", str(qa_paths["docs"]), "Launch"], capture_output=True, text=True, check=False)
                md_runs.append((time.perf_counter() - t0) * 1000.0)
                if p_md.returncode == 0:
                    md_hits = len([ln for ln in p_md.stdout.splitlines() if ln.strip()])

            report["search"] = {
                "crimsonpath_global_search": {**timed_stats(cp_search_runs), "hits": cp_hits},
                "spotlight_mdfind": {**timed_stats(md_runs), "hits": md_hits},
            }

            # 4. Batch workflow: Tidy Downloads + Undo
            client.action("open_folder", str(qa_paths["downloads"]))
            t_tidy0 = time.perf_counter()
            client.action("open_tidy")
            client.action("apply_tidy")
            t_tidy_apply = round((time.perf_counter() - t_tidy0) * 1000.0, 2)
            t_undo0 = time.perf_counter()
            client.action("undo")
            t_tidy_undo = round((time.perf_counter() - t_undo0) * 1000.0, 2)
            report["workflows"]["tidy_downloads_plus_undo"] = {
                "apply_ms": t_tidy_apply,
                "undo_ms": t_tidy_undo,
            }

            # 5. Resident Memory (RSS) after browsing 2,000+ files
            cp_rss = rss_mb_for_pid(proc.pid)
            f_pid = find_finder_pid()
            f_rss = rss_mb_for_pid(f_pid) if f_pid else 0.0
            report["memory"] = {
                "crimsonpath_rss_mb": cp_rss,
                "finder_rss_mb": f_rss,
            }

            if f_open_ok and f_win_id is not None:
                osascript_ms(f'tell application "Finder" to close Finder window id {f_win_id}')

            try:
                client.quit()
            except Exception:
                pass
        finally:
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except Exception:
                    proc.kill()

    json_path = out_dir / "benchmark_vs_finder.json"
    md_path = out_dir / "benchmark_vs_finder.md"
    json_path.write_text(json.dumps(report, indent=2), encoding="utf-8")

    lines = [
        "# CrimsonPath.app vs macOS Finder Benchmark",
        "",
        f"- **macOS:** {report['machine']['macos']} | **CPU:** {report['machine']['cpu']}",
        f"- **App Bundle Size:** CrimsonPath `{report['footprint']['crimsonpath_app_mb']} MB` (binary `{report['footprint']['crimsonpath_bin_mb']} MB`) vs Finder `{report['footprint']['finder_app_mb']} MB`",
        f"- **Resident Memory (RSS after 2,000-file browse):** CrimsonPath `{report['memory']['crimsonpath_rss_mb']} MB` vs Finder `{report['memory']['finder_rss_mb']} MB`",
        f"- **Launch / Window Open:** CrimsonPath cold launch `{report['launch'].get('crimsonpath_cold_launch_ms')} ms` vs Finder new window (warm daemon) `{report['launch'].get('finder_new_window_warm_daemon_ms')} ms`",
        "",
        "## Directory Switch & Listing Latency (Median)",
        "",
        "| Folder | CrimsonPath (ms) | Finder (ms) | Speedup |",
        "| --- | ---: | ---: | ---: |",
    ]
    for label, row in report["navigation"].items():
        cp_m = row["crimsonpath"]["median_ms"]
        f_row = row.get("finder")
        f_m = f"{f_row['median_ms']}" if f_row else "n/a"
        sp = f"{row['crimsonpath_speedup_x']}x" if row.get("crimsonpath_speedup_x") else "n/a"
        lines.append(f"| `{label}` | {cp_m} | {f_m} | {sp} |")
    lines.extend([
        "",
        "## Search & Batch Tidy",
        "",
        f"- **Global Search (`\"Launch\"`):** CrimsonPath `{report['search']['crimsonpath_global_search']['median_ms']} ms` ({report['search']['crimsonpath_global_search']['hits']} hits) vs Spotlight `mdfind` `{report['search']['spotlight_mdfind']['median_ms']} ms` ({report['search']['spotlight_mdfind']['hits']} hits)",
        f"- **Tidy Downloads + Undo:** Apply `{report['workflows']['tidy_downloads_plus_undo']['apply_ms']} ms`, Undo `{report['workflows']['tidy_downloads_plus_undo']['undo_ms']} ms`",
    ])
    md_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(md_path.read_text(encoding="utf-8"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
