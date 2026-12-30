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
  <img src="assets/screenshot-browser.png" alt="CrimsonPath Light Mode — List view with Liquid Glass toolbar, Finder tags, Git status badge, and Info inspector" width="100%" />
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

Directly observed measurements on Apple silicon (`arm64`) running the same 460-item benchmark directory (`1360x860` windows, no `--qa-port`) via `qa/memory_bench.py`, `footprint -p <pid> -f bytes --noCategories`, and macOS CoreGraphics window timing:

| Metric (macOS Apple silicon `arm64`) | CrimsonPath | macOS Finder | Notes |
| --- | ---: | ---: | --- |
| **Executable size (stripped `--release`)** | **12.5 MiB** (13,088,128 B) | System | `build/CrimsonPath.app/Contents/MacOS/CrimsonPath` |
| **App bundle size (`.app`)** | **13.8 MiB** (14,160 KiB) | System | Includes `AppIcon.icns`, `Info.plist`, and notices |
| **Idle RAM (1 window, settled)** | **74.8 MiB** List · **86.1 MiB** Icon (0.0% idle CPU) | **265.4 MiB** List · **260.6 MiB** Icon (+6.2 MiB window delta) | Peak 208.1–219.5 MiB vs Finder 265.6–280.6 MiB |
| **Multi-window RAM (4 windows, settled)** | **170.8 MiB** List · **219.0 MiB** Icon | **298.2 MiB** List · **275.9 MiB** Icon (+20.0–38.7 MiB delta) | Measured at 15 s settle (List) / 10 s settle (Icon) |
| **Cold launch to first window** | **617 ms** median (541–650 ms) | Persistent daemon | Measured across 5 launches without `--qa-port` (`instance.sock` ready in 165 ms) |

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
