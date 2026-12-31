#!/usr/bin/env python3
"""Search speed and memory: CrimsonPath's Spotlight engine vs BSD find, mdfind and Finder.

  qa/search_bench.py [--runs 4] [--baseline-ref HEAD] [--app build/CrimsonPath.app]
                     [--baseline-app OLD/CrimsonPath.app] [--memory] [--finder-memory] [--json out.json]
  qa/search_bench.py --target /path/to/some/deep/file.ext [--folder /path/to/scope]

Speed. By default the script writes a throwaway fixture (a deep node_modules-style tree with
20 test files sharing a random prefix) under qa/artifacts/search-bench/, waits until Spotlight
has indexed it, and times four queries: the full name of one deep file (1 hit), the shared
prefix (20 hits), "readme" (a broad query that fills CrimsonPath's 500-result cap), and the
prefix again scoped to this repository's folder. --target picks any indexed file instead (its parent
folder is the default --folder). The CrimsonPath column runs apps/crimsonpath/csrc/cp_search.m
through the FFI the app uses (cp_search_start, then cp_search_poll until gathering ends),
compiled into a small harness; --baseline-ref builds that file from a git ref too. --app and
--baseline-app time real app bundles over --qa-port. The first run of each tool is reported as
cold and the median of the rest as warm; dropping the file cache needs sudo, so "cold" means
first run in this session. CrimsonPath stops at 500 results while find and mdfind list all.

Memory. --memory launches each app bundle on the fixture folder (or --folder) over --qa-port and reads its
phys_footprint (macOS `footprint`, sampled with proc_pid_rusage every 20 ms for peaks) when
settled, during and after a 500-result "readme" search, after ten more searches, and after
leaving search. --finder-memory opens the same "readme" search in Finder as a saved search and
reports how much Finder's footprint grows while it shows it.

Apps launched from a terminal inherit its privacy grants, so their This Mac searches can see
Desktop, Documents and Downloads.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import secrets
import select
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from memory_bench import measure_footprint_cli, rusage_footprint_bytes  # type: ignore

ROOT = Path(__file__).resolve().parent.parent
SEARCH_M = ROOT / "apps/crimsonpath/csrc/cp_search.m"
DEFAULT_FIXTURE_BASE = ROOT / "qa/artifacts/search-bench"
BROAD_QUERY = "readme"

HARNESS_M = r"""
#import <Foundation/Foundation.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
int32_t cp_search_init(void);
int32_t cp_search_poll_wake(void);
int32_t cp_search_start(uint64_t, const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t,
                        int32_t, int32_t, int32_t, int32_t, int32_t, int32_t);
int32_t cp_search_poll(uint64_t *, int32_t *, int32_t *, uint8_t *, size_t);
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(int argc, char **argv) {
    if (argc < 4) return 2;
    const char *q = argv[1], *scope = argv[2], *target = argv[3];
    int everywhere = strcmp(scope, "/") == 0;
    const char *home = getenv("HOME");
    static uint8_t buf[4 << 20];
    int fd = cp_search_init();
    // One throwaway search first: the app runs its one-time privacy-folder probe on its first
    // search per launch, and the timed search below should match every later one.
    const char *warm = "cpbench-warmup-zzqx";
    double w0 = now_ms();
    cp_search_start(1, (const uint8_t *)warm, strlen(warm), (const uint8_t *)"/", 1,
                    (const uint8_t *)home, strlen(home), 1, 0, 0, 0, 0, 0);
    for (;;) {
        struct pollfd p = { fd, POLLIN, 0 };
        if (poll(&p, 1, 120000) == 0) { printf("{\"error\":\"timeout\"}\n"); return 1; }
        cp_search_poll_wake();
        uint64_t gen; int32_t gathering, truncated;
        int32_t n = cp_search_poll(&gen, &gathering, &truncated, buf, sizeof buf - 1);
        if (n != 0 && gen == 1 && !gathering) break;
    }
    double warmup = now_ms() - w0;
    double t0 = now_ms(), first = -1.0;
    cp_search_start(2, (const uint8_t *)q, strlen(q), (const uint8_t *)scope, strlen(scope),
                    (const uint8_t *)home, strlen(home), everywhere, 0, 0, 0, 0, 0);
    for (;;) {
        struct pollfd p = { fd, POLLIN, 0 };
        if (poll(&p, 1, 30000) == 0) { printf("{\"error\":\"timeout\"}\n"); return 1; }
        cp_search_poll_wake();
        uint64_t gen; int32_t gathering, truncated;
        int32_t n = cp_search_poll(&gen, &gathering, &truncated, buf, sizeof buf - 1);
        if (n == 0 || gen != 2) continue;
        int rows = 0, found = 0;
        if (n > 0) {
            buf[n] = 0;
            for (char *line = (char *)buf; line && *line;) {
                char *nl = strchr(line, '\n');
                if (nl) *nl = 0;
                rows++;
                char *c1 = strchr(line, '\t'), *c2 = c1 ? strchr(c1 + 1, '\t') : NULL, *c3 = c2 ? strchr(c2 + 1, '\t') : NULL;
                if (c2 && c3 && *target) { *c3 = 0; if (strcmp(c2 + 1, target) == 0) found = 1; }
                line = nl ? nl + 1 : NULL;
            }
        }
        if (first < 0 && rows > 0) first = now_ms() - t0;
        if (!gathering) {
            printf("{\"rows\":%d,\"first_ms\":%.1f,\"total_ms\":%.1f,\"found\":%s,\"first_search_ms\":%.1f}\n",
                   rows, first, now_ms() - t0, found ? "true" : "false", warmup);
            return 0;
        }
    }
}
"""

FIXTURE_VARIANTS = [
    "switch-error", "load-error", "load-promise", "reload", "restart", "ssr", "unarchive", "lifetime",
    "archive", "rename", "delete", "initial", "remote-id", "title", "stale", "retry", "cancel", "fork",
]
FIXTURE_NESTED = ["removed-thread", "write-commit"]


class Fixture:
    """Deep node_modules-style tree whose 20 test files share a random, Mac-unique prefix."""

    def __init__(self, base: Path):
        self.token = secrets.token_hex(3)
        self.prefix = f"cpBench{self.token}ThreadListRu"
        self.root = base / f"fixture-{self.token}"
        runtimes = self.root / "apps/archive/node_modules/@bench/core/src/react/runtimes"
        nested = runtimes / "remote-thread-list-client"
        nested.mkdir(parents=True, exist_ok=True)
        stem = f"cpBench{self.token}ThreadListRuntime"
        for v in FIXTURE_VARIANTS:
            (runtimes / f"{stem}.{v}.test.tsx").write_text(f"// {v}\nexport {{}};\n")
        for v in FIXTURE_NESTED:
            (nested / f"{stem}.{v}.test.tsx").write_text(f"// {v}\nexport {{}};\n")
        (self.root / "README.md").write_text("# search bench fixture\n")
        self.target = str((runtimes / f"{stem}.switch-error.test.tsx").resolve())

    def wait_indexed(self, timeout: float) -> None:
        name = Path(self.target).name
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            out = subprocess.run(["mdfind", "-onlyin", str(self.root), "-name", self.prefix],
                                 capture_output=True, text=True).stdout.split("\n")
            hits = [p for p in out if p]
            if len(hits) >= len(FIXTURE_VARIANTS) + len(FIXTURE_NESTED) and any(p.endswith(name) for p in hits):
                return
            time.sleep(1.0)
        raise SystemExit(f"Spotlight did not index {self.root} within {timeout:.0f} s; "
                         "pass --fixture-dir inside an indexed folder or --target an indexed file.")

    def remove(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


def build_harness(src_m: Path, out: Path) -> None:
    h = out.with_suffix(".harness.m")
    h.write_text(HARNESS_M)
    subprocess.run(["clang", "-O2", "-fobjc-arc", "-framework", "Foundation", "-framework", "CoreServices",
                    str(h), str(src_m), "-o", str(out)], check=True)


def time_lines(cmd: list[str], target: str, timeout: float) -> dict:
    t0 = time.monotonic()
    first = None
    rows = 0
    found = False
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    timed_out = False
    pending = b""
    try:
        assert p.stdout is not None
        fd = p.stdout.fileno()
        while True:
            left = timeout - (time.monotonic() - t0)
            if left <= 0:
                timed_out = True
                break
            ready, _, _ = select.select([fd], [], [], left)
            if not ready:
                continue
            chunk = os.read(fd, 1 << 16)
            if not chunk:
                break
            pending += chunk
            *lines, pending = pending.split(b"\n")
            for line in lines:
                rows += 1
                if first is None:
                    first = (time.monotonic() - t0) * 1000
                if target and line.decode(errors="replace") == target:
                    found = True
    finally:
        if p.poll() is None:
            p.kill()
        p.wait()
    total = (time.monotonic() - t0) * 1000
    return {"rows": rows, "first_ms": round(first, 1) if first is not None else None,
            "total_ms": round(total, 1), "found": found, "timed_out": timed_out}


def run_harness(binary: Path, q: str, scope: str, target: str) -> dict:
    out = subprocess.run([str(binary), q, scope, target], capture_output=True, text=True, timeout=180)
    return json.loads(out.stdout.strip().splitlines()[-1])


class QaApp:
    """Real CrimsonPath binary driven over --qa-port (see qa/run_qa.py)."""

    def __init__(self, app: Path, root: str, warmup: bool = True):
        exe = app / "Contents/MacOS/CrimsonPath" if app.suffix == ".app" else app
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.prof = tempfile.mkdtemp(prefix="cp-bench-prof-")
        self.proc = subprocess.Popen([str(exe), "--profile-dir", self.prof, "--root", root, "--qa-port", str(self.port), "--light"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.pid = self.proc.pid
        for _ in range(100):
            try:
                if self.call({"cmd": "ping"}).get("ok"):
                    break
            except OSError:
                time.sleep(0.1)
        time.sleep(1.0)
        self.first_search_ms = self.search("cpbench-warmup-zzqx", "")["total_ms"] if warmup else None

    def call(self, payload: dict) -> dict:
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as s:
            s.sendall((json.dumps(payload) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = s.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        return json.loads(buf.split(b"\n", 1)[0])

    def search(self, q: str, target: str) -> dict:
        self.call({"cmd": "action", "name": "search_filter", "arg": "scope", "arg2": "this_mac"})
        t0 = time.monotonic()
        self.call({"cmd": "action", "name": "global_search", "arg": q})
        first = None
        time.sleep(0.002)
        while True:
            r = self.call({"cmd": "search_results"})
            el = (time.monotonic() - t0) * 1000
            if first is None and r.get("count", 0) > 0:
                first = el
            if not r.get("gathering") or el > 30000:
                paths = [h["path"] for h in r.get("hits", [])]
                return {"rows": r.get("count", 0), "first_ms": round(first, 1) if first else None,
                        "total_ms": round(el, 1), "found": target in paths}
            time.sleep(0.002)

    def exit_search(self) -> None:
        self.call({"cmd": "action", "name": "search_filter", "arg": "exit"})

    def close(self) -> None:
        try:
            self.call({"cmd": "quit"})
        except OSError:
            pass
        for _ in range(30):
            if self.proc.poll() is not None:
                break
            time.sleep(0.1)
        if self.proc.poll() is None:
            self.proc.kill()
        shutil.rmtree(self.prof, ignore_errors=True)


class FootprintSampler:
    """Highest phys_footprint seen every 20 ms between start() and stop()."""

    def __init__(self, pid: int):
        self.pid = pid
        self.peak = 0
        self._stop = threading.Event()
        self._t = threading.Thread(target=self._run, daemon=True)

    def _run(self) -> None:
        while not self._stop.is_set():
            self.peak = max(self.peak, rusage_footprint_bytes(self.pid)[0])
            self._stop.wait(0.02)

    def __enter__(self) -> "FootprintSampler":
        self._t.start()
        return self

    def __exit__(self, *exc) -> None:
        self._stop.set()
        self._t.join(timeout=2)


def app_label(app: Path) -> str:
    try:
        ver = plistlib.load((app / "Contents/Info.plist").open("rb")).get("CFBundleShortVersionString", "?")
    except OSError:
        ver = "?"
    return f"CrimsonPath {ver} app"


def mib(b: int) -> float:
    return round(b / 1048576, 1)


def app_search_memory(app: Path, root: str, queries: list[str], settle: float) -> dict:
    qa = QaApp(app, root, warmup=False)
    try:
        time.sleep(settle)
        settled = measure_footprint_cli(qa.pid)[0]
        with FootprintSampler(qa.pid) as s1:
            first = qa.search(BROAD_QUERY, "")
            time.sleep(3.0)
        showing = measure_footprint_cli(qa.pid)[0]
        with FootprintSampler(qa.pid) as s2:
            for i in range(10):
                qa.search(queries[i % len(queries)], "")
            qa.search(BROAD_QUERY, "")
            time.sleep(3.0)
        repeated = measure_footprint_cli(qa.pid)[0]
        qa.exit_search()
        time.sleep(settle)
        after = measure_footprint_cli(qa.pid)[0]
        return {
            "app": app_label(app), "rows": first["rows"], "first_search_ms": first["total_ms"],
            "settled_mib": mib(settled), "search_peak_mib": mib(max(s1.peak, showing)),
            "showing_500_mib": mib(showing), "repeat_peak_mib": mib(max(s2.peak, repeated)),
            "after_11_searches_mib": mib(repeated), "after_exit_mib": mib(after),
        }
    finally:
        qa.close()


def osa(script: str) -> str:
    return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=30).stdout.strip()


def finder_search_memory(settle: float) -> dict:
    pid = int(subprocess.check_output(["pgrep", "-x", "Finder"]).split()[0])
    work = Path(tempfile.mkdtemp(prefix="cp-bench-finder-"))
    saved = work / f"cpbench-{BROAD_QUERY}.savedSearch"
    plistlib.dump({
        "CompatibleVersion": 1,
        "RawQuery": f'(kMDItemDisplayName == "*{BROAD_QUERY}*"cd)',
        "SearchCriteria": {"FXScopeArrayOfPaths": ["kMDQueryScopeComputer"], "CurrentFolderPath": ["/"],
                           "FXCriteriaSlices": [], "FXScope": 0},
    }, saved.open("wb"))
    close_script = f'''tell application "Finder"
set n to count of Finder windows
repeat with i from n to 1 by -1
  if name of Finder window i is "{saved.name}" then close Finder window i
end repeat
end tell'''
    try:
        before = measure_footprint_cli(pid)[0]
        with FootprintSampler(pid) as s:
            subprocess.run(["open", str(saved)], check=True)
            time.sleep(settle)
        showing = measure_footprint_cli(pid)[0]
        osa(close_script)
        time.sleep(settle)
        after = measure_footprint_cli(pid)[0]
        return {"before_mib": mib(before), "search_peak_mib": mib(max(s.peak, showing)),
                "showing_mib": mib(showing), "after_close_mib": mib(after),
                "added_while_showing_mib": mib(showing - before), "added_peak_mib": mib(max(s.peak, showing) - before)}
    finally:
        osa(close_script)
        shutil.rmtree(work, ignore_errors=True)


def summarize(samples: list[dict]) -> dict:
    errors = sum(1 for s in samples if "error" in s)
    samples = [s for s in samples if "error" not in s] or [{}]
    cold = samples[0]
    warm = samples[1:] or samples

    def med(key: str):
        vals = [s[key] for s in warm if s.get(key) is not None]
        return round(statistics.median(vals), 1) if vals else None
    fs = [s["first_search_ms"] for s in samples if "first_search_ms" in s]
    return {"cold_first_ms": cold.get("first_ms"), "cold_total_ms": cold.get("total_ms"),
            "warm_first_ms": med("first_ms"), "warm_total_ms": med("total_ms"),
            "rows": cold.get("rows"), "found": all(s.get("found") for s in samples),
            "timed_out": any(s.get("timed_out") for s in samples), "errors": errors,
            "first_search_ms": round(statistics.median(fs), 1) if fs else None}


def fmt(v, timed_out=False) -> str:
    if v is None:
        return "-"
    s = f"{v / 1000:.2f} s" if v >= 1000 else f"{v:.0f} ms"
    return f">{s}" if timed_out else s


def default_partial(name: str) -> str:
    stem = name.split(".")[0]
    return stem[:-5] if len(stem) > 10 else stem


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", type=int, default=4)
    ap.add_argument("--target", help="indexed file every name query should find (default: generated fixture)")
    ap.add_argument("--folder", help="scope for the folder search (default: this repository, or --target's folder)")
    ap.add_argument("--queries", nargs="*", help="This Mac queries (default: target name, its prefix, readme)")
    ap.add_argument("--fixture-dir", type=Path, default=DEFAULT_FIXTURE_BASE, help="where the fixture is written")
    ap.add_argument("--keep-fixture", action="store_true")
    ap.add_argument("--index-timeout", type=float, default=120.0)
    ap.add_argument("--find-timeout", type=float, default=60.0, help="cap for whole-home find (seconds)")
    ap.add_argument("--baseline-ref", help="git ref of cp_search.m to compare against (e.g. HEAD)")
    ap.add_argument("--app", type=Path, help="also time this app bundle over --qa-port")
    ap.add_argument("--baseline-app", type=Path, help="second app bundle to compare (e.g. the previous release)")
    ap.add_argument("--memory", action="store_true", help="measure search memory of --app/--baseline-app")
    ap.add_argument("--finder-memory", action="store_true", help="measure Finder showing the same search")
    ap.add_argument("--skip-speed", action="store_true")
    ap.add_argument("--settle", type=float, default=10.0, help="memory settle time (seconds)")
    ap.add_argument("--json", type=Path)
    args = ap.parse_args()

    fixture = None
    if args.target:
        target = str(Path(args.target).expanduser().resolve())
        folder = str(Path(args.folder).expanduser().resolve()) if args.folder else str(Path(target).parent)
        partial = default_partial(Path(target).name)
    else:
        args.fixture_dir.mkdir(parents=True, exist_ok=True)
        fixture = Fixture(args.fixture_dir.resolve())
        print(f"Waiting for Spotlight to index the fixture ({fixture.root.name}) ...", file=sys.stderr, flush=True)
        fixture.wait_indexed(args.index_timeout)
        target = fixture.target
        folder = str(Path(args.folder).expanduser().resolve()) if args.folder else str(ROOT)
        partial = fixture.prefix
    queries = args.queries or [Path(target).name, partial, BROAD_QUERY]
    report: dict = {"queries": queries, "folder_query": partial}

    home = os.path.expanduser("~")
    work = Path(tempfile.mkdtemp(prefix="cp-search-bench-"))
    try:
        if not args.skip_speed:
            report["speed"] = speed(args, work, home, target, folder, queries, partial)
        if args.memory:
            mem_queries = [Path(target).name, partial, BROAD_QUERY]
            apps = [a for a in (args.app, args.baseline_app) if a]
            mem_root = str(fixture.root) if fixture else folder
            report["memory"] = [app_search_memory(a, mem_root, mem_queries, args.settle) for a in apps]
            print("\n| App | Settled | Peak during first 500-result search | Showing 500 results | Peak over 11 more searches | After 11 searches | After leaving search |")
            print("|---|---|---|---|---|---|---|")
            for m in report["memory"]:
                print(f"| {m['app']} | {m['settled_mib']} MiB | {m['search_peak_mib']} MiB | {m['showing_500_mib']} MiB "
                      f"| {m['repeat_peak_mib']} MiB | {m['after_11_searches_mib']} MiB | {m['after_exit_mib']} MiB |")
        if args.finder_memory:
            f = finder_search_memory(args.settle)
            report["finder_memory"] = f
            print(f"\nFinder showing the same search: footprint {f['before_mib']} -> {f['showing_mib']} MiB "
                  f"(+{f['added_while_showing_mib']} MiB, peak +{f['added_peak_mib']} MiB), {f['after_close_mib']} MiB after closing")
    finally:
        shutil.rmtree(work, ignore_errors=True)
        if fixture and not args.keep_fixture:
            fixture.remove()
    if args.json:
        args.json.write_text(json.dumps(report, indent=2))
    return 0


def speed(args, work: Path, home: str, target: str, folder: str, queries: list[str], partial: str) -> list[dict]:
    engines: dict[str, Path] = {}
    build_harness(SEARCH_M, work / "cp_new")
    engines["CrimsonPath engine"] = work / "cp_new"
    if args.baseline_ref:
        base_m = work / "cp_search_base.m"
        base_m.write_text(subprocess.run(["git", "-C", str(ROOT), "show", f"{args.baseline_ref}:apps/crimsonpath/csrc/cp_search.m"],
                                         capture_output=True, text=True, check=True).stdout)
        build_harness(base_m, work / "cp_base")
        engines[f"CrimsonPath engine @{args.baseline_ref}"] = work / "cp_base"
    apps = {}
    for a in (args.app, args.baseline_app):
        if a:
            apps[f"{app_label(a)} (qa-port)"] = QaApp(a, folder)

    target_name = Path(target).name.lower()
    cases = [(q, "/") for q in queries] + [(partial, folder)]
    results = []
    try:
        for q, scope in cases:
            label = "This Mac" if scope == "/" else "repository folder" if Path(scope) == ROOT else f"folder {Path(scope).name}"
            want = target if q.lower() in target_name else ""
            tools: dict[str, list[dict]] = {}
            for name, binary in engines.items():
                tools[name] = [run_harness(binary, q, scope, want) for _ in range(args.runs)]
            if scope == "/":
                for name, qa in apps.items():
                    tools[name] = [qa.search(q, want) for _ in range(args.runs)]
            md_cmd = ["mdfind", "-name", q] + ([] if scope == "/" else ["-onlyin", scope])
            tools["mdfind -name"] = [time_lines(md_cmd, want, 60) for _ in range(args.runs)]
            find_root = home if scope == "/" else scope
            find_runs = 1 if scope == "/" else args.runs
            tools[f"find {'~' if scope == '/' else '<folder>'} -iname"] = [
                time_lines(["find", find_root, "-iname", f"*{q}*"], want,
                           args.find_timeout if scope == "/" else 600) for _ in range(find_runs)]
            for name, samples in tools.items():
                results.append({"query": q, "scope": label, "tool": name, "has_target": bool(want), **summarize(samples)})
    finally:
        for qa in apps.values():
            qa.close()

    print("| Query | Scope | Tool | Cold first | Cold total | Warm first | Warm total | Rows | Found target |")
    print("|---|---|---|---|---|---|---|---|---|")
    for r in results:
        to = r["timed_out"]
        err = f" ({r['errors']} run(s) failed)" if r["errors"] else ""
        found = ("yes" if r["found"] else "NO") if r["has_target"] else "-"
        print(f"| `{r['query']}` | {r['scope']} | {r['tool']} | {fmt(r['cold_first_ms'])} | {fmt(r['cold_total_ms'], to)} | "
              f"{fmt(r['warm_first_ms'])} | {fmt(r['warm_total_ms'], to)} | {r['rows']}{err} | {found} |")
    probes = [r["first_search_ms"] for r in results if r.get("first_search_ms") is not None]
    if probes:
        print(f"\nFirst search per engine process (includes the one-time privacy-folder probe, excluded above): "
              f"median {fmt(statistics.median(probes))}")
    for name, qa in apps.items():
        print(f"First search after launch, {name}: {fmt(qa.first_search_ms)}")
    return results


if __name__ == "__main__":
    sys.exit(main())
