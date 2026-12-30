#!/usr/bin/env python3
"""A disk change must reach background windows too, not only the front one.

    python3 qa/multiwindow_e2e.py build/CrimsonPath.app

Uses a throwaway HOME and folders under qa/artifacts/data.
"""
import os, shutil, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_qa import QaClient, pick_free_port, resolve_app_binary  # type: ignore

ROOT = Path(__file__).resolve().parent / "artifacts" / "data" / "cp2test-multiwin"


def main() -> int:
    app = resolve_app_binary(str(Path(sys.argv[1]).resolve()))
    shutil.rmtree(ROOT, ignore_errors=True)
    dirs = {n: ROOT / n for n in ("home", "prof", "A", "B", "C")}
    for d in dirs.values():
        d.mkdir(parents=True)
    for n in "ABC":
        (dirs[n] / "old.txt").write_text("x")
    port = pick_free_port()
    proc = subprocess.Popen(
        [str(app), "--profile-dir", str(dirs["prof"]), "--root", str(dirs["A"]), "--qa-port", str(port), "--light"],
        env={**os.environ, "HOME": str(dirs["home"])}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    client = QaClient("127.0.0.1", port, timeout=20.0)
    try:
        for _ in range(100):
            time.sleep(0.2)
            try:
                if client.ping().get("ok"):
                    break
            except OSError:
                pass
        # Three windows: A and B end up behind C.
        for n in "BC":
            client.action("new_window", str(dirs[n]))
            time.sleep(1.0)
        time.sleep(6.0)  # older than any listing cache
        for n in "ABC":
            (dirs[n] / f"new-{n}.txt").write_text("x")
        time.sleep(3.0)
        failed = []
        for n in "CBA":  # front first; closing it brings the next one forward
            st = client.state()
            found = client.action("select_entry", f"new-{n}.txt").get("ok")
            print(f"window {n}: path={Path(st.get('active_path', '')).name} entries={st.get('entry_count')} sees new file={found}")
            if not found:
                failed.append(n)
            if n != "A":
                client.action("close_tab")
                time.sleep(1.0)
        print("PASS" if not failed else f"FAIL: stale windows {failed}")
        return 1 if failed else 0
    finally:
        try:
            client.quit()
            proc.wait(timeout=5)
        except Exception:
            proc.kill()


if __name__ == "__main__":
    raise SystemExit(main())
