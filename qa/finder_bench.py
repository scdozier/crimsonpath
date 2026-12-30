#!/usr/bin/env python3
"""Finder side of the memory/visual comparison. Only opens and closes its own Finder windows.

  finder_bench.py --make-fixture /tmp/cp2bench/Documents
  finder_bench.py /tmp/cp2bench/Documents --windows 1 4 [--view list|icon|column] [--shot f.png] [--activate]

Prints JSON: Finder's total footprint with N of our windows open (peak and settled), and how much
those windows added. Finder also holds the desktop and the user's own windows, so report both numbers.
Measure the app with the SAME folder, view, window count and window size (1360x860 pt).
"""
import argparse, json, os, re, struct, subprocess, sys, time, zlib
from pathlib import Path


def png(path, w, h, seed):
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows += bytes(((x + seed * 37) % 256, (y + seed * 91) % 256, (x * y + seed) % 256))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(bytes(rows), 1)) + chunk(b"IEND", b""))


def make_fixture(root):
    """~460 items like a real Documents/Downloads: folders, mixed files, 80 images."""
    root.mkdir(parents=True, exist_ok=True)
    for i in range(30):
        d = root / f"Folder {i:02d}"
        d.mkdir(exist_ok=True)
        (d / "readme.md").write_text("# x\n")
    exts = ["txt", "md", "json", "csv", "pdf", "pptx", "docx", "zip"]
    for i in range(350):
        (root / f"file-{i:03d}.{exts[i % len(exts)]}").write_text("x" * (100 + i * 13))
    for i in range(80):
        png(root / f"image-{i:02d}.png", 640, 480, i)


def osa(script):
    p = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=30)
    if p.returncode:
        raise RuntimeError(p.stderr.strip())
    return p.stdout.strip()


def footprint(pid):
    out = subprocess.run(["footprint", "-p", str(pid), "-f", "bytes", "--noCategories"],
                         capture_output=True, text=True, timeout=30).stdout
    return int(re.search(r"phys_footprint:\s*(\d+)", out).group(1))


def mb(b):
    return round(b / 1048576, 1)


def run(folder, n, view, settle, shot, activate):
    pid = int(subprocess.check_output(["pgrep", "-x", "Finder"]).split()[0])
    others = int(osa('tell application "Finder" to count of Finder windows'))
    before = footprint(pid)
    ids, peak = [], before
    try:
        for i in range(n):
            x, y = 80 + i * 30, 60 + i * 30
            ids.append(int(osa(f'''tell application "Finder"
  set w to make new Finder window to (POSIX file "{folder}" as alias)
  set current view of w to {view} view
  set bounds of w to {{{x}, {y}, {x + 1360}, {y + 860}}}
  return id of w
end tell''')))
            peak = max(peak, footprint(pid))
        if activate:
            osa('tell application "Finder" to activate')
        end = time.time() + settle
        while time.time() < end:
            peak = max(peak, footprint(pid))
            time.sleep(0.5)
        settled = footprint(pid)
        if shot:
            subprocess.run(["screencapture", "-x", "-o", f"-l{ids[-1]}", shot])
    finally:
        for wid in ids:  # only the windows opened above
            try:
                osa(f'tell application "Finder" to close Finder window id {wid}')
            except Exception as e:
                print(f"could not close Finder window {wid}: {e}", file=sys.stderr)
    time.sleep(5)
    left = int(osa('tell application "Finder" to count of Finder windows'))
    if left > others:
        sys.exit(f"STOP: {left - others} benchmark window(s) still open in Finder; close them first")
    return {"windows": n, "view": view, "users_other_windows": others, "activated": activate,
            "finder_before_mb": mb(before), "finder_peak_mb": mb(peak), "finder_settled_mb": mb(settled),
            "added_by_these_windows_mb": mb(settled - before), "finder_after_close_mb": mb(footprint(pid))}


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("folder", nargs="?")
    a.add_argument("--make-fixture")
    a.add_argument("--windows", type=int, nargs="+", default=[1])
    a.add_argument("--view", default="list", choices=["list", "icon", "column"])
    a.add_argument("--settle", type=float, default=15)
    a.add_argument("--shot")
    a.add_argument("--activate", action="store_true")
    o = a.parse_args()
    target = Path(o.make_fixture or o.folder).resolve()
    if not str(target).startswith("/private/tmp/"):
        sys.exit("refusing: the folder must be under /tmp")
    if o.make_fixture:
        make_fixture(target)
        print(f"fixture: {target} ({len(os.listdir(target))} items)")
    else:
        print(json.dumps([run(str(target), n, o.view, o.settle, o.shot, o.activate) for n in o.windows], indent=2))
