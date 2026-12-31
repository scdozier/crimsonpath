<p align="center">
  <img src="assets/readme-banner.png" alt="CrimsonPath — A native macOS file manager. Forged in Blood." width="100%" />
</p>

# CrimsonPath

CrimsonPath is a native Mac file manager that helps you organize downloads, edit files, and keep track of your coding projects without leaving the file browser.

<p align="center">
  <a href="https://scdozier.github.io/crimsonpath/"><b>Website</b></a> &middot;
  <a href="#install"><b>Install</b></a> &middot;
  <a href="docs/user-guide.md">User Guide</a> &middot;
  <a href="#features">Features</a> &middot;
  <a href="#benchmarks">Benchmarks</a> &middot;
  <a href="#build--test-from-source">Build &amp; Test</a> &middot;
  <a href="ARCHITECTURE.md">Architecture</a> &middot;
  <a href="mac/PACKAGING.md">macOS Packaging</a> &middot;
  <a href="SECURITY.md">Security</a> &middot;
  <a href="#license">License</a>
</p>

Built with the [Blood programming language](https://blood-lang.org), CrimsonPath runs natively on Apple silicon without Electron or a webview.

<p align="center">
  <img src="site/assets/browse.png" alt="CrimsonPath Light Mode — List view with Liquid Glass toolbar, Finder tags, Git status badge, and Info inspector" width="100%" />
</p>

<p align="center">
  <img src="assets/screenshot-downloads.png" alt="CrimsonPath Light Mode — Downloads folder with Categories filter strip and Storage Overview inspector" width="100%" />
</p>

---

## Install

**macOS 15+ · Apple silicon (`arm64`)** — **[DMG download (v0.1.0, unsigned preview)](https://github.com/scdozier/crimsonpath/releases/download/v0.1.0/CrimsonPath-0.1.0-macos-arm64-unsigned.dmg)** · [Release notes &amp; checksums](https://github.com/scdozier/crimsonpath/releases/tag/v0.1.0)

### Homebrew (unsigned preview)

Review the [cask](https://github.com/scdozier/homebrew-tap/blob/main/Casks/crimsonpath.rb) first, then tap and install (accept the tap-trust prompt, or run `brew trust --cask scdozier/tap/crimsonpath`):

```bash
brew tap scdozier/tap
brew install --cask scdozier/tap/crimsonpath
```

Because `v0.1.0` is an ad-hoc signed preview (not Apple-notarized) and Homebrew applies `com.apple.quarantine` to cask installs, macOS Gatekeeper will block the first launch. After Homebrew finishes (and verifies the DMG SHA-256), allow this verified install using either option:

- **Terminal (before opening):** Verify the bundle signature and clear the quarantine attribute:

  ```bash
  codesign --verify --deep --strict /Applications/CrimsonPath.app
  xattr -dr com.apple.quarantine /Applications/CrimsonPath.app
  ```

- **System Settings:** Try opening **CrimsonPath.app**, click **Done** (do **not** click **Move to Trash**, which deletes the app) on the `"CrimsonPath" Not Opened` prompt, then open **System Settings → Privacy & Security → Open Anyway**.

If you prefer not to bypass Gatekeeper for an unnotarized binary, [build from source](#build--test-from-source) below.

### Manual DMG install

1. Download the DMG and `SHA256SUMS.txt` from the same release. From that folder, run `shasum -a 256 -c SHA256SUMS.txt`. Stop if verification fails.
2. Open the DMG, drag **CrimsonPath.app** to **Applications**, then eject the disk image.
3. Try opening the app. This preview is ad-hoc signed, not notarized. If macOS blocks it and you trust the verified download, click **Done** (not **Move to Trash**), then go to **System Settings → Privacy & Security → Open Anyway**. If you prefer not to make an exception, [build from source](#build--test-from-source) below.

See the [user guide](docs/user-guide.md) for first-run workflows, permissions, and profile data.

---

## Features

- **Tidy Downloads.** See which file types take up the most space, jump to the largest items, and filter by category. Preview where files will go before moving them, and undo the moves if you change your mind.
- **Edit without switching apps.** Open Markdown, code, and plain text in the built-in editor. Preview Markdown alongside the source, jump between headings, and come back to autosaved drafts.
- **See your AI coding activity in one place.** The **AI Agents** view surfaces local, read-only coding telemetry—sessions, usage, and detected projects—across Augment, Codex, Claude Code, Cursor, Grok, OpenCode, and Gemini. It never sends prompts or manages remote accounts, and asks confirmation before adding a detected project to your profile or stopping a local server.
- **Save your workspace.** Pin related files and folders together, browse side by side (`⌘D`), copy or move across panes (`F5` / `F6`), and save layouts (`⌥⌘N`). See a repository’s Git status while browsing, or open the current folder in your preferred terminal (`⌥⇧⌘T`) or editor (`⌥⇧⌘E`).
- **Find space you can reclaim.** Free Up Space shows cleanup candidates such as caches, logs, and old `node_modules` folders. Review what to remove, including optional cleanup for unused Docker or OrbStack data when a daemon is already running (Volumes are protected and container/image removals are permanent).

Familiar Mac features include **Icons** (`⌘1`), **List** (`⌘2`), **Group by Kind** (`⌘3`), and **Group by Date** (`⌘4`) views, tabs (`⌘T`) and windows (`⌘N`), Quick Look (`Space` or `⌘Y`), Spotlight search by name or contents (`⌘F`), Finder tags, native Get Info (`⌘I`) and the inline **Info** inspector (`⌥⌘I`), and a native Liquid Glass toolbar on supported macOS versions.

---

## Benchmarks

Measured for CrimsonPath **0.1.3** on one Apple M4 Pro Mac (`arm64`, macOS 27.2), next to a 0.1.2 build made from the previous commit on the same machine. Nothing here is estimated: the commands under [Reproduce](#reproduce) regenerate the memory and search figures, and results will differ on other Macs.

### Footprint and launch

Same 460-item folder (`qa/finder_bench.py --make-fixture`), `1360x860` windows, no `--qa-port`, 10 s settle, via `qa/memory_bench.py --vs-finder` and `footprint -p <pid> -f bytes --noCategories`. Finder's figures are the whole Finder process, which also hosts the desktop and the user's own windows.

| Metric | CrimsonPath 0.1.3 | macOS Finder | Notes |
| --- | ---: | ---: | --- |
| **Executable size (stripped `--release`)** | **12.8 MiB** (13,374,288 B) | System | `build/CrimsonPath.app/Contents/MacOS/CrimsonPath` |
| **App bundle size (`.app`)** | **14.2 MiB** (14,544 KiB) | System | Includes `AppIcon.icns`, `Info.plist`, and notices |
| **RAM, 1 window (settled)** | **70.8 MiB** List · **84.5 MiB** Icon (0.0% idle CPU) | **367.5 MiB** List · **384.2 MiB** Icon | Peak 205.0–219.8 MiB vs Finder 396.2–425.3 MiB |
| **RAM, 4 windows (settled)** | **207.7 MiB** List · **215.8 MiB** Icon | **426.0 MiB** List · **406.8 MiB** Icon | Peak 403.3–411.0 MiB vs Finder 407.0–433.4 MiB |
| **Cold launch to first window** | **585 ms** median (547–658 ms) | Persistent daemon | 6 launches without `--qa-port`, timed from spawn to the first on-screen window (`CGWindowListCopyWindowInfo`); `instance.sock` ready in 102 ms (median) |

The 0.1.2 build measured within 1.4% of 0.1.3 on every RAM row.

### Search speed

Wall time from starting a search to the last result, median of the three runs after a first (cold) run, through the real app over `--qa-port` (`qa/search_bench.py`). The deep file and the 20-file prefix come from a throwaway fixture the script writes and Spotlight indexes first. CrimsonPath stops at 500 results; `mdfind` and `find` list every match.

| Query (This Mac) | Hits | CrimsonPath 0.1.3 | CrimsonPath 0.1.2 | `mdfind -name` | `find ~ -iname` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Full name of a test file 8 folders deep | 1 | **66 ms** | 146 ms | 44 ms | not found in 60 s |
| 25-character prefix shared by 20 files | 20 | **50 ms** | 227 ms | 38 ms | not found in 60 s |
| `readme` (broad) | 500 shown | **68 ms** (first rows at 34 ms) | 2.28 s | 135 ms for 8,220 | over 60 s |

Searching inside a single folder (the prefix query in this repository, about 250 entries), CrimsonPath's search engine took 26 ms (0.1.2: 192 ms), `mdfind -onlyin` 37 ms, and `find` 6 ms: in a small folder, walking it directly is quicker than asking Spotlight. The first This Mac search after launch also asks macOS for access to Desktop, Documents and Downloads; it took 95 ms in the measured app because access was already decided.

### Search memory

Physical footprint of the app (same tool, sampled every 20 ms for peaks), started on the fixture folder over `--qa-port`, then searching `readme` (500 results).

| Phase | CrimsonPath 0.1.3 | CrimsonPath 0.1.2 |
| --- | ---: | ---: |
| Settled, before searching | 65.1 MiB | 60.0 MiB |
| Peak during the first search (brief) | 240.6 MiB | 239.3 MiB |
| Showing 500 results, 3 s later | 105.9 MiB | 106.2 MiB |
| Peak across 11 more searches | 246.9 MiB | 256.8 MiB |
| After those 11 searches | 112.2 MiB | 122.0 MiB |
| After leaving search | 98.2 MiB | 104.3 MiB |

Finder, showing the same search as a saved search, grew from 364.3 MiB to 381.7 MiB (+17.4 MiB, peak +21.1 MiB).

### Reproduce

```bash
./bin/app                                                    # builds build/CrimsonPath.app
python3 qa/search_bench.py --runs 4 --baseline-ref HEAD \
    --app build/CrimsonPath.app --baseline-app /path/to/older/CrimsonPath.app
python3 qa/search_bench.py --skip-speed --memory --finder-memory \
    --app build/CrimsonPath.app --baseline-app /path/to/older/CrimsonPath.app
python3 qa/finder_bench.py --make-fixture /tmp/cp2bench/Documents
python3 qa/memory_bench.py build/CrimsonPath.app --vs-finder --fixture /tmp/cp2bench/Documents --profile-dir /tmp/cpmb
python3 qa/memory_bench.py build/CrimsonPath.app --multi --fixture /tmp/cp2bench/Documents --profile-dir /tmp/cpmb
```

`qa/search_bench.py --target FILE --folder DIR` times your own files instead of the fixture. Apps launched from a terminal inherit its privacy permissions. `qa/memory_bench.py` needs a short `--profile-dir` when the checkout path is long (macOS limits socket paths to 104 bytes).

---

## Build & Test from Source

### Requirements
- Apple silicon Mac (`arm64`, native shell) running **macOS 15+** (macOS 26+ for Liquid Glass toolbar styling).
- Xcode Command Line Tools (`xcode-select --install`).
- **Blood `0.0.26`** (or let `mac/setup.sh` download and SHA-256-verify it automatically).

### One-step local build & install

From the repository root:

```bash
bash mac/setup.sh               # builds, verifies signature + dylibs, installs to /Applications (or ~/Applications)
bash mac/setup.sh --build-only  # builds and verifies build/CrimsonPath.app without installing
```

### Manual build, test, and verification

```bash
# 1. Check and run all workspace unit tests
blood check && blood test

# 2. Build stripped, ad-hoc signed build/CrimsonPath.app
./bin/app

# 3. Verify dylib self-containment and code signature
bash mac/audit-dylibs.sh build/CrimsonPath.app
codesign --verify --deep --strict build/CrimsonPath.app

# 4. Run the automated QA suite (uses isolated profile & test data)
python3 qa/run_qa.py --app build/CrimsonPath.app --out-dir qa/artifacts/local/shots

# 5. Build a drag-to-Applications DMG (ad-hoc signed, not notarized, by default)
bash mac/build-dmg.sh
```

See [`mac/PACKAGING.md`](mac/PACKAGING.md) and [`mac/SIGNING.md`](mac/SIGNING.md) for Developer ID signing and notarization instructions.

---

## Known Limitations

- **Apple silicon macOS only.** CrimsonPath targets `arm64` macOS 15+; Intel (`x86_64`), Windows, and Linux are not supported.
- **Unsigned preview builds.** Local builds and unsigned preview DMGs are ad-hoc signed (`codesign --sign -`) and not notarized until Developer ID secrets are configured in CI (see [`SECURITY.md`](SECURITY.md) and [`mac/SIGNING.md`](mac/SIGNING.md)).
- **Experimental compiler toolchain.** Pinned to pre-release Blood `0.0.26` (`workspace.blood` + `package.lock`).
- **Atomic save race window.** Like all POSIX atomic-rename editors, a concurrent external write landing between the pre-publish check and `rename` can still overwrite; see [`SECURITY.md`](SECURITY.md) and [`apps/crimsonpath/safe_save.blood`](apps/crimsonpath/safe_save.blood).
- **AI Agents telemetry is local and read-only.** It inspects local tool logs and state directories; it never sends prompts or manages remote agent accounts (stopping a detected local server or adding a project to your profile requires explicit action).

---

## Documentation & Governance

- [`docs/user-guide.md`](docs/user-guide.md) — Browsing, safe file operations, editor drafts, and local profile data.
- [`ARCHITECTURE.md`](ARCHITECTURE.md) — Workspace crates, TEA runtime, event-driven pipes, Objective-C bridges, and memory bounds.
- [`mac/PACKAGING.md`](mac/PACKAGING.md) & [`mac/SIGNING.md`](mac/SIGNING.md) — Bundle contract, dylib audit, DMG builds, and Developer ID notarization.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — Contributor workflow, test isolation rules, and MIT licensing.
- [`SECURITY.md`](SECURITY.md) — Vulnerability reporting, security boundaries, and download verification.
- [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md) — Contributor Covenant v2.1.
- [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md) — Toolchain, package, and framework attributions.

---

## License

CrimsonPath is licensed under the **MIT License** ([`LICENSE`](LICENSE)).
