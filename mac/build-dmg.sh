#!/bin/bash
# build-dmg.sh - build CrimsonPath.app and a drag-to-Applications DMG for Apple silicon.
#
# Two release kinds, chosen strictly from the environment (never guessed):
#   - No signing variables set -> internal ad-hoc build. CrimsonPath.app is signed ad-hoc,
#     the DMG is NOT notarized, and output goes to:
#       dist/macos-arm64/unsigned/CrimsonPath-<version>-macos-arm64-unsigned.dmg
#   - CRIMSONPATH_SIGN_APP + CRIMSONPATH_NOTARY_PROFILE both set -> public signed release:
#     Developer ID hardened-runtime signature, notarized & stapled app and DMG, output goes to:
#       dist/macos-arm64/CrimsonPath-<version>-macos-arm64.dmg
#   - Anything in between stops with an error.
#
# Environment overrides:
#   BLOOD                                Blood executable (default: blood on PATH)
#   CRIMSONPATH_EXPECTED_BLOOD_VERSION   Pinned Blood version (default: 0.0.26)
#   CRIMSONPATH_BUILD_NUMBER             CFBundleVersion override (default: mac/Info.plist)
#   CRIMSONPATH_DIST_ROOT                Artifact root (default: <repo>/dist)
#   CRIMSONPATH_SIGN_APP                 Developer ID Application identity or SHA-1 (public only)
#   CRIMSONPATH_NOTARY_PROFILE           notarytool keychain profile (public only)
#
# Written for /bin/bash 3.2 (macOS): no bash 4-only syntax.

set -euo pipefail

SCRIPT_NAME="build-dmg"
die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
note() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
step() { printf '\n==> %s\n' "$*"; }

usage() {
    cat <<'EOF'
Usage: bash mac/build-dmg.sh [--help]

Build CrimsonPath.app and a drag-to-Applications DMG on an Apple silicon Mac (macOS 15+).

Without signing variables, the app is ad-hoc signed and the DMG is an unnotarized build at:
  dist/macos-arm64/unsigned/CrimsonPath-<version>-macos-arm64-unsigned.dmg

With BOTH CRIMSONPATH_SIGN_APP and CRIMSONPATH_NOTARY_PROFILE set, the app and DMG are
Developer ID signed, notarized and stapled, and written to:
  dist/macos-arm64/CrimsonPath-<version>-macos-arm64.dmg

Environment overrides:
  BLOOD                                Blood executable (default: blood)
  CRIMSONPATH_EXPECTED_BLOOD_VERSION   Pinned Blood version (default: 0.0.26)
  CRIMSONPATH_BUILD_NUMBER             CFBundleVersion (default: mac/Info.plist)
  CRIMSONPATH_DIST_ROOT                Artifact root (default: <repo>/dist)
  CRIMSONPATH_SIGN_APP                 Developer ID Application identity (public only)
  CRIMSONPATH_NOTARY_PROFILE           notarytool keychain profile (public only)

Never publishes anything and never modifies tracked files.
EOF
}

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    "")
        ;;
    *)
        die "unknown argument '$1' (try: bash mac/build-dmg.sh --help)"
        ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MAC_DIR="$REPO_ROOT/mac"
cd "$REPO_ROOT"

# ---------------------------------------------------------------------------
# 1. Host, tool, compiler, and version guards
# ---------------------------------------------------------------------------
step "Checking host and prerequisites"

[ "$(uname -s)" = "Darwin" ] || die "run this on macOS (found '$(uname -s)')"
[ "$(uname -m)" = "arm64" ] || die "run in a native Apple silicon shell (found '$(uname -m)')"
[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ] || die "this is not an Apple silicon Mac"
[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "0" ] || die "this shell is running under Rosetta; open a native arm64 Terminal"

MISSING_TOOLS=""
for tool in awk sed grep tr wc head find cmp file ditto install lipo otool plutil codesign hdiutil clang xcrun xcode-select sw_vers sysctl date shasum du readlink sync; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        MISSING_TOOLS="$MISSING_TOOLS $tool"
    fi
done
[ -z "$MISSING_TOOLS" ] || die "missing required tool(s):$MISSING_TOOLS. Install Xcode Command Line Tools (xcode-select --install)."
xcode-select -p >/dev/null 2>&1 || die "no active developer directory; run xcode-select --install"
[ -x /usr/libexec/PlistBuddy ] || die "missing /usr/libexec/PlistBuddy"

MACOS_VERSION="$(sw_vers -productVersion)"
MACOS_MAJOR="${MACOS_VERSION%%.*}"
case "$MACOS_MAJOR" in
    ''|*[!0-9]*) die "could not parse macOS version '$MACOS_VERSION'" ;;
esac
[ "$MACOS_MAJOR" -ge 15 ] || die "macOS 15 or newer is required (found $MACOS_VERSION)"

SIGN_APP="${CRIMSONPATH_SIGN_APP:-}"
NOTARY_PROFILE="${CRIMSONPATH_NOTARY_PROFILE:-}"
if [ -n "$SIGN_APP" ] && [ -n "$NOTARY_PROFILE" ]; then
    RELEASE_KIND="public"
elif [ -z "$SIGN_APP" ] && [ -z "$NOTARY_PROFILE" ]; then
    RELEASE_KIND="internal"
else
    die "incomplete signing configuration: set BOTH CRIMSONPATH_SIGN_APP and CRIMSONPATH_NOTARY_PROFILE for a signed, notarized release, or set neither for an ad-hoc unsigned build."
fi

if [ "$RELEASE_KIND" = "public" ]; then
    for tool in security spctl; do
        command -v "$tool" >/dev/null 2>&1 || die "missing required tool '$tool' for a signed release"
    done
    xcrun --find notarytool >/dev/null 2>&1 || die "xcrun notarytool was not found"
    xcrun --find stapler >/dev/null 2>&1 || die "xcrun stapler was not found"
    if ! security find-identity -v -p codesigning 2>/dev/null | grep -iF -- "$SIGN_APP" >/dev/null; then
        die "signing identity '$SIGN_APP' was not found in the keychain"
    fi
fi

BLOOD="${BLOOD:-blood}"
EXPECTED_BLOOD_VERSION="${CRIMSONPATH_EXPECTED_BLOOD_VERSION:-0.0.26}"
if ! command -v "$BLOOD" >/dev/null 2>&1; then
    die "Blood compiler '$BLOOD' was not found on PATH. Install Blood $EXPECTED_BLOOD_VERSION or set BLOOD=/path/to/blood."
fi
BLOOD_PATH="$(command -v "$BLOOD")"
[ -f "$BLOOD_PATH" ] && [ -x "$BLOOD_PATH" ] || die "'$BLOOD' resolves to '$BLOOD_PATH', which is not executable"
BLOOD_VERSION_LINE="$("$BLOOD" --version 2>/dev/null | awk 'NR == 1 { print; exit }' || true)"
ACTUAL_BLOOD_VERSION="$(printf '%s\n' "$BLOOD_VERSION_LINE" | awk '{ print $2 }')"
[ -n "$ACTUAL_BLOOD_VERSION" ] || die "could not read version from '$BLOOD --version'"
if [ "$ACTUAL_BLOOD_VERSION" != "$EXPECTED_BLOOD_VERSION" ]; then
    die "Blood is $ACTUAL_BLOOD_VERSION ($BLOOD_PATH), expected pinned $EXPECTED_BLOOD_VERSION"
fi

[ -f "$MAC_DIR/Info.plist" ] || die "missing mac/Info.plist"
[ -f "$REPO_ROOT/assets/AppIcon.icns" ] || die "missing assets/AppIcon.icns"
[ -x "$MAC_DIR/audit-dylibs.sh" ] || [ -f "$MAC_DIR/audit-dylibs.sh" ] || die "missing mac/audit-dylibs.sh"

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MAC_DIR/Info.plist")"
[ -n "$APP_VERSION" ] || die "could not read CFBundleShortVersionString from mac/Info.plist"
case "$APP_VERSION" in
    *[!0-9A-Za-z._+-]*) die "version '$APP_VERSION' contains unsafe characters" ;;
esac
BUILD_NUMBER="${CRIMSONPATH_BUILD_NUMBER:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$MAC_DIR/Info.plist")}"
case "$BUILD_NUMBER" in
    ''|*[!0-9.]*) die "CRIMSONPATH_BUILD_NUMBER must be numeric (got '$BUILD_NUMBER')" ;;
esac
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MAC_DIR/Info.plist")"
[ -n "$BUNDLE_ID" ] || die "missing CFBundleIdentifier in mac/Info.plist"

DMG_VOLUME_NAME="CrimsonPath $APP_VERSION"

DIST_ROOT="${CRIMSONPATH_DIST_ROOT:-$REPO_ROOT/dist}"
case "$DIST_ROOT" in
    /*) ;;
    *) DIST_ROOT="$REPO_ROOT/$DIST_ROOT" ;;
esac
if [ "$RELEASE_KIND" = "public" ]; then
    ARTIFACT_DIR="$DIST_ROOT/macos-arm64"
    DMG_NAME="CrimsonPath-${APP_VERSION}-macos-arm64.dmg"
else
    ARTIFACT_DIR="$DIST_ROOT/macos-arm64/unsigned"
    DMG_NAME="CrimsonPath-${APP_VERSION}-macos-arm64-unsigned.dmg"
fi

mkdir -p "$ARTIFACT_DIR" "$REPO_ROOT/build"
ARTIFACT_DIR="$(cd "$ARTIFACT_DIR" && pwd -P)"
DMG="$ARTIFACT_DIR/$DMG_NAME"

STAGE="$(mktemp -d "$REPO_ROOT/build/dmg-stage.XXXXXXXX")"
APP="$STAGE/CrimsonPath.app"
BIN="$STAGE/crimsonpath"
MOUNTED_DIR=""
cleanup() {
    if [ -n "$MOUNTED_DIR" ]; then
        hdiutil detach "$MOUNTED_DIR" >/dev/null 2>&1 || hdiutil detach -force "$MOUNTED_DIR" >/dev/null 2>&1 || true
        MOUNTED_DIR=""
    fi
    rm -rf "$STAGE"
}
trap cleanup EXIT HUP INT TERM

note "Repo:          $REPO_ROOT"
note "Version:       $APP_VERSION (build $BUILD_NUMBER, $BUNDLE_ID)"
note "Release kind:  $RELEASE_KIND"
note "Blood:         $BLOOD_PATH ($ACTUAL_BLOOD_VERSION)"
note "Artifact:      $DMG"

# ---------------------------------------------------------------------------
# 2. Build the native Apple silicon executable
# ---------------------------------------------------------------------------
step "Building CrimsonPath release binary with Blood $ACTUAL_BLOOD_VERSION"
"$BLOOD" build --release apps/crimsonpath -o "$BIN" || die "blood build failed"
[ -s "$BIN" ] || die "built binary '$BIN' is missing or empty"
chmod 0755 "$BIN"
if command -v strip >/dev/null 2>&1; then
    strip -x "$BIN" || note "warning: strip -x did not complete; keeping unstripped binary"
fi

BIN_ARCHS="$(lipo -archs "$BIN" | tr -d '\n')" || die "lipo -archs failed"
[ "$BIN_ARCHS" = "arm64" ] || die "expected single-slice arm64 executable, got '$BIN_ARCHS'"
note "Built arm64 executable: $(wc -c < "$BIN" | tr -d '[:space:]') bytes"

# ---------------------------------------------------------------------------
# 3. Assemble CrimsonPath.app & audit dylib self-containment
# ---------------------------------------------------------------------------
step "Assembling CrimsonPath.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
install -m 0755 "$BIN" "$APP/Contents/MacOS/CrimsonPath"
HELPER="$APP/Contents/Helpers/CrimsonPathUpdater"
clang -arch arm64 -mmacosx-version-min=15.0 -fobjc-arc -framework AppKit -framework Security \
    "$REPO_ROOT/apps/crimsonpath/csrc/cp_update_helper.m" -o "$HELPER" || die "updater helper build failed"
cp "$MAC_DIR/Info.plist" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$APP_VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null || die "Info.plist failed plutil -lint"

cp -f "$REPO_ROOT/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$REPO_ROOT/LICENSE" "$REPO_ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/"
cp -R "$REPO_ROOT/licenses" "$APP/Contents/Resources/licenses"

step "Auditing dynamic-library self-containment"
bash "$MAC_DIR/audit-dylibs.sh" "$APP" || die "dylib self-containment audit failed"

# ---------------------------------------------------------------------------
# 4. Sign (and for public releases, notarize + staple) CrimsonPath.app
# ---------------------------------------------------------------------------
step "Signing CrimsonPath.app ($RELEASE_KIND)"
if [ "$RELEASE_KIND" = "public" ]; then
    while IFS= read -r -d '' f; do
        if [ "$f" = "$APP/Contents/MacOS/CrimsonPath" ]; then
            continue
        fi
        if file -b "$f" | grep 'Mach-O' >/dev/null; then
            codesign --force --options runtime --timestamp --sign "$SIGN_APP" "$f" || die "codesign failed for '$f'"
        fi
    done < <(find "$APP/Contents" -type f -print0)

    codesign --force --options runtime --timestamp \
        --sign "$SIGN_APP" \
        --identifier "$BUNDLE_ID" \
        "$APP" || die "codesign failed for '$APP'"
    codesign --verify --deep --strict --verbose=2 "$APP" || die "codesign --verify failed for '$APP'"

    APP_ZIP="$STAGE/CrimsonPath-${APP_VERSION}-macos-arm64-app.zip"
    ditto -c -k --keepParent "$APP" "$APP_ZIP" || die "ditto failed to archive CrimsonPath.app for notarization"
    step "Notarizing CrimsonPath.app (profile: $NOTARY_PROFILE)"
    xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait || die "notarytool failed for CrimsonPath.app"
    xcrun stapler staple "$APP" || die "stapler failed for CrimsonPath.app"
    xcrun stapler validate "$APP" || die "stapler validate failed for CrimsonPath.app"
    codesign --verify --deep --strict --verbose=2 "$APP" || die "post-staple codesign --verify failed"
else
    codesign --force --sign - "$HELPER" || die "ad-hoc helper codesign failed"
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP" || die "ad-hoc codesign failed"
    codesign --verify --deep --strict --verbose=2 "$APP" || die "ad-hoc codesign --verify failed"
fi

# ---------------------------------------------------------------------------
# 5. Build, sign (if public), and verify drag-to-Applications DMG
# ---------------------------------------------------------------------------
step "Creating $DMG_NAME (drag-to-Applications)"
DMG_ROOT="$STAGE/dmg-root"
DMG_RW="$STAGE/dmg-rw.dmg"
BUILD_MNT="$STAGE/dmg-build-mount"
VERIFY_MNT="$STAGE/dmg-verify-mount"
mkdir -p "$DMG_ROOT" "$BUILD_MNT" "$VERIFY_MNT"

ditto "$APP" "$DMG_ROOT/CrimsonPath.app" || die "ditto failed into DMG staging folder"
ln -s /Applications "$DMG_ROOT/Applications" || die "failed to create /Applications symlink"

hdiutil create -volname "$DMG_VOLUME_NAME" -srcfolder "$DMG_ROOT" \
    -ov -format UDRW -fs APFS "$DMG_RW" >/dev/null || die "hdiutil create (UDRW) failed"
SIZED_MB=$(( $(du -sm "$DMG_ROOT" | awk '{ print $1 }') + 24 ))
hdiutil resize -size "${SIZED_MB}m" "$DMG_RW" >/dev/null || die "hdiutil resize failed"

hdiutil attach "$DMG_RW" -readwrite -noverify -noautoopen -nobrowse -mountpoint "$BUILD_MNT" >/dev/null \
    || die "failed to mount read-write DMG"
MOUNTED_DIR="$BUILD_MNT"
cp "$APP/Contents/Resources/AppIcon.icns" "$MOUNTED_DIR/.VolumeIcon.icns" || true
if command -v SetFile >/dev/null 2>&1; then
    SetFile -c icnC "$MOUNTED_DIR/.VolumeIcon.icns" >/dev/null 2>&1 || true
    SetFile -a V "$MOUNTED_DIR/.VolumeIcon.icns" >/dev/null 2>&1 || true
    SetFile -a C "$MOUNTED_DIR" >/dev/null 2>&1 || true
fi
rm -rf "$MOUNTED_DIR/.Trashes" 2>/dev/null || true
sync
TRIES=0
while ! hdiutil detach "$MOUNTED_DIR" >/dev/null 2>&1; do
    TRIES=$((TRIES + 1))
    if [ "$TRIES" -ge 5 ]; then
        hdiutil detach -force "$MOUNTED_DIR" >/dev/null 2>&1 || die "failed to detach read-write DMG"
        break
    fi
    sleep 1
done
MOUNTED_DIR=""

rm -f "$DMG"
hdiutil convert "$DMG_RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null || die "hdiutil convert (UDZO) failed"
rm -f "$DMG_RW"

if [ "$RELEASE_KIND" = "public" ]; then
    step "Signing and notarizing $DMG_NAME"
    codesign --force --timestamp --sign "$SIGN_APP" "$DMG" || die "codesign failed for DMG"
    codesign --verify --verbose=2 "$DMG" || die "codesign --verify failed for DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait || die "notarytool failed for DMG"
    xcrun stapler staple "$DMG" || die "stapler failed for DMG"
    xcrun stapler validate "$DMG" || die "stapler validate failed for DMG"
    spctl -a -t open --context context:primary-signature -vv "$DMG" || die "spctl rejected DMG"
fi

step "Verifying $DMG_NAME"
hdiutil verify "$DMG" >/dev/null || die "hdiutil verify failed"
hdiutil attach "$DMG" -nobrowse -readonly -noautoopen -mountpoint "$VERIFY_MNT" >/dev/null || die "failed to mount DMG for verification"
MOUNTED_DIR="$VERIFY_MNT"
[ -d "$MOUNTED_DIR/CrimsonPath.app" ] || die "DMG is missing CrimsonPath.app"
[ -L "$MOUNTED_DIR/Applications" ] || die "DMG is missing Applications symlink"
[ "$(readlink "$MOUNTED_DIR/Applications")" = "/Applications" ] || die "Applications symlink does not point to /Applications"
codesign --verify --deep --strict --verbose=2 "$MOUNTED_DIR/CrimsonPath.app" || die "signature verification failed inside DMG"
cmp -s "$APP/Contents/MacOS/CrimsonPath" "$MOUNTED_DIR/CrimsonPath.app/Contents/MacOS/CrimsonPath" || die "executable inside DMG differs from staged build"
cmp -s "$APP/Contents/Info.plist" "$MOUNTED_DIR/CrimsonPath.app/Contents/Info.plist" || die "Info.plist inside DMG differs"
if [ "$RELEASE_KIND" = "public" ]; then
    xcrun stapler validate "$MOUNTED_DIR/CrimsonPath.app" || die "stapled ticket missing inside DMG"
fi
hdiutil detach "$MOUNTED_DIR" >/dev/null || die "failed to detach verification mount"
MOUNTED_DIR=""

# ---------------------------------------------------------------------------
# 6. Write SHA256SUMS.txt and build-info.txt
# ---------------------------------------------------------------------------
step "Writing SHA256SUMS.txt and build-info.txt"
DMG_SHA256="$(shasum -a 256 "$DMG" | awk '{ print $1 }')"
DMG_BYTES="$(wc -c < "$DMG" | tr -d '[:space:]')"
SOURCE_COMMIT=unknown
SOURCE_CHANGES=unknown
if [ "$(git rev-parse --show-toplevel 2>/dev/null || true)" = "$REPO_ROOT" ]; then
    SOURCE_COMMIT="$(git rev-parse --verify HEAD 2>/dev/null || printf 'unknown')"
    SOURCE_CHANGES="$(git status --porcelain | wc -l | tr -d '[:space:]')"
fi
BUILT_UTC="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

printf '%s  %s\n' "$DMG_SHA256" "$DMG_NAME" > "$ARTIFACT_DIR/SHA256SUMS.txt"
(cd "$ARTIFACT_DIR" && shasum -a 256 -c SHA256SUMS.txt >/dev/null) || die "SHA256SUMS.txt verification failed"

cat > "$ARTIFACT_DIR/build-info.txt" <<EOF
app=CrimsonPath
version=${APP_VERSION}
build_number=${BUILD_NUMBER}
bundle_id=${BUNDLE_ID}
arch=arm64
release_kind=${RELEASE_KIND}
signing=$([ "$RELEASE_KIND" = "public" ] && printf 'developer-id+notarized' || printf 'ad-hoc')
notarized=$([ "$RELEASE_KIND" = "public" ] && printf 'true' || printf 'false')
blood_version=${ACTUAL_BLOOD_VERSION}
macos_host=${MACOS_VERSION}
source_commit=${SOURCE_COMMIT}
source_changes=${SOURCE_CHANGES}
built_utc=${BUILT_UTC}
artifact=${DMG_NAME}
artifact_bytes=${DMG_BYTES}
artifact_sha256=${DMG_SHA256}
EOF

note "Done: $DMG ($DMG_BYTES bytes)"
note "SHA-256: $DMG_SHA256"
