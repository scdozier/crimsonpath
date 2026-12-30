#!/usr/bin/env python3
"""Composited screenshots and native toolbar search smoke test on macOS."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import time

from run_qa import QaClient, capture_window_png, list_macos_windows_for_pid, pick_free_port, resolve_app_binary


def wait_for(client, condition, label):
    deadline = time.monotonic() + 10
    state = {}
    while time.monotonic() < deadline:
        try:
            state = client.state()
            if condition(state):
                return state
        except OSError:
            pass
        time.sleep(0.1)
    detail = {k: state.get(k) for k in (
        "active_path", "search_open", "search_mode", "search_scope", "search_hits", "entry_count", "search_gathering",
    )}
    raise AssertionError(f"Timed out: {label}: {detail}")


def check_theme(app, qa, out, mode, require_screencapture=False):
    fixtures = qa / "artifacts/data/cp2test-toolbar"
    prof_dir = qa / "artifacts/prof"
    shutil.rmtree(prof_dir, ignore_errors=True)
    prof_dir.mkdir(parents=True, exist_ok=True)
    docs = fixtures / "Documents"
    need_seed = not (docs / "cp2test-file-031.txt").is_file()
    docs.mkdir(parents=True, exist_ok=True)
    downloads = fixtures / "Downloads"
    downloads.mkdir(exist_ok=True)
    (downloads / "cp2test-invoice.pdf").write_text("Toolbar sorting fixture\n")
    for i in range(32):
        p = docs / f"cp2test-file-{i:03}.txt"
        if not p.is_file():
            p.write_text(f"Launch checklist {i}\n")
    cache = fixtures / "Library/Caches/Homebrew/downloads"
    cache.mkdir(parents=True, exist_ok=True)
    cache_tar = cache / "cp2test-cache.bottle.tar.gz"
    if not cache_tar.is_file():
        cache_tar.write_bytes(b"fixture" * 40000)

    if need_seed:
        # Ensure Spotlight has indexed the freshly created fixture before testing Cmd+F search.
        subprocess.run(["mdimport", str(docs)], capture_output=True, check=False)
    idx_deadline = time.monotonic() + 8.0
    while time.monotonic() < idx_deadline:
        chk = subprocess.run(
            ["mdfind", "-onlyin", str(docs), "kMDItemDisplayName == '*014*' && kMDItemTextContent == '*Launch*'"],
            capture_output=True, text=True, check=False,
        )
        if "cp2test-file-014.txt" in (chk.stdout or ""):
            break
        subprocess.run(["mdimport", str(docs)], capture_output=True, check=False)
        time.sleep(0.25)

    port = pick_free_port()
    with (out / f"{mode}.log").open("w") as log:
        proc = subprocess.Popen(
            [app, "--profile-dir", prof_dir, "--root", docs, "--qa-port", str(port), f"--{mode}"],
            env={**os.environ, "HOME": str(fixtures)}, stdout=log, stderr=subprocess.STDOUT,
        )
        client = QaClient("127.0.0.1", port)
        try:
            st = wait_for(client, lambda s: s.get("cg_wid", 0) > 0 and s.get("entry_count", 0) >= 32, "folder window")
            wid = st["cg_wid"]
            assert st["dark_theme"] == (mode == "dark")

            def action(*args, **kwargs):
                result = client.action(*args, **kwargs)
                assert result["ok"], result

            def key(chars, code, mods=0):
                action("key", chars, f"0,0,{code}", index=mods)
                time.sleep(0.12)

            def shot(name, window=wid, audit=True):
                time.sleep(0.32)
                if audit:
                    violations = client.layout_audit()["violations"]
                    assert not violations, violations
                dest = out / f"{mode}-{name}.png"
                sc = subprocess.run(
                    ["screencapture", "-x", "-o", f"-l{window}", dest],
                    capture_output=True, text=True, check=False,
                )
                if sc.returncode == 0 and dest.exists() and dest.stat().st_size > 0:
                    print(dest, flush=True)
                    return
                if require_screencapture:
                    raise RuntimeError(f"screencapture failed for {dest.name}: {(sc.stderr or sc.stdout).strip()}")
                if window == wid:
                    ok, _, msg = capture_window_png(client, proc.pid, dest)
                    assert ok and dest.exists() and dest.stat().st_size > 0, (dest, msg)
                    print(f"{dest} (metal fallback: {msg})", flush=True)
                else:
                    print(f"[skip] {dest.name} (screencapture unavailable: {(sc.stderr or '').strip()})", flush=True)

            action("set_view_mode", "list")
            action("search_filter", "scope", "this_folder")
            if client.state()["inspector_open"]:
                action("toggle_inspector")
            shot("active")

            key("f", 3, 1)  # Command-F, routed to CrimsonPath's native search control
            shot("search-empty-focused")
            key("x", 7)
            key("\x7f", 51)
            shot("search-backspaced")
            for char, code in (("0", 29), ("1", 18), ("4", 21)):
                key(char, code)
            shot("search-focused")
            key("\r", 36)
            wait_for(client, lambda s: s["search_open"] and s["search_mode"] == "Name" and s["entry_count"] == 1, "Return submits a filename search")
            action("search_filter", "menu", index=1)
            shot("search-filters")
            action("search_filter", "exit")
            wait_for(client, lambda s: not s["search_open"], "exit search results")

            key("f", 3, 1)
            key("x", 7)
            key("\x1b", 53)
            key("f", 3, 1)
            for char, code in (("0", 29), ("1", 18), ("4", 21)):
                key(char, code)
            key("\r", 36)
            wait_for(client, lambda s: s["search_open"] and s["entry_count"] == 1, "Escape did not leave stale text in the field")
            action("search_filter", "exit")

            key("f", 3, 1)
            for char, code in (("L", 37), ("a", 0), ("u", 32), ("n", 45), ("c", 8), ("h", 4)):
                key(char, code)
            key("\uf701", 125)  # Down selects the second (Contains) row.
            shot("search-contents-choice")
            key("\r", 36)
            wait_for(client, lambda s: s["search_open"] and s["search_mode"] == "Contents", "Return submits the selected Contents mode")

            win = next(w for w in list_macos_windows_for_pid(proc.pid) if w["id"] == wid)
            # The native cancel button sits just inside the toolbar's trailing margin.
            position = f"{win['width'] - 24},26"
            action("mouse", "down", position)
            action("mouse", "up", position)
            wait_for(client, lambda s: not s["search_open"], "native clear button exits search")
            shot("search-cleared")
            key("\x1b", 53)

            action("select_entry", "cp2test-file-014.txt")
            action("toggle_inspector")
            wait_for(client, lambda s: s["inspector_open"] and s["selected_count"] == 1, "selected file and Inspector")
            shot("inspector")
            action("toggle_inspector")
            action("open_settings")
            settings = wait_for(client, lambda s: s.get("settings_cg_wid", 0) > 0, "Settings window")
            shot("inactive")
            shot("settings", settings["settings_cg_wid"])
            action("settings_set_active", "false")
            action("close_settings")

            action("open_folder", str(downloads))
            action("open_tidy")
            wait_for(client, lambda s: s["tidy_open"], "Tidy Downloads dialog")
            shot("tidy-dialog")
            action("close_overlays")
            action("select_tab", "free_up_space")
            wait_for(client, lambda s: s["clean_scanned"] and s["active_tab"] == "free_up_space", "Free Up Space")
            shot("free-up-space")
            action("request_clean_confirm", "safe_to_clear")
            wait_for(client, lambda s: s["clean_confirm_open"], "cleanup confirmation dialog")
            shot("dialog")
        finally:
            if proc.poll() is None:
                try:
                    client.quit()
                    proc.wait(timeout=5)
                except (OSError, subprocess.TimeoutExpired):
                    proc.terminate()
                    proc.wait(timeout=5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default="build/CrimsonPath.app")
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--mode", choices=["light", "dark"], action="append")
    parser.add_argument("--require-screencapture", action="store_true")
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    for mode in args.mode or ("light", "dark"):
        check_theme(
            resolve_app_binary(args.app),
            Path(__file__).resolve().parent,
            args.out_dir,
            mode,
            require_screencapture=args.require_screencapture,
        )
