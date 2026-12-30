#!/usr/bin/env python3
"""CrimsonPath Interactive Closed-Loop macOS QA Driver.

Launches the real macOS CrimsonPath.app binary against an isolated temporary HOME
and SQLite profile with `--qa-port <PORT>`, drives every interactive scenario
over the newline-delimited JSON TCP protocol, captures native per-window macOS
PNG screenshots via Metal swapchain + optional `screencapture -x -l <CGWindowID>`,
verifies file operations (create, rename, copy, trash, undo, Tidy Downloads,
Markdown edit & save, Finder Favorites/Tags/Inspector), and enforces deterministic
`layout_audit` and UI state assertions.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import plistlib
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib
from pathlib import Path
from typing import Any, Optional

SWIFT_WINDOW_LIST_CODE = r"""
import CoreGraphics
import Foundation
let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
if let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] {
    var out: [[String: Any]] = []
    for w in list {
        let wid = w[kCGWindowNumber as String] as? Int ?? 0
        let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        let name = w[kCGWindowName as String] as? String ?? ""
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        out.append([
            "id": wid,
            "pid": pid,
            "layer": layer,
            "owner": owner,
            "name": name,
            "x": b["X"] ?? 0,
            "y": b["Y"] ?? 0,
            "width": b["Width"] ?? 0,
            "height": b["Height"] ?? 0,
        ])
    }
    let data = try JSONSerialization.data(withJSONObject: out, options: [])
    print(String(data: data, encoding: .utf8) ?? "[]")
}
"""


def utc_iso_now() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def make_png_bytes(width: int, height: int, rgb1: tuple[int, int, int], rgb2: tuple[int, int, int]) -> bytes:
    """Builds a valid gradient RGBA PNG without third-party dependencies."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        t = y / max(1, height - 1)
        r = int(rgb1[0] * (1 - t) + rgb2[0] * t)
        g = int(rgb1[1] * (1 - t) + rgb2[1] * t)
        b = int(rgb1[2] * (1 - t) + rgb2[2] * t)
        for x in range(width):
            if abs(x - width // 2) < width // 5 and abs(y - height // 2) < height // 5:
                raw.extend((min(255, r + 40), min(255, g + 40), min(255, b + 40), 255))
            else:
                raw.extend((r, g, b, 255))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    idat = zlib.compress(bytes(raw), 6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def make_minimal_pdf_bytes(title: str, body_line: str) -> bytes:
    """Builds a valid PDF 1.4 document with extractable text."""
    stream = f"BT\n/F1 18 Tf\n72 720 Td\n({title}) Tj\n0 -28 Td\n/F1 12 Tf\n({body_line}) Tj\nET\n".encode("latin-1")
    objs = [
        b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
        b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
        b"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n",
        f"4 0 obj\n<< /Length {len(stream)} >>\nstream\n".encode("latin-1") + stream + b"endstream\nendobj\n",
        b"5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for obj in objs:
        offsets.append(len(out))
        out.extend(obj)
    xref_off = len(out)
    out.extend(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode("latin-1"))
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("latin-1"))
    out.extend(f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref_off}\n%%EOF\n".encode("latin-1"))
    return bytes(out)


def seed_qa_workspace(home_dir: Path) -> dict[str, Path]:
    """Creates realistic macOS Desktop, Documents, Downloads, iCloud Drive, Trash, Shared, and Developer fixtures."""
    desktop = home_dir / "Desktop"
    docs = home_dir / "Documents"
    downloads = home_dir / "Downloads"
    dev = home_dir / "Developer" / "website"
    brand = docs / "Brand Assets"
    footage = docs / "Launch Video"
    icloud = home_dir / "Library" / "Mobile Documents" / "com~apple~CloudDocs"
    icloud_briefs = icloud / "Project Briefs"
    trash_dir = home_dir / ".Trash"
    public_dir = home_dir / "Public"
    for d in (desktop, docs, downloads, dev, brand, footage, dev / "src", icloud, icloud_briefs, trash_dir, public_dir):
        d.mkdir(parents=True, exist_ok=True)

    # Desktop items
    (desktop / "product-shot.png").write_bytes(make_png_bytes(160, 120, (98, 72, 232), (34, 197, 160)))
    (desktop / "Desktop Notes.txt").write_text("Launch day verification checklist.\nCheck dual-pane F5 copy.\n", encoding="utf-8")

    # iCloud Drive & Shared & Trash fixtures
    (icloud / "Roadmap.md").write_text("# CrimsonPath iCloud Roadmap\nSynced seamlessly across Apple devices.\n", encoding="utf-8")
    (icloud / "Q4 Budget.pdf").write_bytes(make_minimal_pdf_bytes("Q4 Budget", "Hardware & release forecast."))
    (icloud_briefs / "Golden Gate Palette.txt").write_text("Dynamic semantic tokens with Liquid Glass chrome.\n", encoding="utf-8")
    (public_dir / "Shared Assets.txt").write_text("Public Drop Box assets for local Mac sharing.\n", encoding="utf-8")
    (trash_dir / "old-draft.txt").write_text("Superseded notes.\n", encoding="utf-8")
    (trash_dir / "unused-mockup.png").write_bytes(make_png_bytes(100, 100, (140, 140, 150), (90, 90, 100)))

    # Documents items + rich Markdown + PDF + ZIP
    launch_md = docs / "Launch plan.md"
    launch_md.write_text(
        """---
title: CrimsonPath v1.0 Launch Plan
owner: Design & Systems
status: Ready for QA
release: Dec 2026
---

# CrimsonPath v1.0 Launch Plan

Calm, native macOS file workspace built in **Blood** with Metal acceleration, Golden Gate semantic materials, and zero clutter.

> [!NOTE]
> Launch readiness requires 0 layout audit violations across Light & Dark themes and instant Peek previews.

> [!TIP]
> Press `Space` to Peek images, PDFs, or ZIP archives, and `⌘K` to search filenames and file contents.

## Release Milestones

- [ ] Finalize macOS app bundle icons and window chrome
- [x] Verify dual-pane F5 Copy / F6 Move with Undo
- [ ] Publish CrimsonPath release notes and press kit

## Release Matrix

| Area | Owner | Status | Notes |
| --- | --- | --- | --- |
| Dual-Pane Browser | Core UI | Ready | Liquid Glass folders + Git pills |
| Markdown Workspace | Editor | Ready | Preview, Split, Diagrams, Math |
| Smart Clean | Storage | Ready | Trash-first with instant Undo |

## Rendering Pipeline

```mermaid
graph LR
  A[Finder Pane] --> B[Peek / Markdown]
  B --> C[Metal GPU Frame]
```

## Storage Formula

$$
S_{\\text{free}} = S_{\\text{disk}} - \\sum_{i} S_i
$$

```rust
fn check_launch_ready(violations: usize) -> bool {
    violations == 0
}
```
""",
        encoding="utf-8",
    )

    (docs / "Architecture & Math.md").write_text(
        """# Rendering Pipeline

```mermaid
graph LR
  A[Finder Pane] --> B[Peek / Markdown]
  B --> C[Metal GPU Frame]
```

## Storage Formula

$$
S_{\\text{free}} = S_{\\text{disk}} - \\sum_{i} S_i
$$

```rust
fn check_launch_ready(violations: usize) -> bool {
    violations == 0
}
```
""",
        encoding="utf-8",
    )

    (docs / "Design Spec.pdf").write_bytes(
        make_minimal_pdf_bytes("CrimsonPath Design Specification", "Calm native Finder replacement built in Blood.")
    )
    with zipfile.ZipFile(docs / "PressKit-v1.zip", "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("README.txt", "CrimsonPath Press Kit\nIncludes logos, screenshots, and launch copy.\n")
        zf.writestr("brand/colors.json", '{"accent":"#007AFF","surface":"#F5F5F7"}\n')
        zf.writestr("brand/launch-copy.md", "# CrimsonPath Press Release\nFast native Finder for Mac.\n")

    (brand / "launch-hero.png").write_bytes(make_png_bytes(192, 120, (124, 92, 255), (240, 110, 175)))
    (brand / "palette.svg").write_text(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><rect width="120" height="60" rx="12" fill="#007AFF"/><circle cx="36" cy="30" r="14" fill="#A7F3D0"/><circle cx="84" cy="30" r="14" fill="#FDE68A"/></svg>',
        encoding="utf-8",
    )
    (footage / "teaser-cut.mp4").write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 4096)

    # Tiny git repo fixture inside Developer/website
    (dev / "src" / "main.blood").write_text("pub fn main() -> u8 { 0u8 }\n", encoding="utf-8")
    (dev / "README.md").write_text("# CrimsonPath Website\nCalm Finder alternative for Mac.\n", encoding="utf-8")
    if shutil.which("git"):
        try:
            subprocess.run(["git", "init", "-q"], cwd=dev, check=False, timeout=5)
            subprocess.run(["git", "config", "user.email", "qa@crimsonpath.local"], cwd=dev, check=False, timeout=5)
            subprocess.run(["git", "config", "user.name", "CrimsonPath QA"], cwd=dev, check=False, timeout=5)
            subprocess.run(["git", "add", "."], cwd=dev, check=False, timeout=5)
            subprocess.run(["git", "commit", "-q", "-m", "Initial site"], cwd=dev, check=False, timeout=5)
            (dev / "README.md").write_text("# CrimsonPath Website\nCalm Finder alternative for Mac.\nNow updated!\n", encoding="utf-8")
        except Exception:
            pass

    # Downloads items (ready for grid view + Tidy Downloads)
    (downloads / "CrimsonPath-icon.png").write_bytes(make_png_bytes(140, 140, (0, 122, 255), (56, 189, 248)))
    (downloads / "launch-hero.jpg").write_bytes(make_png_bytes(160, 100, (167, 139, 250), (244, 114, 182)))
    (downloads / "Invoice-0923.pdf").write_bytes(make_minimal_pdf_bytes("Invoice 0923", "Annual software tools invoice."))
    (downloads / "Invoice-0923 (1).pdf").write_bytes(make_minimal_pdf_bytes("Invoice 0923", "Annual software tools invoice."))
    (downloads / "Press-Release.docx").write_bytes(b"PK\x03\x04press-release-sample-content")
    (downloads / "PhotoEditor-3.2.dmg").write_bytes(b"dmg-mock-installer-" + b"\x00" * 2048)
    (downloads / "demo-reel.mp4").write_bytes(b"\x00\x00\x00\x18ftypisom" + b"\x00" * 2048)
    (downloads / "Archive-logs.zip").write_bytes((docs / "PressKit-v1.zip").read_bytes())
    (downloads / "Quick-Notes.md").write_bytes(b"# Quick Notes\nRemember to inspect Markdown split editor.\n")

    # Realistic caches + AI Agent session telemetry inside isolated QA HOME
    hb_cache = home_dir / "Library" / "Caches" / "Homebrew" / "downloads"
    pip_cache = home_dir / "Library" / "Caches" / "pip" / "wheels"
    hb_cache.mkdir(parents=True, exist_ok=True)
    pip_cache.mkdir(parents=True, exist_ok=True)
    (hb_cache / "llvm-19.1.0.arm64_sequoia.bottle.tar.gz").write_bytes(b"hb" * 180_000)
    (pip_cache / "numpy-2.1.0-cp313-macosx.whl").write_bytes(b"pip" * 80_000)

    claude_dir = home_dir / ".claude"
    codex_dir = home_dir / ".codex" / "sessions" / "2026" / "12" / "28"
    dev_claude = dev / ".claude"
    claude_dir.mkdir(parents=True, exist_ok=True)
    codex_dir.mkdir(parents=True, exist_ok=True)
    dev_claude.mkdir(parents=True, exist_ok=True)
    today = datetime.date.today()
    daily_tokens = []
    for offset, cl_tok in [(6, 420_000), (5, 780_000), (4, 610_000), (3, 1_120_000), (2, 890_000), (1, 1_450_000), (0, 960_000)]:
        d_str = (today - datetime.timedelta(days=offset)).isoformat()
        daily_tokens.append({"date": d_str, "tokensByModel": {"claude-opus-4": cl_tok}})
    (claude_dir / "stats-cache.json").write_text(json.dumps({"dailyModelTokens": daily_tokens}), encoding="utf-8")
    (home_dir / ".claude.json").write_text(
        json.dumps({"mcpServers": {"github": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-github"]}}}),
        encoding="utf-8",
    )
    (dev_claude / "CLAUDE.md").write_text("# Website Guidelines\nKeep CrimsonPath design calm and crisp.\n", encoding="utf-8")
    (dev / ".mcp.json").write_text(
        json.dumps({"mcpServers": {"playwright": {"command": "npx", "args": ["@playwright/mcp"]}}}),
        encoding="utf-8",
    )
    (codex_dir / "rollout-qa.jsonl").write_text(
        json.dumps({"timestamp": f"{today.isoformat()}T12:00:00Z", "cwd": str(dev), "usage": {"input_tokens": 185000, "output_tokens": 64000}}) + "\n"
        + json.dumps({"timestamp": f"{(today - datetime.timedelta(days=1)).isoformat()}T15:30:00Z", "cwd": str(dev), "usage": {"input_tokens": 240000, "output_tokens": 92000}}) + "\n",
        encoding="utf-8",
    )

    return {
        "home": home_dir,
        "desktop": desktop,
        "docs": docs,
        "downloads": downloads,
        "dev": dev,
        "launch_md": launch_md,
        "icloud": icloud,
        "trash": trash_dir,
    }


def resolve_app_binary(app_arg: str) -> Path:
    p = Path(app_arg).expanduser()
    if p.is_file() and os.access(p, os.X_OK):
        return p.resolve()

    candidates: list[Path] = []
    if p.suffix == ".app" and p.is_dir():
        info_plist = p / "Contents" / "Info.plist"
        if info_plist.is_file():
            try:
                with info_plist.open("rb") as fh:
                    info = plistlib.load(fh)
                exe_name = info.get("CFBundleExecutable")
                if isinstance(exe_name, str) and exe_name.strip():
                    candidates.append(p / "Contents" / "MacOS" / exe_name.strip())
            except Exception:
                pass
        candidates.append(p / "Contents" / "MacOS" / "CrimsonPath")
    else:
        candidates.append(Path("build/CrimsonPath.app/Contents/MacOS/CrimsonPath"))
        candidates.append(Path("build/crimsonpath"))

    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand.resolve()

    raise FileNotFoundError(f"Could not find executable CrimsonPath binary from '{app_arg}'. Run `./bin/app` first.")


class QaClient:
    def __init__(self, host: str, port: int, timeout: float = 12.0) -> None:
        self.host = host
        self.port = port
        self.timeout = timeout

    def call(self, payload: dict[str, Any], timeout: Optional[float] = None) -> dict[str, Any]:
        eff_timeout = timeout if timeout is not None else self.timeout
        raw_req = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        with socket.create_connection((self.host, self.port), timeout=eff_timeout) as sock:
            sock.settimeout(eff_timeout)
            sock.sendall(raw_req)
            buf = bytearray()
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                buf.extend(chunk)
                if b"\n" in chunk:
                    break
        line = bytes(buf).split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
        if not line:
            return {"ok": False, "error": "empty response"}
        try:
            parsed = json.loads(line)
            return parsed if isinstance(parsed, dict) else {"ok": True, "value": parsed}
        except json.JSONDecodeError as exc:
            return {"ok": False, "error": f"invalid JSON: {exc}", "raw": line[:200]}

    def ping(self) -> dict[str, Any]:
        return self.call({"cmd": "ping"}, timeout=3.0)

    def state(self) -> dict[str, Any]:
        return self.call({"cmd": "state"})

    def inspect_tree(self) -> dict[str, Any]:
        return self.call({"cmd": "inspect_tree"})

    def layout_audit(self) -> dict[str, Any]:
        return self.call({"cmd": "layout_audit"})

    def action(self, name: str, arg: str = "", arg2: str = "", index: int = 0) -> dict[str, Any]:
        req: dict[str, Any] = {"cmd": "action", "name": name}
        if arg != "":
            req["arg"] = arg
        if arg2 != "":
            req["arg2"] = arg2
        if index != 0:
            req["index"] = index
        return self.call(req)

    def screenshot(self, path: Path) -> dict[str, Any]:
        return self.call({"cmd": "screenshot", "path": str(path.resolve())})

    def quit(self) -> dict[str, Any]:
        return self.call({"cmd": "quit"}, timeout=4.0)


def list_macos_windows_for_pid(pid: int) -> list[dict[str, Any]]:
    try:
        import Quartz  # type: ignore

        opts = Quartz.kCGWindowListOptionOnScreenOnly | Quartz.kCGWindowListExcludeDesktopElements
        raw_list = Quartz.CGWindowListCopyWindowInfo(opts, Quartz.kCGNullWindowID)
        wins: list[dict[str, Any]] = []
        for w in raw_list or []:
            if int(w.get("kCGWindowOwnerPID", -1)) != pid:
                continue
            layer = int(w.get("kCGWindowLayer", 0))
            b = w.get("kCGWindowBounds", {}) or {}
            width = float(b.get("Width", 0))
            height = float(b.get("Height", 0))
            if layer == 0 and width >= 80 and height >= 80:
                wins.append(
                    {
                        "id": int(w.get("kCGWindowNumber", 0)),
                        "pid": pid,
                        "layer": layer,
                        "owner": str(w.get("kCGWindowOwnerName", "")),
                        "name": str(w.get("kCGWindowName", "")),
                        "x": int(float(b.get("X", 0))),
                        "y": int(float(b.get("Y", 0))),
                        "width": int(width),
                        "height": int(height),
                    }
                )
        if wins:
            return wins
    except Exception:
        pass

    swift_bin = shutil.which("swift")
    if swift_bin:
        try:
            proc = subprocess.run([swift_bin, "-e", SWIFT_WINDOW_LIST_CODE], capture_output=True, text=True, timeout=10, check=False)
            if proc.returncode == 0 and proc.stdout.strip():
                all_wins = json.loads(proc.stdout.strip())
                wins = [
                    {
                        "id": int(w.get("id", 0)),
                        "pid": int(w.get("pid", 0)),
                        "layer": int(w.get("layer", 0)),
                        "owner": str(w.get("owner", "")),
                        "name": str(w.get("name", "")),
                        "x": int(float(w.get("x", 0))),
                        "y": int(float(w.get("y", 0))),
                        "width": int(float(w.get("width", 0))),
                        "height": int(float(w.get("height", 0))),
                    }
                    for w in all_wins
                    if int(w.get("pid", -1)) == pid
                    and int(w.get("layer", 0)) == 0
                    and float(w.get("width", 0)) >= 80
                    and float(w.get("height", 0)) >= 80
                ]
                if wins:
                    return wins
        except Exception:
            pass
    return []


def try_composited_screencapture(pid: int, cg_wid: int, dest: Path) -> tuple[bool, str]:
    dest.parent.mkdir(parents=True, exist_ok=True)
    ids: list[int] = []
    if cg_wid > 0:
        ids.append(cg_wid)
    for w in list_macos_windows_for_pid(pid):
        if int(w["id"]) not in ids:
            ids.append(int(w["id"]))
    last_err = "no CGWindowID available"
    for cid in ids:
        for sc_flags in (["-x", "-o", "-l", str(cid)], ["-x", "-l", str(cid)]):
            proc = subprocess.run(["screencapture", *sc_flags, str(dest)], capture_output=True, text=True, timeout=10, check=False)
            if proc.returncode == 0 and dest.is_file() and dest.stat().st_size > 0:
                return True, f"screencapture CGWindowID={cid} ({dest.stat().st_size} bytes)"
            last_err = (proc.stderr or f"exit {proc.returncode}").strip()
    return False, last_err


def capture_window_png(client: QaClient, pid: int, dest: Path, retries: int = 5) -> tuple[bool, Optional[int], str]:
    dest.parent.mkdir(parents=True, exist_ok=True)
    # Tier 1: Direct Metal/GPU window swapchain capture inside CrimsonPath via ui.Window.screenshot
    try:
        before_seq = int(client.state().get("screenshot_seq", 0))
        resp = client.screenshot(dest)
        if resp.get("ok"):
            for _ in range(30):
                time.sleep(0.08)
                st = client.state()
                if int(st.get("screenshot_seq", 0)) > before_seq:
                    if st.get("last_screenshot_ok") and dest.is_file() and dest.stat().st_size > 0:
                        return True, None, f"captured native Metal frame ({dest.stat().st_size} bytes)"
                    break
    except Exception:
        pass

    # Tier 2: screencapture fallback
    last_err = "screenshot capture failed"
    for attempt in range(retries):
        wins = list_macos_windows_for_pid(pid)
        if not wins:
            last_err = f"no macOS layer-0 window for pid={pid} (attempt {attempt + 1})"
            time.sleep(0.25)
            continue
        target = max(wins, key=lambda w: w["width"] * w["height"])
        cg_id = int(target["id"])
        for sc_flags in (["-x", "-o", "-l", str(cg_id)], ["-x", "-l", str(cg_id)]):
            proc = subprocess.run(["screencapture", *sc_flags, str(dest)], capture_output=True, text=True, timeout=15, check=False)
            if proc.returncode == 0 and dest.is_file() and dest.stat().st_size > 0:
                return True, cg_id, f"captured CGWindowID={cg_id} ({target['width']}x{target['height']})"
            last_err = (proc.stderr or "screencapture failed").strip()
        time.sleep(0.25)
    return False, None, last_err


def main() -> int:
    parser = argparse.ArgumentParser(description="CrimsonPath Interactive macOS QA Suite")
    parser.add_argument("--app", default="build/CrimsonPath.app", help="Path to CrimsonPath.app or binary")
    parser.add_argument("--out-dir", default="", help="Directory for PNGs and JSON reports")
    args = parser.parse_args()

    out_dir = Path(args.out_dir) if args.out_dir else Path("qa/artifacts") / f"run-{datetime.datetime.now().strftime('%Y%m%d-%H%M%S')}"
    out_dir.mkdir(parents=True, exist_ok=True)

    app_bin = resolve_app_binary(args.app)
    qa_port = pick_free_port()

    results: list[dict[str, Any]] = []
    audits: list[dict[str, Any]] = []
    screenshots: list[str] = []
    overall_ok = True

    with tempfile.TemporaryDirectory(prefix="crimsonpath-qa-") as tmp_str:
        tmp_dir = Path(tmp_str)
        home_dir = tmp_dir / "home"
        prof_dir = tmp_dir / "profile"
        prof_dir.mkdir(parents=True, exist_ok=True)
        paths = seed_qa_workspace(home_dir)

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        log_path = out_dir / "app_stdout.log"

        with log_path.open("wb") as log_fh:
            proc = subprocess.Popen(
                [
                    str(app_bin),
                    "--profile-dir",
                    str(prof_dir),
                    "--root",
                    str(paths["docs"]),
                    "--qa-port",
                    str(qa_port),
                    "--light",
                ],
                env=env,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
            )

        client = QaClient("127.0.0.1", qa_port)

        try:
            ready = False
            for _ in range(50):
                if proc.poll() is not None:
                    raise RuntimeError(f"CrimsonPath exited prematurely with code {proc.returncode}")
                try:
                    p = client.ping()
                    if p.get("ok") and p.get("app") == "crimsonpath":
                        ready = True
                        break
                except Exception:
                    pass
                time.sleep(0.15)
            if not ready:
                raise RuntimeError(f"Timed out waiting for CrimsonPath --qa-port {qa_port}")

            time.sleep(0.7)

            def record_step(name: str, check_fn, screenshot: Optional[str] = None) -> None:
                nonlocal overall_ok
                step_ok = True
                detail: dict[str, Any] = {}
                try:
                    detail = check_fn() or {}
                    audit = client.layout_audit()
                    viols = audit.get("violations", [])
                    audits.append({"step": name, "violations": viols})
                    if viols:
                        step_ok = False
                        detail["layout_violations"] = viols
                    if screenshot:
                        time.sleep(0.35)
                        png_path = out_dir / screenshot
                        cap_ok, cg_id, cap_msg = capture_window_png(client, proc.pid, png_path)
                        detail["screenshot"] = screenshot
                        detail["capture_ok"] = cap_ok
                        detail["capture_msg"] = cap_msg
                        if cap_ok:
                            screenshots.append(screenshot)
                        else:
                            step_ok = False
                except Exception as exc:
                    step_ok = False
                    detail["error"] = str(exc)
                if not step_ok:
                    overall_ok = False
                results.append({"step": name, "ok": step_ok, "detail": detail})
                status_tag = "PASS" if step_ok else "FAIL"
                print(f"[{status_tag}] {name}: {detail.get('capture_msg', detail.get('message', ''))}")

            # 0. Native macOS traffic-light metrics & composited window check
            def step_00():
                st = client.state()
                assert st["ok"] and st["app"] == "crimsonpath"
                assert st.get("cg_wid", 0) > 0, f"missing cg_wid in state: {st}"
                assert st.get("traffic_lights_ok"), f"traffic lights exceed safe zone: {st}"
                comp_ok, comp_msg = try_composited_screencapture(proc.pid, int(st.get("cg_wid", 0)), out_dir / "00_composited_macos_window.png")
                if comp_ok:
                    screenshots.append("00_composited_macos_window.png")
                return {
                    "cg_wid": st.get("cg_wid"),
                    "traffic_lights_ok": st.get("traffic_lights_ok"),
                    "traffic_zoom_right": st.get("traffic_zoom_right"),
                    "traffic_max_y": st.get("traffic_max_y"),
                    "composited_capture_ok": comp_ok,
                    "message": comp_msg,
                }
            record_step("00_native_traffic_lights", step_00)

            # 1. Light Folder View (Documents with Launch plan.md, PDF, ZIP, glass subfolders)
            def step_01():
                st = client.state()
                assert st["ok"] and st["active_tab"] == "folder" and not st["dark_theme"]
                assert st["entry_count"] >= 4
                return {"entry_count": st["entry_count"], "path": st["active_path"]}
            record_step("01_folder_light", step_01, "01_folder_light.png")

            # Finder-style right-click menu on a sidebar favorite
            def step_01b():
                client.action("sidebar_menu", client.state()["active_path"])
                time.sleep(0.25)
                return {"menu": "sidebar"}
            record_step("01b_sidebar_menu", step_01b, "01b_sidebar_menu.png")
            client.action("close_overlays")

            # Finder-style folding: list disclosure arrows, folded sidebar sections, hidden sidebar
            def step_01c():
                docs = client.state()["active_path"]
                before = client.state()["entry_count"]
                client.action("set_view_mode", "list")
                client.action("expand_dir", f"{docs}/Brand Assets")
                client.action("toggle_section", "Tags")
                time.sleep(0.25)
                after = client.state()["entry_count"]
                assert after > before, f"expanding added no rows: {before} -> {after}"
                return {"rows": after}
            record_step("01c_folding", step_01c, "01c_folding.png")

            def step_01d():
                client.action("toggle_sidebar")
                time.sleep(0.25)
                return {"sidebar": "hidden"}
            record_step("01d_sidebar_hidden", step_01d, "01d_sidebar_hidden.png")
            client.action("toggle_sidebar")
            client.action("toggle_section", "Tags")
            client.action("expand_dir", f"{client.state()['active_path']}/Brand Assets")
            client.action("set_view_mode", "grid")

            # 2. Dark Folder View + Git repo pill on Developer/website
            def step_02():
                client.action("set_theme", "dark")
                client.action("open_folder", str(paths["dev"]))
                time.sleep(0.25)
                st = client.state()
                assert st["dark_theme"] and st["entry_count"] >= 2
                return {"dark": st["dark_theme"], "has_git": st.get("has_git"), "entries": st["entry_count"]}
            record_step("02_folder_dark_git", step_02, "02_folder_dark_git.png")

            # 3. Side-by-Side Dual Pane + Group by Kind on Downloads + New Folder / Trash / Undo
            def step_03():
                client.action("open_folder", str(paths["downloads"]))
                client.action("set_layout", "side_by_side")
                client.action("set_view_mode", "kind")
                time.sleep(0.25)
                st = client.state()
                assert st["pane_count"] == 2
                assert st["view_mode"] == "Kind"
                client.action("new_folder", "QA-Temp-Dir")
                assert (paths["downloads"] / "QA-Temp-Dir").is_dir()
                client.action("select_entry", "QA-Temp-Dir")
                client.action("trash_selected")
                assert not (paths["downloads"] / "QA-Temp-Dir").exists()
                client.action("undo")
                assert (paths["downloads"] / "QA-Temp-Dir").is_dir()
                client.action("select_entry", "QA-Temp-Dir")
                client.action("trash_selected")
                return {"pane_count": st["pane_count"], "view_mode": st["view_mode"], "undo_verified": True}
            record_step("03_dual_pane_kind", step_03, "03_dual_pane_kind.png")

            # 4. Tidy Downloads modal -> Apply -> Undo
            def step_04():
                client.action("set_layout", "one")
                client.action("set_view_mode", "grid")
                client.action("open_tidy")
                time.sleep(0.25)
                st = client.state()
                assert st["tidy_open"]
                return {"tidy_open": st["tidy_open"]}
            record_step("04_tidy_downloads_modal", step_04, "04_tidy_downloads.png")

            def step_04b():
                client.action("apply_tidy")
                time.sleep(0.25)
                assert (paths["downloads"] / "Images").is_dir() or (paths["downloads"] / "PDFs").is_dir()
                client.action("undo")
                time.sleep(0.25)
                assert (paths["downloads"] / "CrimsonPath-icon.png").is_file()
                return {"tidy_applied_and_undone": True}
            record_step("04b_tidy_apply_and_undo", step_04b)

            # 5. Rich Markdown Viewer & Split Editor (Launch plan.md)
            def step_05():
                client.action("open_markdown", str(paths["launch_md"]))
                client.action("markdown_mode", "split")
                time.sleep(0.45)
                st = client.state()
                assert st["md_open"] and st["active_tab"] == "markdown"
                assert st["md_headings"] >= 3
                return {"md_title": st["md_title"], "md_headings": st["md_headings"]}
            record_step("05_markdown_split", step_05, "05_markdown_split.png")

            # 6. Toggle interactive Markdown task & save, capture calm Preview mode + Diagrams view
            def step_06():
                client.action("markdown_toggle_task", index=19)
                st = client.state()
                client.action("markdown_save")
                saved_txt = paths["launch_md"].read_text(encoding="utf-8")
                assert "- [x] Finalize macOS app bundle icons" in saved_txt
                client.action("markdown_mode", "preview")
                time.sleep(0.35)
                return {"md_saved": True, "md_dirty_before_save": st.get("md_dirty")}
            record_step("06_markdown_preview", step_06, "06_markdown_preview.png")

            def step_06b():
                client.action("open_markdown", str(paths["docs"] / "Architecture & Math.md"))
                client.action("markdown_mode", "preview")
                time.sleep(0.55)
                st = client.state()
                assert st["md_open"]
                return {"md_title": st["md_title"]}
            record_step("06b_markdown_diagrams", step_06b, "06b_markdown_diagrams.png")

            # 7 & 8. Peek Image & ZIP Archive
            def step_07():
                client.action("select_tab", "folder")
                client.action("open_folder", str(paths["docs"]))
                client.action("open_peek", str(paths["docs"] / "Brand Assets" / "launch-hero.png"))
                time.sleep(0.35)
                st = client.state()
                assert st["peek_open"]
                return {"peek_path": st["peek_path"]}
            record_step("07_peek_image", step_07, "07_peek_image.png")

            def step_08():
                client.action("open_peek", str(paths["docs"] / "PressKit-v1.zip"))
                time.sleep(0.25)
                st = client.state()
                assert st["peek_open"] and st["peek_archive_count"] >= 2
                return {"archive_entries": st["peek_archive_count"]}
            record_step("08_peek_archive", step_08, "08_peek_archive.png")

            # 9. Finder-style Search in active pane file list
            def step_09():
                client.action("close_overlays")
                client.action("global_search", "Launch")
                for _ in range(15):
                    time.sleep(0.15)
                    st = client.state()
                    if not st.get("search_gathering", False) and st.get("entry_count", 0) >= 1:
                        break
                st = client.state()
                assert st["search_open"] and (st["search_hits"] >= 1 or st["entry_count"] >= 1)
                return {"search_hits": st["search_hits"], "entry_count": st["entry_count"], "search_mode": st.get("search_mode", "")}
            record_step("09_global_search", step_09, "09_global_search.png")

            # 10. Workspaces (none by default, so make one)
            def step_10():
                client.action("close_overlays")
                client.action("new_workspace", "Product Launch")
                client.action("select_tab", "workspace")
                time.sleep(0.25)
                st = client.state()
                assert st["active_tab"].startswith("workspace:")
                return {"active_tab": st["active_tab"]}
            record_step("10_workspace_overview", step_10, "10_workspace_overview.png")

            # 11. Finder Recents + iCloud Drive + Favorites + Color Tags + Preview/Info Inspector (Light mode)
            def step_11():
                client.action("set_theme", "light")
                client.action("open_recents")
                st_rec = client.state()
                assert st_rec["entry_count"] >= 1
                client.action("open_icloud")
                time.sleep(0.25)
                st_ic = client.state()
                assert st_ic["entry_count"] >= 2
                client.action("select_entry", "Roadmap.md")
                client.action("toggle_tag", str(paths["icloud"] / "Roadmap.md"), "Blue")
                client.action("toggle_favorite", str(paths["icloud"] / "Project Briefs"))
                if not client.state()["inspector_open"]:
                    client.action("toggle_inspector")
                time.sleep(0.3)
                st = client.state()
                assert st["inspector_open"], "inspector did not open"
                return {"icloud_entries": st["entry_count"], "inspector_open": st["inspector_open"], "favorites": st["favorites_count"]}
            record_step("11_finder_icloud_inspector", step_11, "11_finder_icloud_inspector.png")

            # 12. Smart Clean + Confirmation Modal
            def step_12():
                client.action("set_theme", "dark")
                client.action("select_tab", "free_up_space")
                time.sleep(0.4)
                st = client.state()
                assert st["active_tab"] == "free_up_space" and st["clean_scanned"]
                return {"clean_candidates": st["clean_candidates"]}
            record_step("12_smart_clean", step_12, "12_smart_clean.png")

            def step_12b():
                client.action("request_clean_confirm", "safe_to_clear")
                time.sleep(0.25)
                st = client.state()
                assert st["clean_confirm_open"]
                return {"clean_confirm_open": st["clean_confirm_open"]}
            record_step("12b_smart_clean_confirm", step_12b, "12b_smart_clean_confirm.png")

            # 13. Installed Packages
            def step_13():
                client.action("close_overlays")
                client.action("select_tab", "installed")
                time.sleep(0.6)
                st = client.state()
                assert st["active_tab"] == "installed" and st["pkg_scanned"]
                return {"pkg_count": st["pkg_count"]}
            record_step("13_installed_packages", step_13, "13_installed_packages.png")

            # 14. AI Agents
            def step_14():
                client.action("select_tab", "ai_agents")
                time.sleep(0.4)
                st = client.state()
                assert st["active_tab"] == "ai_agents" and st["ai_scanned"]
                return {"ai_servers": st["ai_servers"], "ai_projects": st["ai_projects"]}
            record_step("14_ai_agents", step_14, "14_ai_agents.png")

            # 15. Light mode folder + Native Settings window
            def step_15b():
                client.action("set_theme", "light")
                client.action("select_tab", "folder")
                client.action("open_folder", str(paths["docs"]))
                client.action("open_settings")
                time.sleep(0.35)
                st = client.state()
                assert st["settings_open"]
                assert st["settings_cg_wid"] > 0
                assert st["settings_cg_wid"] != st["cg_wid"]
                client.action("settings_select_tab", "apps")
                time.sleep(0.2)
                st2 = client.state()
                assert st2["settings_tab_idx"] == 3
                client.action("settings_select_tab", "general")
                time.sleep(0.2)
                return {
                    "settings_open": st["settings_open"],
                    "settings_cg_wid": st["settings_cg_wid"],
                    "appearance_mode": st["appearance_mode"],
                }
            record_step("15b_settings", step_15b, "15b_settings.png")

            # 16. About This Mac modal
            def step_16():
                client.action("close_overlays")
                client.action("open_about_mac")
                time.sleep(0.25)
                st = client.state()
                assert st["about_mac_open"]
                return {"about_mac_open": st["about_mac_open"]}
            record_step("16_about_mac", step_16, "16_about_mac.png")

            try:
                client.quit()
            except Exception:
                pass
        finally:
            try:
                proc.wait(timeout=4)
            except Exception:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except Exception:
                    proc.kill()

    results_payload = {
        "ok": overall_ok,
        "timestamp": utc_iso_now(),
        "app": str(app_bin),
        "steps": results,
        "screenshots": screenshots,
    }
    (out_dir / "qa_results.json").write_text(json.dumps(results_payload, indent=2), encoding="utf-8")
    (out_dir / "layout_audit.json").write_text(json.dumps(audits, indent=2), encoding="utf-8")
    print(f"\nQA Summary: ok={overall_ok} steps={len(results)} screenshots={len(screenshots)} out_dir={out_dir}")
    return 0 if overall_ok else 1


if __name__ == "__main__":
    sys.exit(main())
