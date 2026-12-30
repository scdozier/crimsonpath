#!/bin/bash
# audit-dylibs.sh - verify that a CrimsonPath.app bundle is self-contained for dynamic libraries.
#
# Scans every Mach-O file in the bundle (the main executable and any nested frameworks,
# dylibs, plug-ins or helpers), reads `otool -L` and `otool -l` LC_RPATH, and exits non-zero
# when:
#   * a dependency is outside the macOS system locations
#     (/System/Library/... and /usr/lib/..., which includes /usr/lib/swift/...),
#   * an @rpath dependency cannot be resolved through the referencing Mach-O's LC_RPATH entries,
#   * an @loader_path or @executable_path dependency is missing or escapes the bundle, or
#   * a Mach-O references any other non-system path (Homebrew, /usr/local, /Users, build dirs).
#
# Usage: mac/audit-dylibs.sh [--verbose] [PATH_TO_CrimsonPath.app]
#   PATH_TO_CrimsonPath.app defaults to <repo>/build/CrimsonPath.app
#
# Exit codes: 0 = pass, 1 = dependency problem, 2 = usage/setup error.
# Written for /bin/bash 3.2 (macOS) and requires only the Xcode Command Line Tools (otool, file).

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
DEFAULT_APP="$REPO_ROOT/build/CrimsonPath.app"

usage() {
    cat <<'EOF'
Usage: mac/audit-dylibs.sh [--verbose] [PATH_TO_CrimsonPath.app]

Scans every Mach-O file in a CrimsonPath.app bundle and fails unless every dynamic-library
dependency is a macOS system library (/System/Library/... or /usr/lib/..., including
/usr/lib/swift/...) or a bundled file reached through @rpath, @loader_path or
@executable_path.

Defaults to <repo>/build/CrimsonPath.app.
Exit codes: 0 = pass, 1 = dependency problem, 2 = usage/setup error.
EOF
}

VERBOSE=0
APP=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -v|--verbose)
            VERBOSE=1
            ;;
        -*)
            printf 'audit-dylibs: error: unknown option %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -n "$APP" ]; then
                printf 'audit-dylibs: error: unexpected extra argument %s\n' "$1" >&2
                usage >&2
                exit 2
            fi
            APP="$1"
            ;;
    esac
    shift
done

die_setup() {
    printf 'audit-dylibs: error: %s\n' "$*" >&2
    exit 2
}

find_tool() {
    local name="$1" candidate
    shift
    candidate="$(command -v "$name" 2>/dev/null || true)"
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in "$@"; do
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

OTOOL="${OTOOL:-$(find_tool otool /usr/bin/otool || true)}"
[ -n "$OTOOL" ] || die_setup "otool was not found; install the Xcode Command Line Tools (xcode-select --install)"
FILE_TOOL="${FILE_TOOL:-$(find_tool file /usr/bin/file || true)}"
[ -n "$FILE_TOOL" ] || die_setup "file was not found"
LIPO_TOOL="${LIPO_TOOL:-$(find_tool lipo /usr/bin/lipo || true)}"

[ -n "$APP" ] || APP="$DEFAULT_APP"
[ -e "$APP" ] || die_setup "app bundle not found: $APP (build it with ./bin/app or pass a bundle path)"
[ -d "$APP" ] || die_setup "not an app bundle directory: $APP"
APP_REAL="$(cd -P "$APP" && pwd -P)" || die_setup "cannot resolve app bundle path: $APP"

EXEC_NAME=""
if [ -f "$APP_REAL/Contents/Info.plist" ] && [ -x /usr/libexec/PlistBuddy ]; then
    EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_REAL/Contents/Info.plist" 2>/dev/null || true)"
fi
if [ -d "$APP_REAL/Contents/MacOS" ]; then
    EXEC_DIR="$APP_REAL/Contents/MacOS"
else
    EXEC_DIR="$APP_REAL"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/crimsonpath-dylib-audit.XXXXXX")" || die_setup "could not create a temporary directory"
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM
MACHO_LIST="$TMP_DIR/macho.list"
: > "$MACHO_LIST" || die_setup "could not write to $TMP_DIR"

while IFS= read -r -d '' f; do
    desc="$("$FILE_TOOL" -b -L "$f" 2>/dev/null || true)"
    case "$desc" in
        *Mach-O*|*mach-o*)
            printf '%s\0' "$f" >> "$MACHO_LIST"
            ;;
    esac
done < <(find "$APP_REAL" \( -type f -o -type l \) -print0 2>/dev/null)

resolve_existing() {
    local p="$1" n=0 target dir
    [ -e "$p" ] || return 1
    while [ -L "$p" ]; do
        n=$((n + 1))
        [ "$n" -le 40 ] || return 1
        target="$(readlink "$p" 2>/dev/null)" || return 1
        case "$target" in
            /*) p="$target" ;;
            *) p="$(dirname "$p")/$target" ;;
        esac
    done
    [ -e "$p" ] || return 1
    dir="$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P)" || return 1
    printf '%s/%s\n' "$dir" "$(basename "$p")"
}

inside_bundle() {
    case "$1" in
        "$APP_REAL"/*) return 0 ;;
        *) return 1 ;;
    esac
}

expand_rpath() {
    local entry="$1" loader_dir="$2"
    case "$entry" in
        @executable_path) printf '%s\n' "$EXEC_DIR" ;;
        @executable_path/*) printf '%s/%s\n' "$EXEC_DIR" "${entry#@executable_path/}" ;;
        @loader_path) printf '%s\n' "$loader_dir" ;;
        @loader_path/*) printf '%s/%s\n' "$loader_dir" "${entry#@loader_path/}" ;;
        /*) printf '%s\n' "$entry" ;;
        *) return 1 ;;
    esac
}

classify_ref() {
    local ref="$1" referrer_dir="$2" rpath_dump="$3"
    local suffix rp exp cand resolved tried

    case "$ref" in
        /System/Library/*|/usr/lib/*)
            printf 'OK|system|macOS system path\n'
            return 0
            ;;
        @rpath/*)
            suffix="${ref#@rpath/}"
            if [ -z "$rpath_dump" ]; then
                printf 'FAIL|unresolved @rpath (no LC_RPATH in this Mach-O)|no LC_RPATH entries\n'
                return 0
            fi
            tried=""
            while IFS= read -r rp; do
                [ -n "$rp" ] || continue
                if ! exp="$(expand_rpath "$rp" "$referrer_dir")"; then
                    tried="$tried; $rp (unsupported LC_RPATH entry)"
                    continue
                fi
                cand="${exp%/}/$suffix"
                if resolved="$(resolve_existing "$cand")"; then
                    if inside_bundle "$resolved"; then
                        printf 'OK|bundle|@rpath %s -> %s\n' "$rp" "${resolved#"$APP_REAL"/}"
                        return 0
                    fi
                    tried="$tried; $cand -> outside bundle ($resolved)"
                else
                    tried="$tried; $cand (missing)"
                fi
            done <<EOF_RPATHS
$rpath_dump
EOF_RPATHS
            printf 'FAIL|unresolved @rpath|tried: %s\n' "${tried#; }"
            return 0
            ;;
        @loader_path/*)
            cand="$referrer_dir/${ref#@loader_path/}"
            if resolved="$(resolve_existing "$cand")"; then
                if inside_bundle "$resolved"; then
                    printf 'OK|bundle|@loader_path -> %s\n' "${resolved#"$APP_REAL"/}"
                    return 0
                fi
                printf 'FAIL|@loader_path escapes the bundle|%s -> %s\n' "$ref" "$resolved"
                return 0
            fi
            printf 'FAIL|unresolved @loader_path|%s (missing)\n' "$cand"
            return 0
            ;;
        @executable_path/*)
            cand="$EXEC_DIR/${ref#@executable_path/}"
            if resolved="$(resolve_existing "$cand")"; then
                if inside_bundle "$resolved"; then
                    printf 'OK|bundle|@executable_path -> %s\n' "${resolved#"$APP_REAL"/}"
                    return 0
                fi
                printf 'FAIL|@executable_path escapes the bundle|%s -> %s\n' "$ref" "$resolved"
                return 0
            fi
            printf 'FAIL|unresolved @executable_path|%s (missing)\n' "$cand"
            return 0
            ;;
        @*)
            printf 'FAIL|unsupported dyld reference|%s\n' "$ref"
            return 0
            ;;
        /*)
            printf 'FAIL|non-system absolute path|%s\n' "$ref"
            return 0
            ;;
        *)
            printf 'FAIL|non-system relative path|%s\n' "$ref"
            return 0
            ;;
    esac
}

printf '== CrimsonPath dylib self-containment audit ==\n'
printf 'Bundle:          %s\n' "$APP_REAL"
[ -n "$EXEC_NAME" ] && printf 'Main executable: Contents/MacOS/%s\n' "$EXEC_NAME"
printf 'Executable dir:  %s\n' "${EXEC_DIR#"$APP_REAL"/}"
printf 'Tools:           otool=%s file=%s\n' "$OTOOL" "$FILE_TOOL"

FILES_CHECKED=0
TOTAL_DEPS=0
TOTAL_RPATHS=0
PROBLEMS=0

while IFS= read -r -d '' f; do
    FILES_CHECKED=$((FILES_CHECKED + 1))
    rel="${f#"$APP_REAL"/}"
    desc="$("$FILE_TOOL" -b -L "$f" 2>/dev/null || true)"
    referrer_dir="$(cd -P "$(dirname "$f")" 2>/dev/null && pwd -P || true)"

    archs=""
    if [ -n "$LIPO_TOOL" ]; then
        archs="$("$LIPO_TOOL" -archs "$f" 2>/dev/null || true)"
    fi
    [ -n "$archs" ] || archs="unknown"

    printf '\n[%d] %s\n' "$FILES_CHECKED" "$rel"
    printf '    type:  %s\n' "$desc"
    printf '    archs: %s\n' "$archs"

    for arch in $archs; do
        if [ "$arch" = "unknown" ]; then
            set --
        else
            set -- "-arch" "$arch"
        fi
        arch_label=""
        [ "$arch" = "unknown" ] || arch_label="$arch"

        deps_raw=""
        if ! deps_raw="$("$OTOOL" "$@" -L "$f" 2>&1)"; then
            PROBLEMS=$((PROBLEMS + 1))
            printf '    FAIL  otool -L failed: %s\n' "$(printf '%s' "$deps_raw" | tr '\n' ' ')"
            continue
        fi
        if ! load_raw="$("$OTOOL" "$@" -l "$f" 2>&1)"; then
            PROBLEMS=$((PROBLEMS + 1))
            printf '    FAIL  otool -l failed: %s\n' "$(printf '%s' "$load_raw" | tr '\n' ' ')"
            continue
        fi

        rpath_dump="$(printf '%s\n' "$load_raw" | awk '
            $1 == "cmd" && $2 == "LC_RPATH" { want = 1; next }
            want && $1 == "path" {
                line = $0
                sub(/^[[:space:]]*path[[:space:]]+/, "", line)
                sub(/[[:space:]]+\(offset[[:space:]]+[0-9]+\)[[:space:]]*$/, "", line)
                print line
                want = 0
                next
            }
            want && $1 == "cmd" { want = 0 }
        ')"

        self_id="$(printf '%s\n' "$load_raw" | awk '
            $1 == "cmd" && $2 == "LC_ID_DYLIB" { want = 1; next }
            want && $1 == "name" {
                line = $0
                sub(/^[[:space:]]*name[[:space:]]+/, "", line)
                sub(/[[:space:]]+\(offset[[:space:]]+[0-9]+\)[[:space:]]*$/, "", line)
                print line
                want = 0
                next
            }
            want && $1 == "cmd" { want = 0 }
        ')"

        if [ -n "$arch_label" ] && [ "$(printf '%s\n' $archs | wc -l | tr -d '[:space:]')" -gt 1 ]; then
            printf '    arch %s:\n' "$arch_label"
        fi
        if [ -n "$self_id" ]; then
            printf '    LC_ID:   %s\n' "$self_id"
        fi

        if [ -n "$rpath_dump" ]; then
            while IFS= read -r rp; do
                [ -n "$rp" ] || continue
                TOTAL_RPATHS=$((TOTAL_RPATHS + 1))
                printf '    LC_RPATH: %s\n' "$rp"
                case "$rp" in
                    /System/*|/usr/lib/*|@*)
                        ;;
                    *)
                        PROBLEMS=$((PROBLEMS + 1))
                        printf '          FAIL [non-system LC_RPATH] %s\n' "$rp"
                        ;;
                esac
            done <<EOF_RP
$rpath_dump
EOF_RP
        else
            printf '    LC_RPATH: (none)\n'
        fi

        dep_count=0
        while IFS= read -r raw; do
            [ -n "$raw" ] || continue
            case "$raw" in
                [[:space:]]*) ;;
                *) continue ;;
            esac
            ref="$(printf '%s\n' "$raw" | sed -e 's/^[[:space:]]*//' -e 's/ (compatibility version.*$//')"
            [ -n "$ref" ] || continue
            if [ -n "$self_id" ] && [ "$ref" = "$self_id" ]; then
                continue
            fi
            dep_count=$((dep_count + 1))
            TOTAL_DEPS=$((TOTAL_DEPS + 1))

            result="$(classify_ref "$ref" "$referrer_dir" "$rpath_dump")"
            status="${result%%|*}"
            rest="${result#*|}"
            kind="${rest%%|*}"
            detail="${rest#*|}"

            if [ "$status" = "OK" ]; then
                printf '    dep:  %s\n' "$ref"
                printf '          OK   [%s] %s\n' "$kind" "$detail"
                if [ "$VERBOSE" = "1" ]; then
                    printf '    raw:  %s\n' "$raw"
                fi
            else
                PROBLEMS=$((PROBLEMS + 1))
                printf '    dep:  %s\n' "$ref"
                printf '          FAIL [%s] %s\n' "$kind" "$detail"
            fi
        done <<EOF_DEPS
$deps_raw
EOF_DEPS

        if [ "$dep_count" -eq 0 ]; then
            printf '    dep:  (none)\n'
        fi
    done
done < "$MACHO_LIST"

printf '\nSummary: %d Mach-O file(s), %d dependencies, %d LC_RPATH entries, %d problem(s)\n' \
    "$FILES_CHECKED" "$TOTAL_DEPS" "$TOTAL_RPATHS" "$PROBLEMS"

if [ "$FILES_CHECKED" -eq 0 ]; then
    printf 'FAIL: no Mach-O files were found inside %s\n' "$APP_REAL"
    exit 1
fi
if [ "$PROBLEMS" -ne 0 ]; then
    printf 'FAIL: %s is not self-contained; fix the dependencies or rpaths flagged FAIL above.\n' "$APP_REAL"
    exit 1
fi
printf 'PASS: every dependency is a macOS system library or resolves inside the bundle.\n'
exit 0
