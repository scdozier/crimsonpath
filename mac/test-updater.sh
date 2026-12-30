#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="$(mktemp -d "${TMPDIR:-/tmp}/crimsonpath-updater-test.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
flags=(-arch arm64 -mmacosx-version-min=15.0 -fobjc-arc -Wall -Wextra -Werror -framework AppKit -framework Security)

xcrun clang "${flags[@]}" "$root/apps/crimsonpath/csrc/cp_update_helper.m" -o "$dir/CrimsonPathUpdater"
xcrun clang "${flags[@]}" "$root/mac/updater-tests.m" -o "$dir/updater-tests"
app="$dir/CrimsonPath.app"
mkdir -p "$app/Contents/MacOS"
cp "$root/mac/Info.plist" "$app/Contents/Info.plist"
cp "$dir/CrimsonPathUpdater" "$app/Contents/MacOS/CrimsonPath"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/ditto "$app" "$dir/Wrong.app"
/usr/bin/plutil -replace CFBundleIdentifier -string com.example.wrong "$dir/Wrong.app/Contents/Info.plist"
"$dir/updater-tests" "$dir"

# The production helper must refuse an otherwise well-formed, ad-hoc replacement.
rm "$app/marker"
/usr/bin/codesign --verify --deep --strict "$app"
stage="$(mktemp -d "$dir/.crimsonpath-update.XXXXXXXX")"
/usr/bin/ditto "$app" "$stage/CrimsonPath.app"
/usr/bin/plutil -replace CFBundleShortVersionString -string 9.9.9 "$stage/CrimsonPath.app/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$stage/CrimsonPath.app"
(sleep 0.1) &
parent=$!
wait "$parent"
rc=0
"$dir/CrimsonPathUpdater" "$parent" "$stage/CrimsonPath.app" "$app" "" "$dir/instance.sock" || rc=$?
test "$rc" -eq 1
/usr/bin/codesign --verify --deep --strict "$app"
expected_ver="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$root/mac/Info.plist")"
test -n "$expected_ver" && test "$expected_ver" != "9.9.9"
/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist" | grep -qxF "$expected_ver"
