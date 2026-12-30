# Security Policy

## Supported Versions

CrimsonPath is pre-1.0. Security fixes target the `main` branch and the latest published release.

## Reporting a Vulnerability

If you discover a security issue in CrimsonPath (symlink traversal, unsafe file save or Trash handling, command injection, credential handling, or unbounded parsing), please report it privately via [GitHub's private vulnerability reporting form](https://github.com/scdozier/crimsonpath/security/advisories/new) rather than opening a public issue.

Include the CrimsonPath version or commit SHA, your macOS version, and minimal reproduction steps.

## Security Boundaries

- **No stored network passwords.** Connect to Server (`⌘K`) and Network shares delegate authentication and mounting directly to Apple's `NetFS` framework and the macOS Keychain. CrimsonPath never stores SMB/AFP/VNC passwords in its SQLite store or logs.
- **Symlink-safe file operations & atomic editor saves.**
  - Editor saves ([`apps/crimsonpath/safe_save.blood`](apps/crimsonpath/safe_save.blood), [`apps/crimsonpath/csrc/cp_safesave.m`](apps/crimsonpath/csrc/cp_safesave.m)) open existing targets with `OpenHow.ReadWriteNoFollow` (refusing symlinks and non-regular files), verify live disk file identity (`FileId`) and exact byte contents before staging and before publishing, write to a private (`0600`) sibling temporary file, preserve macOS extended attributes (`_kMDItemUserTags`, `where_froms`, ACLs) via `fcopyfile(3)` and POSIX `0777` mode bits, `fsync` file data (`.Stable`), atomically swap via `rename`, and clean up temporary files on any failure (`errdefer`).
  - Note on POSIX atomic-save limits: neither macOS nor POSIX offers a single compare-and-rename syscall, so a concurrent external write landing in the microsecond window between the pre-publish check and `rename` can still be overwritten.
  - Trash, cleanup, stale `node_modules`, and cloud metadata scanners use `lstat`, `O_NOFOLLOW`, and `XATTR_NOFOLLOW` so symlinks are never traversed into external directories and iCloud dataless files (`SF_DATALESS`) are never silently downloaded.
- **No shell injection in external tool execution.** External actions (`open_in_editor`, `docker_clean`, package inspection) invoke fixed allowlisted executables and argv arrays directly via `exec`/process APIs without passing user paths through a shell (`sh -c`).
- **Bounded, read-only local agent scanning.** The AI Agents dashboard (`crates/tools/agents.blood`) performs read-only, size-bounded local inspection of known CLI/editor log directories and SQLite databases without modifying agent data or transmitting anything over the network.
- **QA interface is opt-in.** `--qa-port` listens on loopback and accepts unauthenticated local clients. It is intended only for disposable test profiles and fixtures on trusted machines. A separate profile does not restrict filesystem access.
- **Zero telemetry and zero JavaScript runtime.** CrimsonPath collects no analytics, runs no webviews or Electron processes, and executes no extension scripts.

## Signing Status & Verifying Downloads

- **Source builds and preview DMGs** are **ad-hoc signed** (`codesign --sign -`) and **not notarized**. Preview DMGs are named `CrimsonPath-<version>-macos-arm64-unsigned.dmg`. Verify the checksum before opening the DMG. If Gatekeeper blocks the app after you try to open it and you trust the verified download, use **System Settings → Privacy & Security → Open Anyway** for this app only.
- **Developer ID signed & notarized releases** (see [`mac/SIGNING.md`](mac/SIGNING.md)) are named `CrimsonPath-<version>-macos-arm64.dmg` (without `-unsigned`) and carry stapled Apple notarization tickets.

### In-app updates

**Check for Updates…** contacts the public GitHub Releases API. Automatic checks are opt-in and run at most once every 24 hours. Neither headless smoke tests nor QA sessions make update requests. The updater does not send profile data to GitHub.

In-app installation requires a writable Developer ID-signed app. It checks the signed DMG's SHA-256 against GitHub's asset digest or the same release's `SHA256SUMS.txt`, verifies the DMG's Developer ID before mounting it read-only, and checks the enclosed app's signing team, identity, version, architecture, and Gatekeeper assessment. It does not elevate privileges. Download and restart each require consent; normal quit does not install the update.

Unsigned or ad-hoc builds can check for releases but cannot install them. To enable in-app installs, manually replace your build with a verified Developer ID-signed release once.

### Verifying SHA-256 Checksums

Download `SHA256SUMS.txt` from the same release as the DMG, then run:

```bash
shasum -a 256 -c SHA256SUMS.txt
```

To verify the app bundle signature and dynamic-library self-containment locally:

```bash
codesign --verify --deep --strict --verbose=2 /Applications/CrimsonPath.app
bash mac/audit-dylibs.sh /Applications/CrimsonPath.app
```
