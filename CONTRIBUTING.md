# Contributing to CrimsonPath

Thank you for your interest in contributing to CrimsonPath.

## Licensing (Inbound = Outbound)

Original contributions to CrimsonPath are licensed under the **MIT License** ([`LICENSE`](LICENSE)).

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in this repository shall be licensed under the **MIT License**, without any additional terms or conditions.

## Prerequisites

- Apple silicon Mac (`arm64`) running macOS 15 or newer (macOS 26+ recommended for Liquid Glass toolbar testing).
- Xcode Command Line Tools (`xcode-select --install`).
- Pinned **Blood `0.0.26`** compiler (`blood --version` -> `blood 0.0.26 ...`). Do **not** vendor `std/` or `pkg/` into this repository; dependencies are pinned in [`workspace.blood`](workspace.blood) and [`package.lock`](package.lock).
- Node.js (for running [`docs/check-links.mjs`](docs/check-links.mjs)) and Python 3 (for `qa/run_qa.py`).

## Development Workflow

```bash
# Type-check and run the full workspace test suite
blood check && blood test

# Run targeted tests
blood test apps/crimsonpath -k "safe_save"

# Build CrimsonPath.app (stripped + ad-hoc signed)
./bin/app

# Verify dylib self-containment and bundle signature
bash mac/audit-dylibs.sh build/CrimsonPath.app
codesign --verify --deep --strict build/CrimsonPath.app

# Verify shell script syntax and documentation links
for script in bin/app bin/qa-agent mac/*.sh; do
  bash -n "$script" || exit 1
done
node docs/check-links.mjs
```

## Testing & Safety Rules

- **Never touch `$HOME` or real user files in tests.** All write tests must use isolated temporary directories (`std.r#test.TempDir.with_prefix("cp2test-...")`) or `qa/artifacts/data/` with `cp2test-`-prefixed filenames.
- **Always isolate profile state when launching dev/QA builds:** pass `--profile-dir <path>/qa/artifacts/prof` so local databases and sessions never collide with a real installation.
- **Never touch real Finder tags, iCloud Drive (`~/Library/Mobile Documents`), live Docker containers, or macOS default apps in automated tests.**
- **Keep idle CPU at zero:** do not add polling timers; use event-driven pipes or Blood channels to wake the UI loop.
- **Never resize an open window's `CAMetalLayer`** (causes blank Metal surfaces on macOS).
- **Keep caches bounded** and verify memory impact with `footprint -p <pid> -f bytes --noCategories` (without `--qa-port`) for features that load images, thumbnails, or large trees.

## Automated QA Suite

Run interactive QA in a logged-in macOS session. The runner creates a temporary home, test files, and profile; keep its reports and screenshots out of commits. The app's optional `--qa-port` is a local test control interface, not a supported automation API. Only enable it with disposable data on a trusted test machine: it does not authenticate local clients, and a test profile is not a filesystem sandbox.

```bash
python3 qa/run_qa.py --app build/CrimsonPath.app --out-dir qa/artifacts/dev/shots
```

## Code of Conduct & Security

- Participation is governed by our [Code of Conduct](CODE_OF_CONDUCT.md).
- Report security issues privately following [`SECURITY.md`](SECURITY.md).
