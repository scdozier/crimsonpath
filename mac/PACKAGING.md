# Packaging CrimsonPath for macOS (Apple Silicon)

This directory contains the canonical macOS bundle metadata and packaging scripts for
**CrimsonPath** (`arm64`, macOS 15+ with macOS 26/27 Liquid Glass toolbar support).

## Files in `mac/`

| File | Purpose |
| --- | --- |
| [`Info.plist`](Info.plist) | Canonical `CrimsonPath.app/Contents/Info.plist` template used by [`../bin/app`](../bin/app) and [`build-dmg.sh`](build-dmg.sh). |
| [`audit-dylibs.sh`](audit-dylibs.sh) | Scans every Mach-O inside `CrimsonPath.app` via `otool -L`/`otool -l` and fails on any non-system, Homebrew, `/usr/local`, `/Users/...`, or unresolved `@rpath` dependency. |
| [`setup.sh`](setup.sh) | Source-only local builder/installer: checks Apple silicon + Xcode CLT, locates or downloads & SHA-256-verifies Blood `0.0.26`, builds `CrimsonPath.app`, verifies signature + dylib self-containment, and installs to `/Applications` (or `~/Applications`). |
| [`build-dmg.sh`](build-dmg.sh) | Drag-to-Applications `.dmg` builder producing `CrimsonPath-<version>-macos-arm64[-unsigned].dmg`, `SHA256SUMS.txt`, and `build-info.txt`. |
| [`SIGNING.md`](SIGNING.md) | Signing and notarization trust model, required secrets, and manual release workflow guide. |

## Bundle contract

Both build paths include the project license and upstream notices under `CrimsonPath.app/Contents/Resources/`.

| Key | Value | Notes |
| --- | --- | --- |
| `CFBundleExecutable` | `CrimsonPath` | Native Blood `0.0.26` binary built from `apps/crimsonpath` (`crimsonpath.main`). |
| `CFBundleIdentifier` | `com.scdozier.crimsonpath` | Stable bundle ID for Launch Services, preferences, and Local Network permission. |
| `CFBundleShortVersionString` | `0.1.3` | Marketing version; also embedded into DMG filename. |
| `CFBundleVersion` | `1` | Numeric build number (`CRIMSONPATH_BUILD_NUMBER` overrides per build). |
| `LSMinimumSystemVersion` | `15.0` | Targets macOS 15+ on Apple silicon (`arm64`); automatically enables Liquid Glass `NSGlassEffectView` / unified toolbar capsules on macOS 26/27. |
| `NSHighResolutionCapable` | `true` | Retina Metal rendering. |
| `NSSupportsAutomaticGraphicsSwitching` | `true` | Power-efficient GPU switching. |
| `NSLocalNetworkUsageDescription` | Declared | Required by macOS for Bonjour discovery in the Network view. |
| `NSBonjourServices` | `_smb._tcp`, `_afpovertcp._tcp`, `_rfb._tcp` | Read-only local network discovery; mounting delegates to Apple NetFS. |

## Requirements

- Apple silicon Mac (`arm64`, native shell — not Rosetta) running macOS 15 or newer.
- Xcode Command Line Tools (`xcode-select --install`): `clang`, `strip`, `otool`, `lipo`, `plutil`, `codesign`, `hdiutil`.
- Blood `0.0.26` (`blood --version` starts with `blood 0.0.26 `).

## Local build & verification

```bash
# 1. Build CrimsonPath.app into build/CrimsonPath.app (stripped + ad-hoc signed)
./bin/app

# 2. Audit dynamic-library self-containment (system frameworks & /usr/lib only)
bash mac/audit-dylibs.sh build/CrimsonPath.app

# 3. Verify bundle signature
codesign --verify --deep --strict build/CrimsonPath.app
```

## Building a DMG

### Ad-hoc preview DMG (default, unsigned)

```bash
bash mac/build-dmg.sh
```

Writes:
- `dist/macos-arm64/unsigned/CrimsonPath-<version>-macos-arm64-unsigned.dmg`
- `dist/macos-arm64/unsigned/SHA256SUMS.txt`
- `dist/macos-arm64/unsigned/build-info.txt`

### Developer ID signed & notarized DMG (public release)

```bash
CRIMSONPATH_SIGN_APP="Developer ID Application: <Name> (<TeamID>)" \
CRIMSONPATH_NOTARY_PROFILE="<keychain-profile>" \
bash mac/build-dmg.sh
```

Writes:
- `dist/macos-arm64/CrimsonPath-<version>-macos-arm64.dmg`
- `dist/macos-arm64/SHA256SUMS.txt`
- `dist/macos-arm64/build-info.txt`

See [`SIGNING.md`](SIGNING.md) for CI keychain setup and post-build verification commands.
