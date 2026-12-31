<p align="center">
  <img src="assets/readme-banner.png" alt="CrimsonPath — A native macOS file manager. Forged in Blood." width="100%" />
</p>

# CrimsonPath

A fast, native Mac file manager that doesn't eat half your RAM for breakfast. Organize Downloads, edit Markdown and code, peek inside files, and keep tabs on your coding projects—all without leaving your file browser.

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

Forged in the [Blood programming language](https://blood-lang.org), CrimsonPath runs natively on Apple silicon—no Electron, no Chromium, no webview wrapper.

<p align="center">
  <img src="site/assets/browse.png" alt="CrimsonPath Light Mode — List view with Liquid Glass toolbar, Finder tags, Git status badge, and Info inspector" width="100%" />
</p>

<p align="center">
  <img src="assets/screenshot-downloads.png" alt="CrimsonPath Light Mode — Downloads folder with Categories filter strip and Storage Overview inspector" width="100%" />
</p>

---

## Install

**macOS 15+ · Apple silicon (`arm64`)** — **[DMG download (v0.1.0, unsigned preview)](https://github.com/scdozier/crimsonpath/releases/download/v0.1.0/CrimsonPath-0.1.0-macos-arm64-unsigned.dmg)** · [Release notes &amp; checksums](https://github.com/scdozier/crimsonpath/releases/tag/v0.1.0)

### Homebrew (recommended for preview builds)

Give the [cask](https://github.com/scdozier/homebrew-tap/blob/main/Casks/crimsonpath.rb) a quick look, then tap and install (accept the tap-trust prompt, or run `brew trust --cask scdozier/tap/crimsonpath`):

```bash
brew tap scdozier/tap
brew install --cask scdozier/tap/crimsonpath
```

Because `v0.1.0` is an ad-hoc signed preview (not Apple-notarized yet) and Homebrew adds `com.apple.quarantine`, macOS Gatekeeper will pause on first launch. Once Homebrew finishes verifying the SHA-256 checksum, let macOS know you trust it:

- **Quickest via Terminal:** Verify the signature and clear the quarantine flag:

  ```bash
  codesign --verify --deep --strict /Applications/CrimsonPath.app
  xattr -dr com.apple.quarantine /Applications/CrimsonPath.app
  ```

- **Or via System Settings:** Open **CrimsonPath.app**, click **Done** (not **Move to Trash**!) on the `"CrimsonPath" Not Opened` prompt, then head to **System Settings → Privacy & Security → Open Anyway**.

Prefer building from source instead? Jump straight to [Build & Test from Source](#build--test-from-source).

### Manual DMG install

1. Grab the DMG and `SHA256SUMS.txt` from the same release and verify the checksum with `shasum -a 256 -c SHA256SUMS.txt` (stop if it fails).
2. Open the DMG, drag **CrimsonPath.app** into **Applications**, and eject the disk image.
3. Launch the app. Since preview builds are ad-hoc signed, click **Done** (not **Move to Trash**) if Gatekeeper asks, then click **Open Anyway** in **System Settings → Privacy & Security**.

Check out the [user guide](docs/user-guide.md) for shortcuts, workflows, permissions, and profile data details.

---

## Features

- **Tame your Downloads.** See which file types are hogging space, jump right to the biggest culprits, and filter by category. Preview Tidy Downloads moves before anything touches disk—and undo them in one click if you change your mind.
- **Edit without app-hopping.** Open Markdown, code, and plain text right inside the built-in editor. Split-preview Markdown next to the source, hop between headings, and rely on autosaved drafts.
- **Keep an eye on your AI coding tools.** The **AI Agents** view shows local, read-only telemetry—sessions, usage, and detected projects—across Augment, Codex, Claude Code, Cursor, Grok, OpenCode, and Gemini. Nothing leaves your machine, and it always asks before adding a project or stopping a local server.
- **Set up your workspace your way.** Pin favorite files and folders together, go dual-pane (`⌘D`), copy or move across panes (`F5` / `F6`), and save layouts (`⌥⌘N`). Spot Git status badges while browsing, or launch your favorite terminal (`⌥⇧⌘T`) or editor (`⌥⇧⌘E`) right in the current folder.
- **Reclaim wasted disk space.** **Free Up Space** rounds up cleanup candidates like caches, logs, and forgotten `node_modules` directories—plus optional cleanup for unused Docker or OrbStack data when a daemon is running (Volumes stay protected, and container/image removals are permanent).

Plus all the Mac staples you expect: **Icons** (`⌘1`), **List** (`⌘2`), **Group by Kind** (`⌘3`), and **Group by Date** (`⌘4`) views, tabs (`⌘T`) and windows (`⌘N`), Quick Look (`Space` or `⌘Y`), Spotlight search by name or contents (`⌘F`), Finder tags, native Get Info (`⌘I`) and the inline **Info** inspector (`⌥⌘I`), and a native Liquid Glass toolbar on supported macOS releases.

---

## Benchmarks

**Tested on CrimsonPath v0.1.3** (Apple M4 Pro, `arm64`, macOS 27.2). All numbers are real measurements from the built `.app` bundle—results will vary by Mac and disk contents.

### Footprint & launch

Measured on the same 460-item benchmark folder (`1360×860` windows, no `--qa-port`, 10 s settle) using `footprint -p <pid> -f bytes --noCategories`. Finder's totals cover the whole Finder process (which also hosts your desktop and any open Finder windows).

| Metric | CrimsonPath | macOS Finder | Notes |
| --- | ---: | ---: | --- |
| **Executable size (stripped `--release`)** | **12.8 MiB** (13,374,288 B) | System | `build/CrimsonPath.app/Contents/MacOS/CrimsonPath` |
| **App bundle size (`.app`)** | **14.2 MiB** (14,544 KiB) | System | Includes `AppIcon.icns`, `Info.plist`, and notices |
| **RAM, 1 window (settled)** | **70.8 MiB** List · **84.5 MiB** Icon (`0.0%` idle CPU) | **367.5 MiB** List · **384.2 MiB** Icon | Peak `205.0–219.8 MiB` vs Finder `396.2–425.3 MiB` |
| **RAM, 4 windows (settled)** | **207.7 MiB** List · **215.8 MiB** Icon | **426.0 MiB** List · **406.8 MiB** Icon | Peak `403.3–411.0 MiB` vs Finder `407.0–433.4 MiB` |
| **Cold launch to first window** | **585 ms** median (`547–658 ms`) | Persistent daemon | 6 launches, timed to first on-screen window (`instance.sock` ready in `102 ms`) |

### Search speed

Wall time from starting a **This Mac** search to the final result, median of 3 warm runs through `CrimsonPath.app`. CrimsonPath caps results at the first 500 matches, while `mdfind` and `find` enumerate every match.

| Query (This Mac) | Hits | CrimsonPath | `mdfind -name` | `find ~ -iname` |
| --- | ---: | ---: | ---: | ---: |
| Full name of a test file 8 folders deep | 1 | **66 ms** | 44 ms | not found in 60 s |
| 25-character prefix shared by 20 files | 20 | **50 ms** | 38 ms | not found in 60 s |
| `readme` (broad) | 500 shown | **68 ms** (first rows at `34 ms`) | 135 ms (8,220 hits) | over 60 s |

Inside a single small folder (`~250` entries), walking the directory directly with `find` wins at **6 ms**, compared to **26 ms** for CrimsonPath's Spotlight engine and **37 ms** for `mdfind -onlyin`.

### Search memory

Physical memory footprint around a 500-result `readme` search (`footprint`, sampled every 20 ms for peaks).

| Phase | CrimsonPath | macOS Finder |
| --- | ---: | ---: |
| **Settled, before searching** | **65.1 MiB** | **364.3 MiB** |
| **Peak during search** | **240.6 MiB** (brief spike) | **385.4 MiB** (`+21.1 MiB`) |
| **Showing 500 results (settled)** | **105.9 MiB** | **381.7 MiB** |
| **After 11 more searches** | **112.2 MiB** (peak `246.9 MiB`) | — |
| **After closing search** | **98.2 MiB** | — |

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
