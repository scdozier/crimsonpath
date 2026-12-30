#!/usr/bin/env python3
"""Is the window still drawn on the real screen after idling and after another window closes?
Needs an unlocked screen.

    python3 qa/onscreen_check.py build/CrimsonPath.app

run_qa.py reads the app's own frames, so it cannot see a window that went blank on screen.
"""
import shutil, struct, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_qa import QaClient, pick_free_port, resolve_app_binary  # type: ignore

ROOT = Path(__file__).resolve().parent / "artifacts" / "data" / "cp2test-onscreen"


def colors(png: Path, x0: float, x1: float) -> int:
    """Distinct pixel values in a vertical band of the window, below the toolbar."""
    bmp = png.with_suffix(".bmp")
    subprocess.run(["sips", "-s", "format", "bmp", str(png), "--out", str(bmp)], check=True, capture_output=True)
    data = bmp.read_bytes()
    start = struct.unpack_from("<I", data, 10)[0]
    w, h = struct.unpack_from("<ii", data, 18)
    size = struct.unpack_from("<H", data, 28)[0] // 8
    row = (w * size + 3) // 4 * 4
    seen = set()
    for y in range(int(abs(h) * 0.12), int(abs(h) * 0.9), 3):
        line = y if h < 0 else abs(h) - 1 - y
        for x in range(int(w * x0), int(w * x1), 3):
            at = start + line * row + x * size
            seen.add(data[at:at + 3])
    return len(seen)


def painted(wid: int, label: str) -> bool:
    shot = ROOT / f"{label.replace(' ', '-')}.png"
    subprocess.run(["screencapture", "-x", "-o", f"-l{wid}", str(shot)], check=True)
    sidebar, files = colors(shot, 0.0, 0.16), colors(shot, 0.2, 0.95)
    ok = sidebar > 20 and files > 20
    print(f"{'PASS' if ok else 'FAIL: blank window'} {label} (sidebar colors={sidebar}, file area colors={files}) {shot}")
    return ok


def main() -> int:
    app = resolve_app_binary(str(Path(sys.argv[1]).resolve()))
    shutil.rmtree(ROOT, ignore_errors=True)
    (ROOT / "folder" / "sub").mkdir(parents=True)
    (ROOT / "prof").mkdir()
    for i in range(20):
        (ROOT / "folder" / f"file-{i:02d}.txt").write_text("x")
    port = pick_free_port()
    proc = subprocess.Popen(
        [str(app), "--profile-dir", str(ROOT / "prof"), "--root", str(ROOT / "folder"), "--qa-port", str(port), "--light"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    client = QaClient("127.0.0.1", port, timeout=20.0)
    try:
        wid = 0
        for _ in range(100):
            time.sleep(0.2)
            try:
                wid = int(client.state().get("cg_wid") or 0)
            except OSError:
                pass
            if wid > 0:
                break
        time.sleep(10.0)  # send nothing, so the app sits idle
        ok = painted(wid, "after 10s idle")
        client.action("new_window", str(ROOT / "folder"))
        time.sleep(2.0)
        client.action("close_tab")  # the only tab, so this closes the second window
        time.sleep(3.0)
        ok = painted(wid, "after closing a second window") and ok
        return 0 if ok else 1
    finally:
        try:
            client.quit()
            proc.wait(timeout=5)
        except Exception:
            proc.kill()


if __name__ == "__main__":
    raise SystemExit(main())
