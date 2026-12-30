#!/bin/bash
# Local, source-only build and install helper for CrimsonPath on Apple silicon macOS.
# Never modifies the user's system Blood toolchain.
#
# Usage:
#   bash mac/setup.sh               # build, verify, and install CrimsonPath.app into /Applications (or ~/Applications)
#   bash mac/setup.sh --build-only  # build and verify build/CrimsonPath.app without installing

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
cd "$REPO_ROOT"

fail() { printf 'CrimsonPath: %s\n' "$*" >&2; exit 1; }

BUILD_ONLY=0
case "${1:-}" in
    "") ;;
    --build-only) BUILD_ONLY=1 ;;
    -h|--help)
        cat <<'EOF'
Usage: bash mac/setup.sh [--build-only]

Builds CrimsonPath.app from source on an Apple silicon Mac (macOS 15+), verifies its
ad-hoc code signature and dynamic-library self-containment, and installs CrimsonPath.app
to /Applications (or ~/Applications if /Applications is not writable) unless --build-only
is passed.
EOF
        exit 0
        ;;
    *) fail "Unknown argument '$1' (try: bash mac/setup.sh --help)" ;;
esac

[ "$(uname -sm)" = "Darwin arm64" ] || fail "Use an Apple silicon Mac in a native arm64 Terminal."
[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "0" ] || fail "This shell is running under Rosetta; open a native arm64 Terminal."
MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
[ "$MACOS_MAJOR" -ge 15 ] || fail "macOS 15 or later is required (found $(sw_vers -productVersion))."
xcrun --find clang >/dev/null 2>&1 || fail "Run xcode-select --install, then retry."

BLOOD_VERSION="0.0.26"
BLOOD_SHA256="d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028"
BLOOD_URL="https://github.com/anomalyco/blood/releases/download/v${BLOOD_VERSION}/blood-${BLOOD_VERSION}-macos-arm64.tar.gz"

DEST="/Applications"
if [ ! -w "$DEST" ]; then
    DEST="$HOME/Applications"
fi
APP_DEST="$DEST/CrimsonPath.app"
CLI_DEST="$HOME/.local/bin/crimsonpath"

if [ "$BUILD_ONLY" = "0" ]; then
    if [ -e "$APP_DEST" ] || [ -L "$APP_DEST" ]; then
        fail "Quit CrimsonPath and move $APP_DEST aside before reinstalling."
    fi
    if [ -e "$CLI_DEST" ] || [ -L "$CLI_DEST" ]; then
        if [ ! -L "$CLI_DEST" ] || [ "$(readlink "$CLI_DEST")" != "$APP_DEST/Contents/MacOS/CrimsonPath" ]; then
            fail "$CLI_DEST already exists. Move it aside first."
        fi
    fi
fi

mkdir -p "$REPO_ROOT/build"
TMP_DIR="$(mktemp -d "$REPO_ROOT/build/setup.XXXXXXXX")"
STAGE_DIR=""
cleanup() {
    rm -rf "$TMP_DIR"
    if [ -n "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

if [ -n "${BLOOD:-}" ]; then
    [ -x "$BLOOD" ] || command -v "$BLOOD" >/dev/null 2>&1 || fail "BLOOD='$BLOOD' is not executable."
    ver_line="$("$BLOOD" --version 2>/dev/null | awk 'NR == 1 { print; exit }' || true)"
    case "$ver_line" in
        "blood ${BLOOD_VERSION} "*) ;;
        *) fail "BLOOD='$BLOOD' reported '${ver_line:-unknown}', expected pinned 'blood ${BLOOD_VERSION} ...'" ;;
    esac
else
    for compiler in \
        "$HOME/.blood/toolchains/v${BLOOD_VERSION}/blood" \
        "$HOME/.blood/bin/blood" \
        "$HOME/.local/blood/blood" \
        "$(command -v blood 2>/dev/null || true)"; do
        if [ -n "$compiler" ] && [ -x "$compiler" ]; then
            ver_line="$("$compiler" --version 2>/dev/null | awk 'NR == 1 { print; exit }' || true)"
            case "$ver_line" in
                "blood ${BLOOD_VERSION} "*)
                    BLOOD="$compiler"
                    break
                    ;;
            esac
        fi
    done
fi

if [ -z "${BLOOD:-}" ]; then
    printf 'Downloading Blood %s for this build (~130 MB)...\n' "$BLOOD_VERSION"
    curl -fsSL --retry 2 "$BLOOD_URL" -o "$TMP_DIR/compiler.tar.gz"
    (
        cd "$TMP_DIR"
        printf '%s  compiler.tar.gz\n' "$BLOOD_SHA256" | shasum -a 256 -c -
    )
    tar -xzf "$TMP_DIR/compiler.tar.gz" -C "$TMP_DIR"
    [ -x "$TMP_DIR/blood" ] || fail "Expected blood executable at archive root."
    BLOOD="$TMP_DIR/blood"
fi

export BLOOD
unset CRIMSONPATH_SIGN_APP CRIMSONPATH_NOTARY_PROFILE

bash "$REPO_ROOT/bin/app"
codesign --verify --deep --strict "$REPO_ROOT/build/CrimsonPath.app"
bash "$REPO_ROOT/mac/audit-dylibs.sh" "$REPO_ROOT/build/CrimsonPath.app"
"$REPO_ROOT/build/CrimsonPath.app/Contents/MacOS/CrimsonPath" --help >/dev/null

if [ "$BUILD_ONLY" = "1" ]; then
    printf 'Built and verified %s/build/CrimsonPath.app\n' "$REPO_ROOT"
    exit 0
fi

mkdir -p "$DEST" "$HOME/.local/bin"
STAGE_DIR="$(mktemp -d "$DEST/.crimsonpath-install.XXXXXXXX")"
ditto "$REPO_ROOT/build/CrimsonPath.app" "$STAGE_DIR/CrimsonPath.app"
codesign --verify --deep --strict "$STAGE_DIR/CrimsonPath.app"
mv -n "$STAGE_DIR/CrimsonPath.app" "$APP_DEST"
[ ! -d "$STAGE_DIR/CrimsonPath.app" ] || fail "Destination changed during installation."

if [ ! -L "$CLI_DEST" ]; then
    ln -s "$APP_DEST/Contents/MacOS/CrimsonPath" "$CLI_DEST"
fi

printf 'Installed %s. Open it in Finder or run: open "%s"\n' "$APP_DEST" "$APP_DEST"
case ":$PATH:" in
    *":$HOME/.local/bin:"*) printf 'Launch from Terminal with: crimsonpath .\n' ;;
    *) printf 'For the crimsonpath command, add to your shell profile: export PATH="$HOME/.local/bin:$PATH"\n' ;;
esac
