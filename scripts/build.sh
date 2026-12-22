#!/bin/bash
# Builds VeloDive.app and velodive-cli into ./build with only the Command Line Tools (no Xcode).
#
#   scripts/build.sh          Release, universal (Apple silicon + Intel). Builds an arm64
#                             slice (macOS 11+) and an x86_64 slice (macOS 10.15+) side by
#                             side, joins them with lipo, assembles build/VeloDive.app with the
#                             speech engine libraries, signs it, checks it, and puts a
#                             universal build/velodive-cli next to it.
#   scripts/build.sh --dev    Quick debug bundle for this Mac's CPU only. Same path and same
#                             signature, so macOS keeps VeloDive's permissions.
#   scripts/build.sh --clean  Delete ./build first (full rebuild). Combines with --dev.
#
# Environment:
#   VELODIVE_SIGN_IDENTITY  Signing identity: a name or SHA-1 from
#                           `security find-identity -v -p codesigning`, or "-" for ad hoc.
#                           Default: your "Apple Development" identity (a stable signature,
#                           so Microphone / Accessibility / Screen Recording grants survive
#                           rebuilds). A "Developer ID Application" identity also turns on
#                           the hardened runtime and a secure timestamp (for notarization).
#   VELODIVE_HARDENED=1     Sign with the hardened runtime and Resources/VeloDive.entitlements whatever
#                           the identity (no timestamp unless it is Developer ID). With
#                           VELODIVE_SIGN_IDENTITY=- this is the ad-hoc app scripts/release.sh hands to
#                           Xcode, whose Developer ID signing keeps the runtime flag and entitlements.
#   VELODIVE_VERSION        CFBundleShortVersionString, up to three numbers joined by dots
#                           (default: Resources/Info.plist's).
#   VELODIVE_BUILD          CFBundleVersion, the build number updates compare (default: Info.plist's).
#   VELODIVE_FEED_URL       Where the built-in updater looks (Info.plist VDUpdateFeedURL): https, or
#                           http://localhost for a test feed. Default: FEED_URL in
#                           scripts/updates/release-identity.
#   VELODIVE_UPDATE_PUBLIC_KEY  The update keys the app trusts (Info.plist VDUpdatePublicKey), base64,
#                           separated by spaces. Default: UPDATE_PUBLIC_KEY in release-identity, and any
#                           other value is refused (VELODIVE_ALLOW_UNPINNED_KEY=1 lets release.sh --dry-run
#                           use throwaway keys). Without a key the app can't check for updates.
#   VELODIVE_OUT_DIR        Where VeloDive.app, velodive-cli and symbols/ go (an absolute path; default
#                           build/). release.sh builds into a temporary folder, so build/VeloDive.app
#                           (and the permissions macOS gave it) stays as it is.
#   VELODIVE_VOICE_PACK     0 (default): the slim app. The engine behind "Only Listen to My Voice"
#                           (sherpa-onnx, onnxruntime and the CAM++ model, ~98 MB) isn't inside: it is the
#                           voice pack, downloaded once when the feature is turned on
#                           (Sources/VeloDiveShared/VoicePack.swift). 1: the full app, with the engine in
#                           Contents/Frameworks/voice and Contents/Resources/Voice, from $VELODIVE_VOICE_SRC
#                           (default ~/models/velodive-voiceprint); scripts/make-voice-pack.sh builds it to
#                           make the pack, and a dev build with it needs no download.
#
# scripts/updates/release-identity holds KEY=value lines (TEAM_ID, UPDATE_PUBLIC_KEY, FEED_URL); it is
# read, never run. A Developer ID identity must be of its TEAM_ID.
#
# Everything is quoted: the project path has spaces and a curly apostrophe.

set -Eeuo pipefail

# MARK: - Paths and settings

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$ROOT/build"
LOGS="$BUILD/logs"
STAGE="$BUILD/stage"
OUT_DIR="${VELODIVE_OUT_DIR:-$BUILD}"
APP="$OUT_DIR/VeloDive.app"
CLI_OUT="$OUT_DIR/velodive-cli"
# The bundle is assembled and signed in a private folder outside the project. When the
# project sits in an iCloud Drive folder (Desktop/Documents sync), the file provider puts a
# Finder "bundle" flag (com.apple.FinderInfo) back on every .app folder within a second of
# `xattr -c`, and codesign then refuses to sign ("resource fork, Finder information, or
# similar detritus not allowed"). Outside iCloud the flag never appears.
SIGN_DIR=""
APP_TMP=""

PLIST="$ROOT/Resources/Info.plist"
ICON="$ROOT/Resources/AppIcon.icns"
ENTITLEMENTS="$ROOT/Resources/VeloDive.entitlements"
IDENTITY_FILE="$ROOT/scripts/updates/release-identity"
VENDOR_LIB="$ROOT/Vendor/transcribe/lib"
VENDOR_LICENSES="$ROOT/Vendor/transcribe/licenses"

ARM_TRIPLE="arm64-apple-macosx11.0"
ARM_MINOS="11.0"
X86_TRIPLE="x86_64-apple-macosx10.15"
X86_MINOS="10.15"
# The Intel slice targets 10.15: the toolchain's Swift back-compat libraries are arm64-only,
# and 10.15 already ships the Swift 5 runtime, so link without them.
X86_FLAGS=(-Xswiftc -runtime-compatibility-version -Xswiftc none)
# Only used if ScreenCaptureKit ever ends up as a strong load command (see check_sck):
# stop the compiler's autolink entry for it so only Package.swift's -weak_framework links it.
SCK_FIX_FLAGS=(-Xswiftc -Xfrontend -Xswiftc -disable-autolink-framework
               -Xswiftc -Xfrontend -Xswiftc ScreenCaptureKit
               -Xlinker -weak_framework -Xlinker ScreenCaptureKit)

# MARK: - Messages and failure handling

STEP="starting"
START_SECONDS=$SECONDS
BUILD_PIDS=()
BUILD_NAMES=()

say()  { printf '%s\n' "$*"; }
step() { STEP="$1"; printf '\n==> %s\n' "$1"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf '\nBUILD FAILED: %s\n' "$*" >&2; exit 1; }

on_error() {
    local rc=$?
    printf '\nBUILD FAILED while %s (a command exited with code %s at build.sh line %s).\n' \
        "$STEP" "$rc" "$1" >&2
    exit "$rc"
}
trap 'on_error $LINENO' ERR

# Background swift builds die with the script (Ctrl-C, failure).
cleanup() {
    local pid
    for pid in ${BUILD_PIDS[@]+"${BUILD_PIDS[@]}"}; do kill "$pid" 2>/dev/null || true; done
    if [ -n "$SIGN_DIR" ] && [ -d "$SIGN_DIR" ]; then rm -rf "$SIGN_DIR"; fi
}
trap cleanup EXIT
trap 'printf "\nStopped.\n" >&2; exit 130' INT TERM

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"; }

# MARK: - Options

MODE="release"
CLEAN=0
for arg in "$@"; do
    case "$arg" in
        --dev) MODE="dev" ;;
        --clean) CLEAN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option \"$arg\". Run scripts/build.sh --help for the options." ;;
    esac
done

# MARK: - Helpers

# Minimum macOS of one slice: LC_BUILD_VERSION minos, or LC_VERSION_MIN_MACOSX version.
minos_of() { # file arch
    otool -arch "$2" -l "$1" | awk '
        $1 == "cmd" { build = ($2 == "LC_BUILD_VERSION"); vmin = ($2 == "LC_VERSION_MIN_MACOSX"); next }
        build && $1 == "minos" { print $2; exit }
        vmin && $1 == "version" { print $2; exit }'
}

# How a slice loads ScreenCaptureKit: "weak", "strong" or "none".
sck_kind() { # file arch
    otool -arch "$2" -l "$1" | awk '
        $1 == "cmd" { cmd = $2 }
        $1 == "name" && $2 ~ /\/ScreenCaptureKit\.framework\// {
            print (cmd == "LC_LOAD_WEAK_DYLIB" ? "weak" : "strong"); found = 1; exit }
        END { if (!found) print "none" }'
}

# Strong (non-weak) load commands for libraries that don't exist on the slice's minimum
# macOS. Any of these makes VeloDive fail to launch there, so they are build errors.
too_new_links() { # file arch
    otool -arch "$2" -l "$1" | awk -v arch="$2" '
        $1 == "cmd" { cmd = $2 }
        $1 == "name" && cmd == "LC_LOAD_DYLIB" {
            n = $2
            if (n ~ /libswift_Concurrency|libswift_StringProcessing|libswift_RegexParser|libswiftObservation|libswiftSynchronization/ ||
                n ~ /\/(ScreenCaptureKit|AppIntents|Observation|SwiftData|WidgetKit)\.framework\//)
                print n
            else if (arch == "x86_64" && n ~ /\/UniformTypeIdentifiers\.framework\/|libswiftUniformTypeIdentifiers/)
                print n
        }'
}

# Frameworks the brief rules out (they load on 10.15, so only a warning).
banned_links() { # file arch
    otool -arch "$2" -l "$1" | awk '
        $1 == "cmd" { cmd = $2 }
        $1 == "name" && (cmd == "LC_LOAD_DYLIB" || cmd == "LC_LOAD_WEAK_DYLIB") &&
            $2 ~ /\/(SwiftUI|Combine)\.framework\// { print $2 }'
}

file_size() { stat -f %z "$1"; }
# A path for messages: relative to the project when inside it.
shown() { case "$1" in "$ROOT"/*) printf '%s' "${1#"$ROOT/"}" ;; *) printf '%s' "$1" ;; esac; }
# Keys separated by single spaces, so two spellings of the same list compare equal.
normalize_keys() { printf '%s' "$1" | tr ',\t\r\n' '    ' | tr -s ' ' | sed -e 's/^ //' -e 's/ $//'; }
mb() { awk -v b="$1" 'BEGIN { printf "%.1f MB", b / 1048576 }'; }

# Size of each architecture slice of a Mach-O file, one "arch size" line per slice.
slice_sizes() { # file
    if lipo -info "$1" 2>/dev/null | grep -q '^Non-fat'; then
        printf '%s %s\n' "$(lipo -archs "$1")" "$(file_size "$1")"
    else
        lipo -detailed_info "$1" | awk '/^architecture / { a = $2 } $1 == "size" { print a, $2 }'
    fi
}

last_line() { tail -n 1 "$1" 2>/dev/null | tr -d '\r' | cut -c 1-110; }

# Starts `swift build` (every product) in the background; output in build/logs/swift-<name>.log.
start_build() { # name config triple scratch [extra swift build flags...]
    local name="$1" config="$2" triple="$3" scratch="$4"
    shift 4
    local log="$LOGS/swift-$name.log"
    : > "$log"
    ( cd "$ROOT" && exec swift build -c "$config" --triple "$triple" --scratch-path "$scratch" "$@" ) \
        > "$log" 2>&1 &
    BUILD_PIDS+=("$!")
    BUILD_NAMES+=("$name")
    say "    $name: swift build -c $config --triple $triple   (log: ${log#"$ROOT/"})"
}

# Waits for the background builds, printing where each one is every 10 s.
wait_builds() {
    local i running tick=0 failed="" done_at=()
    for i in "${!BUILD_PIDS[@]}"; do done_at[$i]=""; done
    while :; do
        running=0
        for i in "${!BUILD_PIDS[@]}"; do
            if kill -0 "${BUILD_PIDS[$i]}" 2>/dev/null; then
                running=1
            elif [ -z "${done_at[$i]}" ]; then
                done_at[$i]="$tick"
            fi
        done
        [ "$running" = 1 ] || break
        sleep 1
        tick=$((tick + 1))
        if [ $((tick % 10)) = 0 ]; then
            for i in "${!BUILD_PIDS[@]}"; do
                if kill -0 "${BUILD_PIDS[$i]}" 2>/dev/null; then
                    printf '    %-7s %4ss  %s\n' "${BUILD_NAMES[$i]}" "$tick" \
                        "$(last_line "$LOGS/swift-${BUILD_NAMES[$i]}.log")"
                fi
            done
        fi
    done
    for i in "${!BUILD_PIDS[@]}"; do
        local name="${BUILD_NAMES[$i]}" log="$LOGS/swift-${BUILD_NAMES[$i]}.log"
        if wait "${BUILD_PIDS[$i]}"; then
            say "    $name: finished after about ${done_at[$i]:-$tick}s"
        else
            failed="$failed $name"
            show_build_errors "$name" "$log"
        fi
    done
    BUILD_PIDS=()
    BUILD_NAMES=()
    [ -z "$failed" ] || die "swift build failed for:$failed. The error is above; full logs are in build/logs/."
}

# Prints the compiler's error lines first (colour codes removed, very long lines cut), then
# the end of the log for context. The full log stays in build/logs/.
show_build_errors() { # name log
    local esc
    esc="$(printf '\033')"
    printf '\n----- %s: errors -----\n' "$1" >&2
    sed "s/${esc}\\[[0-9;]*m//g" "$2" | grep -E '(^|: )(error|fatal error):' | grep -v '^error: Build failed' |
        awk '!seen[$0]++' | head -n 25 | cut -c 1-400 >&2 || true
    printf -- '----- %s: last lines of %s -----\n' "$1" "${2#"$ROOT/"}" >&2
    sed "s/${esc}\\[[0-9;]*m//g" "$2" | grep -v '^/.*swift-frontend -frontend ' | tail -n 15 | cut -c 1-400 >&2 || true
    printf -- '----- end of %s -----\n' "$1" >&2
}

bin_path() { # config triple scratch [extra flags...]
    local config="$1" triple="$2" scratch="$3"
    shift 3
    (cd "$ROOT" && swift build -c "$config" --triple "$triple" --scratch-path "$scratch" "$@" --show-bin-path)
}

need_file() { [ -e "$1" ] || die "$2"; }

# MARK: - Signing identity

SIGN_ID=""
SIGN_LABEL=""
HARDENED=0
DEVID=0
pick_identity() {
    local identities line count
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if [ -n "${VELODIVE_SIGN_IDENTITY:-}" ]; then
        SIGN_ID="$VELODIVE_SIGN_IDENTITY"
        if [ "$SIGN_ID" != "-" ]; then
            line="$(printf '%s\n' "$identities" | grep -F -- "$SIGN_ID" | head -n 1 || true)"
            [ -n "$line" ] || die "VELODIVE_SIGN_IDENTITY=\"$SIGN_ID\" is not a valid signing identity in your keychain. List them with: security find-identity -v -p codesigning"
            SIGN_LABEL="$(printf '%s\n' "$line" | sed -E 's/^[^"]*"(.*)"[^"]*$/\1/')"
        fi
    else
        line="$(printf '%s\n' "$identities" | grep '"Apple Development: ' || true)"
        if [ -n "$line" ]; then
            count="$(printf '%s\n' "$line" | wc -l | tr -d ' ')"
            line="$(printf '%s\n' "$line" | head -n 1)"
            SIGN_ID="$(printf '%s\n' "$line" | awk '{ print $2 }')"
            SIGN_LABEL="$(printf '%s\n' "$line" | sed -E 's/^[^"]*"(.*)"[^"]*$/\1/')"
            if [ "$count" -gt 1 ]; then
                say "    $count Apple Development identities found; using the first. Choose with VELODIVE_SIGN_IDENTITY."
            fi
        else
            SIGN_ID="-"
        fi
    fi
    if [ "$SIGN_ID" = "-" ]; then SIGN_LABEL="ad hoc"; fi
    case "$SIGN_LABEL" in *"Developer ID Application"*) HARDENED=1; DEVID=1 ;; esac
    if [ "${VELODIVE_HARDENED:-0}" = 1 ]; then HARDENED=1; fi
    # Installed copies take updates only from the pinned team (scripts/updates/release-identity).
    if [ "$DEVID" = 1 ] && [ -n "$PINNED_TEAM" ]; then
        case "$SIGN_LABEL" in
            *"($PINNED_TEAM)") ;;
            *) die "\"$SIGN_LABEL\" isn't of the team $PINNED_TEAM pinned in scripts/updates/release-identity: installed copies would refuse its updates." ;;
        esac
    fi
}

# Signs one item quietly; on failure shows codesign's own message and stops.
sign() { # path [extra codesign flags...]
    local target="$1" out
    shift
    local flags=(--force --sign "$SIGN_ID")
    if [ "$HARDENED" = 1 ]; then flags+=(--options runtime); fi
    # A secure timestamp needs Apple's server and a Developer ID signature; anything else goes without.
    if [ "$DEVID" = 1 ]; then flags+=(--timestamp); else flags+=(--timestamp=none); fi
    if ! out="$(codesign "${flags[@]}" "$@" "$target" 2>&1)"; then
        printf '%s\n' "$out" >&2
        die "codesign could not sign ${target#"$BUILD/"} with \"$SIGN_LABEL\" (message above). If macOS asked for keychain access, allow codesign and run the build again."
    fi
}

# MARK: - 1. Preflight

step "Checking tools and inputs"
for tool in swift lipo codesign otool security strip ditto plutil xattr; do
    command -v "$tool" > /dev/null 2>&1 ||
        die "\"$tool\" was not found. Install Apple's Command Line Tools: xcode-select --install"
done
[ -x /usr/libexec/PlistBuddy ] || die "/usr/libexec/PlistBuddy is missing (it ships with macOS)."
need_file "$ROOT/Package.swift" "Package.swift is missing. Run this script from the VeloDive project."
need_file "$PLIST" "Resources/Info.plist is missing."
need_file "$VENDOR_LIB/libtranscribe.dylib" "The speech engine (Vendor/transcribe/lib/libtranscribe.dylib) is missing."
plutil -lint "$PLIST" > /dev/null || die "Resources/Info.plist is not a valid property list."
PLIST_EXE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
PLIST_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
[ "$PLIST_EXE" = "VeloDive" ] || die "Info.plist CFBundleExecutable is \"$PLIST_EXE\"; it must be \"VeloDive\"."

# Version, build and the updater's settings, written into the built app's Info.plist (the source
# Info.plist keeps its own version as the fallback).
PINNED_TEAM="" PINNED_KEYS="" PINNED_FEED=""
if [ -f "$IDENTITY_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            TEAM_ID=*) PINNED_TEAM="${line#TEAM_ID=}" ;;
            UPDATE_PUBLIC_KEY=*) PINNED_KEYS="${line#UPDATE_PUBLIC_KEY=}" ;;
            FEED_URL=*) PINNED_FEED="${line#FEED_URL=}" ;;
        esac
    done < "$IDENTITY_FILE"
fi
PINNED_KEYS="$(normalize_keys "$PINNED_KEYS")"
APP_VERSION="${VELODIVE_VERSION:-$PLIST_VERSION}"
APP_BUILD="${VELODIVE_BUILD:-$PLIST_BUILD}"
version_re='^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$'
[[ "$APP_VERSION" =~ $version_re ]] || die "VELODIVE_VERSION must be up to three numbers joined by dots (got \"$APP_VERSION\")."
[[ "$APP_BUILD" =~ $version_re ]] || die "VELODIVE_BUILD must be up to three numbers joined by dots (got \"$APP_BUILD\")."
case "${VELODIVE_HARDENED:-0}" in 0|1) ;; *) die "VELODIVE_HARDENED must be 1 or 0 (got \"$VELODIVE_HARDENED\")." ;; esac
VOICE_PACK="${VELODIVE_VOICE_PACK:-0}"
case "$VOICE_PACK" in 0|1) ;; *) die "VELODIVE_VOICE_PACK must be 0 (the slim app) or 1 (the full app with the voice engine inside), got \"$VOICE_PACK\"." ;; esac
UPDATE_FEED="${VELODIVE_FEED_URL:-$PINNED_FEED}"
feed_re='^(https://[A-Za-z0-9.-]+|http://(localhost|127\.0\.0\.1))(:[0-9]+)?/[A-Za-z0-9._~/%-]*$'
if [ -n "$UPDATE_FEED" ] && ! [[ "$UPDATE_FEED" =~ $feed_re ]]; then
    die "VELODIVE_FEED_URL must be an https:// address (or http://localhost for a test feed), got \"$UPDATE_FEED\"."
fi
UPDATE_KEYS="$(normalize_keys "${VELODIVE_UPDATE_PUBLIC_KEY:-$PINNED_KEYS}")"
if [ -n "$UPDATE_KEYS" ]; then
    key_count=0
    key_re='^[A-Za-z0-9+/]{43}=$'
    for k in $UPDATE_KEYS; do
        key_count=$((key_count + 1))
        if ! [[ "$k" =~ $key_re ]] || [ "$(printf '%s' "$k" | base64 -D 2> /dev/null | wc -c | tr -d ' ')" != 32 ]; then
            die "VELODIVE_UPDATE_PUBLIC_KEY must be base64 public keys as make-update-keys.swift prints them (32 bytes each), separated by spaces."
        fi
    done
    [ "$key_count" -le 4 ] || die "VELODIVE_UPDATE_PUBLIC_KEY lists more than four keys."
    # Installed copies trust only the keys they were built with: a build with any other key would strand them.
    if [ "$UPDATE_KEYS" != "$PINNED_KEYS" ] && [ "${VELODIVE_ALLOW_UNPINNED_KEY:-}" != 1 ]; then
        die "VELODIVE_UPDATE_PUBLIC_KEY isn't the update key pinned in scripts/updates/release-identity (${PINNED_KEYS:-none yet}); pin the key there first."
    fi
fi
case "$OUT_DIR" in
    /*) ;;
    *) die "VELODIVE_OUT_DIR must be an absolute path (got \"$OUT_DIR\")." ;;
esac
say "    $(swift --version 2>&1 | head -n 1)"
say "    VeloDive $APP_VERSION (build $APP_BUILD, $PLIST_ID), $MODE build"
# The voice pack the app is pinned to (Sources/VeloDiveShared/VoicePackPin.swift, written by make-voice-pack.sh).
PIN_FILE="$ROOT/Sources/VeloDiveShared/VoicePackPin.swift"
pin_value() { sed -nE "s/^[[:space:]]*static let $1 = \"?([^\"]*)\"?[[:space:]]*\$/\\1/p" "$PIN_FILE" 2> /dev/null | head -n 1; }
PIN_VERSION="$(pin_value version)"
PIN_LENGTH="$(pin_value length)"
PIN_SHA="$(pin_value sha256)"
if [ "$VOICE_PACK" = 1 ]; then
    say "    voice engine: inside the app (VELODIVE_VOICE_PACK=1, the full app)"
elif [ -n "$PIN_SHA" ] && [ "${PIN_LENGTH:-0}" != 0 ]; then
    say "    voice engine: not inside; downloaded on demand as voice pack ${PIN_VERSION:-?} ($(mb "$PIN_LENGTH"))"
else
    say "    voice engine: not inside, and VoicePackPin.swift pins no pack yet (make one with scripts/make-voice-pack.sh)"
fi
if [ -z "$UPDATE_FEED" ]; then
    say "    updates: off in this build (no feed address; see scripts/updates/release-identity)"
elif [ -z "$UPDATE_KEYS" ]; then
    say "    updates: off in this build (no update key yet; see scripts/updates/release-identity)"
else
    say "    updates: $UPDATE_FEED, $(printf '%s\n' $UPDATE_KEYS | wc -l | tr -d ' ') trusted key(s)"
fi

if [ "$CLEAN" = 1 ]; then
    say "    --clean: deleting build/"
    case "$BUILD" in */build) rm -rf "$BUILD" ;; *) die "refusing to delete unexpected path $BUILD" ;; esac
fi
mkdir -p "$LOGS" "$STAGE" "$OUT_DIR"

if [ ! -f "$ICON" ]; then
    step "Drawing the app icon (Resources/AppIcon.icns is missing)"
    swift "$ROOT/scripts/make_icon.swift" "$ICON"
fi

pick_identity

# MARK: - 2. Compile

BUILD_START=$SECONDS
if [ "$MODE" = "release" ]; then
    step "Compiling (release): arm64 and x86_64 in parallel"
    ARM_SCRATCH="$BUILD/swift-arm64.nosync"
    X86_SCRATCH="$BUILD/swift-x86_64.nosync"
    start_build arm64 release "$ARM_TRIPLE" "$ARM_SCRATCH"
    start_build x86_64 release "$X86_TRIPLE" "$X86_SCRATCH" "${X86_FLAGS[@]}"
    wait_builds
    ARM_BIN="$(bin_path release "$ARM_TRIPLE" "$ARM_SCRATCH")"
    X86_BIN="$(bin_path release "$X86_TRIPLE" "$X86_SCRATCH" "${X86_FLAGS[@]}")"
    for f in "$ARM_BIN/VeloDive" "$ARM_BIN/velodive-cli" "$X86_BIN/VeloDive" "$X86_BIN/velodive-cli"; do
        need_file "$f" "swift build finished but $f is missing."
    done

    # ScreenCaptureKit (macOS 12.3+) must be a weak load command or VeloDive can't launch on
    # 10.15-12.2. Package.swift passes -weak_framework, and the linker also weakens a
    # framework whose symbols are all availability-gated. If a future change still makes it
    # strong (e.g. an ungated autolinked reference), rebuild that slice once without the
    # compiler's autolink entry so the -weak_framework link is the only one.
    for arch in arm64 x86_64; do
        if [ "$arch" = arm64 ]; then bin="$ARM_BIN"; else bin="$X86_BIN"; fi
        if [ "$(sck_kind "$bin/VeloDive" "$arch")" = "strong" ]; then
            step "ScreenCaptureKit is strongly linked in the $arch slice: rebuilding it weak-only"
            if [ "$arch" = arm64 ]; then
                start_build arm64-sck release "$ARM_TRIPLE" "$ARM_SCRATCH" "${SCK_FIX_FLAGS[@]}"
                wait_builds
                ARM_BIN="$(bin_path release "$ARM_TRIPLE" "$ARM_SCRATCH" "${SCK_FIX_FLAGS[@]}")"
            else
                start_build x86_64-sck release "$X86_TRIPLE" "$X86_SCRATCH" "${X86_FLAGS[@]}" "${SCK_FIX_FLAGS[@]}"
                wait_builds
                X86_BIN="$(bin_path release "$X86_TRIPLE" "$X86_SCRATCH" "${X86_FLAGS[@]}" "${SCK_FIX_FLAGS[@]}")"
            fi
        fi
    done

    step "Joining the slices with lipo"
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    lipo -create "$ARM_BIN/VeloDive" "$X86_BIN/VeloDive" -output "$STAGE/VeloDive"
    lipo -create "$ARM_BIN/velodive-cli" "$X86_BIN/velodive-cli" -output "$STAGE/velodive-cli"
    ARCHS=("arm64:$ARM_MINOS" "x86_64:$X86_MINOS")
else
    if [ "$(sysctl -n hw.optional.arm64 2> /dev/null || echo 0)" = 1 ]; then
        DEV_ARCH="arm64"; DEV_TRIPLE="$ARM_TRIPLE"; DEV_MINOS="$ARM_MINOS"; DEV_FLAGS=()
    else
        DEV_ARCH="x86_64"; DEV_TRIPLE="$X86_TRIPLE"; DEV_MINOS="$X86_MINOS"; DEV_FLAGS=("${X86_FLAGS[@]}")
    fi
    step "Compiling (debug, $DEV_ARCH only)"
    DEV_SCRATCH="$BUILD/swift-dev-$DEV_ARCH.nosync"
    start_build "dev" debug "$DEV_TRIPLE" "$DEV_SCRATCH" ${DEV_FLAGS[@]+"${DEV_FLAGS[@]}"}
    wait_builds
    DEV_BIN="$(bin_path debug "$DEV_TRIPLE" "$DEV_SCRATCH" ${DEV_FLAGS[@]+"${DEV_FLAGS[@]}"})"
    need_file "$DEV_BIN/VeloDive" "swift build finished but $DEV_BIN/VeloDive is missing."
    need_file "$DEV_BIN/velodive-cli" "swift build finished but $DEV_BIN/velodive-cli is missing."
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    cp "$DEV_BIN/VeloDive" "$STAGE/VeloDive"
    cp "$DEV_BIN/velodive-cli" "$STAGE/velodive-cli"
    ARCHS=("$DEV_ARCH:$DEV_MINOS")
fi
COMPILE_SECONDS=$((SECONDS - BUILD_START))

# MARK: - 3. Check the executables

step "Checking architectures, minimum macOS and weak links"
for exe in "$STAGE/VeloDive" "$STAGE/velodive-cli"; do
    name="$(basename "$exe")"
    for spec in "${ARCHS[@]}"; do
        arch="${spec%%:*}"
        want="${spec#*:}"
        lipo "$exe" -verify_arch "$arch" || die "$name has no $arch slice."
        got="$(minos_of "$exe" "$arch")"
        [ "$got" = "$want" ] ||
            die "$name ($arch) needs macOS ${got:-unknown}, but this slice must run on macOS $want."
        bad="$(too_new_links "$exe" "$arch")"
        [ -z "$bad" ] || die "$name ($arch) hard-links libraries that macOS $want doesn't have, so it would not launch there:
$bad
Gate the code with if #available and keep the framework weak-linked."
        banned="$(banned_links "$exe" "$arch")"
        [ -z "$banned" ] || warn "$name ($arch) links $(printf '%s ' $banned)- the brief rules out SwiftUI and Combine."
        sck="$(sck_kind "$exe" "$arch")"
        case "$sck" in
            weak) sck_note="ScreenCaptureKit weak" ;;
            none) sck_note="ScreenCaptureKit not linked" ;;
            *) die "$name ($arch) loads ScreenCaptureKit strongly; it would not launch before macOS 12.3." ;;
        esac
        say "    $name $arch: minimum macOS $got, $sck_note"
    done
done
say "    VeloDive architectures: $(lipo -archs "$STAGE/VeloDive")"
DYLIB_MINOS="$(minos_of "$VENDOR_LIB/libtranscribe.dylib" "$(lipo -archs "$VENDOR_LIB/libtranscribe.dylib" | awk '{ print $1 }')")"
say "    transcribe.cpp libraries need macOS $DYLIB_MINOS (older Macs use Apple's on-device speech instead)"

if [ "$MODE" = "release" ]; then
    # Strip local symbols and debug info (keeps exported symbols; dlopen/dlsym unaffected).
    # Unstripped copies stay in build/symbols for symbolicating crash reports with atos.
    mkdir -p "$OUT_DIR/symbols"
    cp "$STAGE/VeloDive" "$OUT_DIR/symbols/VeloDive"
    cp "$STAGE/velodive-cli" "$OUT_DIR/symbols/velodive-cli"
    before="$(file_size "$STAGE/VeloDive")"
    strip -S -x "$STAGE/VeloDive"
    strip -S -x "$STAGE/velodive-cli"
    say "    stripped VeloDive: $(mb "$before") -> $(mb "$(file_size "$STAGE/VeloDive")") (unstripped copy in $(shown "$OUT_DIR/symbols"))"
fi

# MARK: - 4. Assemble VeloDive.app

step "Assembling VeloDive.app"
SIGN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velodive-sign.XXXXXX")"
APP_TMP="$SIGN_DIR/VeloDive.app"
mkdir -p "$APP_TMP/Contents/MacOS" "$APP_TMP/Contents/Resources/Licenses" \
         "$APP_TMP/Contents/Frameworks/transcribe"
cp "$STAGE/VeloDive" "$APP_TMP/Contents/MacOS/VeloDive"
cp "$PLIST" "$APP_TMP/Contents/Info.plist"
# The version, the build and the updater's feed and keys (validated above: no quotes or backslashes).
APP_INFO="$APP_TMP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" -c "Set :CFBundleVersion $APP_BUILD" "$APP_INFO"
/usr/libexec/PlistBuddy -c "Delete :VDUpdateFeedURL" "$APP_INFO" > /dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Delete :VDUpdatePublicKey" "$APP_INFO" > /dev/null 2>&1 || true
if [ -n "$UPDATE_FEED" ]; then /usr/libexec/PlistBuddy -c "Add :VDUpdateFeedURL string \"$UPDATE_FEED\"" "$APP_INFO"; fi
if [ -n "$UPDATE_KEYS" ]; then /usr/libexec/PlistBuddy -c "Add :VDUpdatePublicKey string \"$UPDATE_KEYS\"" "$APP_INFO"; fi
plutil -lint "$APP_INFO" > /dev/null || die "the built app's Info.plist isn't valid after writing the version and update settings."
printf 'APPL????' > "$APP_TMP/Contents/PkgInfo"
cp "$ICON" "$APP_TMP/Contents/Resources/AppIcon.icns"
# The engine is dlopen'ed from Contents/Frameworks/transcribe (Paths.transcribeLibDir); its
# libraries find each other through @loader_path, so no install names need changing.
for lib in "$VENDOR_LIB"/*.dylib; do cp "$lib" "$APP_TMP/Contents/Frameworks/transcribe/"; done
# Licence texts are not code, and codesign rejects non-code files inside Contents/Frameworks,
# so they live in Contents/Resources/Licenses.
if [ -d "$VENDOR_LICENSES" ]; then
    ditto "$VENDOR_LICENSES" "$APP_TMP/Contents/Resources/Licenses/transcribe.cpp"
fi
if [ -f "$ROOT/NOTICE" ]; then cp "$ROOT/NOTICE" "$APP_TMP/Contents/Resources/NOTICE"; fi
# The natural voice's installer and server (NaturalVoiceSetup.swift copies them to ~/models/caramel-tools).
ditto "$ROOT/Resources/NaturalVoice" "$APP_TMP/Contents/Resources/NaturalVoice"
# Muse Glimmer's and Kinglet's installer, server scripts and Kinglet's code (LocalModelSetup.swift).
ditto "$ROOT/Resources/LocalModels" "$APP_TMP/Contents/Resources/LocalModels"
# Only listen to my voice, in the full app only (VELODIVE_VOICE_PACK=1): sherpa-onnx's C API and its
# onnxruntime (dlopen'ed from Contents/Frameworks/voice; they find each other through @loader_path)
# and the CAM++ speaker model (Contents/Resources/Voice). From $VELODIVE_VOICE_SRC, else
# ~/models/velodive-voiceprint, which is outside the iCloud-synced Desktop. The slim app (the
# default, and every release) has none of it: the voice pack brings it.
VOICE_BUNDLED=0
if [ "$VOICE_PACK" = 1 ]; then
    VOICE_SRC="${VELODIVE_VOICE_SRC:-$HOME/models/velodive-voiceprint}"
    VOICE_LIB="$(ls -d "$VOICE_SRC"/sherpa-onnx-*/lib 2> /dev/null | sort | tail -1 || true)"
    if [ -z "$VOICE_LIB" ] || [ ! -f "$VOICE_LIB/libsherpa-onnx-c-api.dylib" ] || [ ! -f "$VOICE_LIB/libonnxruntime.dylib" ] \
       || [ ! -f "$VOICE_SRC/campplus_en_voxceleb_16k.onnx" ]; then
        die "VELODIVE_VOICE_PACK=1 needs the voice engine: sherpa-onnx's lib/ (libsherpa-onnx-c-api.dylib, libonnxruntime.dylib) in $VOICE_SRC/sherpa-onnx-*/ and campplus_en_voxceleb_16k.onnx in $VOICE_SRC (or set VELODIVE_VOICE_SRC)."
    fi
    mkdir -p "$APP_TMP/Contents/Frameworks/voice" "$APP_TMP/Contents/Resources/Voice"
    cp "$VOICE_LIB/libsherpa-onnx-c-api.dylib" "$VOICE_LIB/libonnxruntime.dylib" "$APP_TMP/Contents/Frameworks/voice/"
    cp "$VOICE_SRC/campplus_en_voxceleb_16k.onnx" "$APP_TMP/Contents/Resources/Voice/"
    for lib in "$APP_TMP/Contents/Frameworks/voice/"*.dylib; do
        for spec in "${ARCHS[@]}"; do
            lipo "$lib" -verify_arch "${spec%%:*}" || die "$(basename "$lib") has no ${spec%%:*} slice, so the voice engine wouldn't load there."
        done
    done
    VOICE_BUNDLED=1
fi
# Finder info / resource forks make codesign --strict fail; quarantine flags don't belong here.
xattr -cr "$APP_TMP" 2> /dev/null || true
say "    $(find "$APP_TMP/Contents/Frameworks/transcribe" -name '*.dylib' | wc -l | tr -d ' ') speech engine libraries, icon, Info.plist, licences"
if [ "$VOICE_BUNDLED" = 1 ]; then
    say "    voice engine (Only listen to my voice): sherpa-onnx + CAM++ model, $(du -sh "$APP_TMP/Contents/Frameworks/voice" | awk '{ print $1 }') + $(du -sh "$APP_TMP/Contents/Resources/Voice" | awk '{ print $1 }')"
else
    say "    voice engine not inside (the slim app: it comes as the voice pack)"
fi

# MARK: - 5. Sign

step "Signing ($SIGN_LABEL)"
if [ "$SIGN_ID" = "-" ] && [ "$HARDENED" = 1 ]; then
    say "    ad hoc with the hardened runtime: the app scripts/release.sh hands to Xcode for Developer ID signing"
elif [ "$SIGN_ID" = "-" ]; then
    if [ -n "${VELODIVE_SIGN_IDENTITY:-}" ]; then
        why="VELODIVE_SIGN_IDENTITY is \"-\", so VeloDive is signed ad hoc."
    else
        why="No \"Apple Development\" signing identity was found, so VeloDive is signed ad hoc."
    fi
    warn "$why
         macOS will forget VeloDive's Microphone, Accessibility and Screen Recording
         permissions after every rebuild. Add an Apple Development certificate to your
         keychain (or set VELODIVE_SIGN_IDENTITY) to keep them."
fi
# Inside out: the libraries first, then the app that seals them.
for lib in "$APP_TMP/Contents/Frameworks/transcribe/"*.dylib; do
    sign "$lib"
done
if [ "$VOICE_BUNDLED" = 1 ]; then
    for lib in "$APP_TMP/Contents/Frameworks/voice/"*.dylib; do
        sign "$lib"
    done
fi
if [ "$HARDENED" = 1 ]; then
    if [ "$DEVID" = 1 ]; then
        say "    Developer ID: hardened runtime + secure timestamp + Resources/VeloDive.entitlements"
    else
        say "    hardened runtime + Resources/VeloDive.entitlements (no timestamp)"
    fi
    sign "$APP_TMP" --entitlements "$ENTITLEMENTS"
else
    sign "$APP_TMP"
fi
if ! verify_out="$(codesign --verify --deep --strict --verbose=2 "$APP_TMP" 2>&1)"; then
    printf '%s\n' "$verify_out" >&2
    die "codesign --verify --deep --strict rejected VeloDive.app (details above)."
fi
VERIFIED_LIBS="$(printf '%s\n' "$verify_out" | grep -c '^--validated:' || true)"
say "    codesign --verify --deep --strict: valid on disk, satisfies its Designated Requirement,"
say "    $VERIFIED_LIBS nested libraries validated"
# The slim app has no voice engine anywhere in it; the full app has all of it, signed with the app.
if [ "$VOICE_BUNDLED" = 1 ]; then
    for f in Frameworks/voice/libsherpa-onnx-c-api.dylib Frameworks/voice/libonnxruntime.dylib Resources/Voice/campplus_en_voxceleb_16k.onnx; do
        [ -f "$APP_TMP/Contents/$f" ] || die "the full app is missing Contents/$f."
    done
    for f in "$APP_TMP/Contents/Frameworks/voice/"*.dylib; do
        codesign --verify --strict "$f" 2> /dev/null || die "$(basename "$f") in the full app isn't validly signed."
    done
    say "    voice engine inside and signed with the app"
else
    leftover="$(find "$APP_TMP/Contents" \( -path '*/Frameworks/voice' -o -path '*/Resources/Voice' -o -name 'libsherpa-onnx*' -o -name 'libonnxruntime*' -o -name '*.onnx' \) -print | head -n 3)"
    [ -z "$leftover" ] || die "the slim app holds voice engine files it shouldn't: $leftover"
    say "    slim: no voice engine inside"
fi

cp "$STAGE/velodive-cli" "$SIGN_DIR/velodive-cli.signed"
xattr -c "$SIGN_DIR/velodive-cli.signed" 2> /dev/null || true
sign "$SIGN_DIR/velodive-cli.signed" --identifier "$PLIST_ID.cli"
codesign --verify --strict "$SIGN_DIR/velodive-cli.signed" 2> /dev/null ||
    die "codesign --verify failed for velodive-cli."
say "    velodive-cli signed as $PLIST_ID.cli"

# Swap the finished app into place only now, so a failed build never leaves half an app.
if pgrep -f "$APP/Contents/MacOS/VeloDive" > /dev/null 2>&1; then
    warn "VeloDive is running from $(shown "$APP"). Quit and reopen it to use this build."
fi
rm -rf "$APP"
mv "$APP_TMP" "$APP"
mv -f "$SIGN_DIR/velodive-cli.signed" "$CLI_OUT"
# Check the signature again where it now lives. In an iCloud Drive folder only --strict
# fails, and only because of the Finder flag the file provider adds to the bundle folder;
# the code and its seal are unchanged (they were checked strictly above).
# (`|| printf` keeps the ERR trap, which command substitutions inherit, out of this check.)
in_place="$(codesign --verify --deep --strict "$APP" 2>&1 || printf '\n__VERIFY_FAILED__')"
if printf '%s\n' "$in_place" | grep -q '__VERIFY_FAILED__'; then
    if printf '%s\n' "$in_place" | grep -qE 'FinderInfo|Finder information' &&
        codesign --verify --deep "$APP" 2> /dev/null; then
        say "    note: $(shown "$OUT_DIR")/ is in an iCloud Drive folder, which adds a Finder flag to VeloDive.app."
        say "    The signature is valid (codesign --verify --deep); only --strict objects to that flag."
    else
        printf '%s\n' "$in_place" | grep -v '__VERIFY_FAILED__' >&2
        die "codesign --verify rejected $(shown "$APP") after it was moved into place (details above)."
    fi
fi
SIGNED_AS="$(codesign -dv --verbose=2 "$APP" 2>&1 | awk -F= '
    /^Authority=/ && !a { a = $2 } /^TeamIdentifier=/ { t = $2 } /^Signature=adhoc/ { a = "ad hoc" }
    END { printf "%s%s", a, (t != "" && t != "not set" ? " (team " t ")" : "") }')"

# MARK: - 6. Report

step "Done in $((SECONDS - START_SECONDS))s (compile ${COMPILE_SECONDS}s)"
say "    App:        $(shown "$APP")  ($(du -sh "$APP" | awk '{ print $1 }') on disk), version $APP_VERSION (build $APP_BUILD)"
while read -r arch bytes; do
    say "      VeloDive $arch slice: $(mb "$bytes")"
done < <(slice_sizes "$APP/Contents/MacOS/VeloDive")
say "      speech engine libraries: $(du -sh "$APP/Contents/Frameworks/transcribe" | awk '{ print $1 }')"
if [ "$VOICE_BUNDLED" = 1 ]; then
    say "      voice engine (full app): $(du -sh "$APP/Contents/Frameworks/voice" | awk '{ print $1 }') libraries + $(du -sh "$APP/Contents/Resources/Voice" | awk '{ print $1 }') model"
else
    say "      voice engine: not inside (voice pack ${PIN_VERSION:-?}, downloaded when Only Listen to My Voice is turned on)"
fi
say "    CLI:        $(shown "$CLI_OUT")  ($(lipo -archs "$CLI_OUT"), $(mb "$(file_size "$CLI_OUT")"))"
say "    Signed:     $SIGNED_AS$([ "$HARDENED" = 1 ] && printf ', hardened runtime' || true)"
say "    Run it:     open \"$(shown "$APP")\""
say "    Test it:    \"$(shown "$CLI_OUT")\" status   (start the app with: open \"$(shown "$APP")\" --args --allow-cli)"
