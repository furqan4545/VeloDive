#!/bin/zsh
# Makes VeloDive's voice pack: the engine behind "Only Listen to My Voice" (sherpa-onnx's C API, its onnxruntime and the
# CAM++ speaker model), which the slim app downloads once when the feature is turned on (Sources/VeloDiveShared/
# VoicePack.swift, Sources/VeloDiveApp/Updates/VoicePackInstaller.swift).
#
#   PACK_VERSION=1 scripts/make-voice-pack.sh             a real pack: the full app built, signed with Developer ID and
#                                                         notarized by Xcode exactly as scripts/release.sh does it, its
#                                                         voice libraries and model taken out into VeloDive-VoicePack-1.zip,
#                                                         signed with the update key, checked with the app's own code,
#                                                         and pinned in Sources/VeloDiveShared/VoicePackPin.swift; nothing
#                                                         goes to GitHub (the files stay in the folder it prints)
#   PACK_VERSION=1 scripts/make-voice-pack.sh --publish   the same, then published as the GitHub release voicepack-1, a
#                                                         prerelease that is never "latest", so the update feed
#                                                         (releases/latest/download/appcast.json) is never touched
#   PACK_VERSION=1 scripts/make-voice-pack.sh --dry-run   everything on this Mac, quickly: the app signed ad hoc, then
#                                                         again with this Mac's Apple Development identity (standing in
#                                                         for Xcode), throwaway update keys (never the release key), no
#                                                         Xcode, no notarization, no network, nothing published, and the
#                                                         source's pin left alone: the pin goes to voice-pack.pin in the
#                                                         output folder, for a debug build's VELODIVE_VOICE_PACK_PIN
#
# PACK_VERSION (default: the version VoicePackPin.swift pins) is the pack's number: a whole number, raised whenever the
# engine changes. A published pack is never replaced: a new engine is a new number, and a new app release pins it.
#
# The libraries must be signed by the team that signs VeloDive (Developer ID, team TEAM_ID in
# scripts/updates/release-identity) or the hardened runtime's library validation won't load them; only Xcode's cloud
# export can sign with Developer ID on this Mac, hence the full app's trip through it. The engine comes from
# $VELODIVE_VOICE_SRC (default ~/models/velodive-voiceprint), as for scripts/build.sh VELODIVE_VOICE_PACK=1.
#
# Needs for a real pack what release.sh needs: Xcode at /Applications/Xcode.app (or XCODE_DEVELOPER_DIR) signed in to
# the team's account, this Mac unlocked while it runs, the private update key (UPDATE_PRIVATE_KEY, default
# ~/.velodive/update-signing-key) with its passphrase (UPDATE_KEY_PASSPHRASE, the login keychain's velodive-update-key
# / release, or asked for on the terminal), and for --publish gh signed in with access to the repository.
#
# After a real pack: commit Sources/VeloDiveShared/VoicePackPin.swift (and push it); the next scripts/release.sh builds
# the slim app pinned to it, and refuses unless the pack is on GitHub. Optional: NOTARY_TIMEOUT_MINUTES (default 120).
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"

source "$ROOT/scripts/updates/release-common.zsh"
die() { print -u2 -- "make-voice-pack.sh: $*"; exit 1 }
step() { print -- "\n==> $*" }

DRY_RUN=0
PUBLISH=0
while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --publish) PUBLISH=1 ;;
    -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done
(( DRY_RUN && PUBLISH )) && die "--dry-run publishes nothing: use one of --dry-run and --publish"
MODE_NAME=pack
(( DRY_RUN )) && MODE_NAME=dry-run
(( PUBLISH )) && MODE_NAME=publish
BUNDLE_ID=com.velodive.mac

read_release_identity
read_voice_pack_pin
PACK_VERSION="${PACK_VERSION:-$PIN_VERSION}"
[[ "$PACK_VERSION" =~ '^[1-9][0-9]{0,5}$' ]] || die "PACK_VERSION must be a whole number from 1 (got '$PACK_VERSION')"
TAG="voicepack-$PACK_VERSION"
PACK_NAME="VeloDive-VoicePack-$PACK_VERSION.zip"
PACK_URL="https://github.com/$REPO/releases/download/$TAG/$PACK_NAME"
FEED_URL="$PINNED_FEED"
MINIMUM_SYSTEM_VERSION=10.15
NOTARY_TIMEOUT_MINUTES="${NOTARY_TIMEOUT_MINUTES:-120}"
[[ "$NOTARY_TIMEOUT_MINUTES" =~ '^[0-9]{1,4}$' ]] && (( NOTARY_TIMEOUT_MINUTES > 0 )) \
  || die "NOTARY_TIMEOUT_MINUTES must be a number of minutes (got '$NOTARY_TIMEOUT_MINUTES')"
(( DRY_RUN )) && [[ -n "${UPDATE_PRIVATE_KEY:-}" ]] && die "--dry-run signs with throwaway update keys only: unset UPDATE_PRIVATE_KEY"
UPDATE_PRIVATE_KEY="${UPDATE_PRIVATE_KEY:-$HOME/.velodive/update-signing-key}"
# The full app's version and build: the source's own (the app itself is never published; only its engine is).
VERSION=$(plist_value "$ROOT/Resources/Info.plist" CFBundleShortVersionString)
BUILD_NUMBER=$(plist_value "$ROOT/Resources/Info.plist" CFBundleVersion)
is_version "$VERSION" && is_version "$BUILD_NUMBER" || die "Resources/Info.plist has no usable version and build"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/velodive-voicepack-work.XXXXXX")
# The pack's files, outside the project (it sits in an iCloud-synced Desktop). Kept when the run succeeds.
OUT=$(mktemp -d "${TMPDIR:-/tmp}/velodive-voicepack-$MODE_NAME-$PACK_VERSION.XXXXXX")
OUT="${OUT:A}"
FINISHED=0
XCODE_USER_TMP=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
XCODE_USER_TMP="${XCODE_USER_TMP%/}"
: > "$WORK/.started"
cleanup() {
  sweep_xcode_logs
  rm -rf "$WORK"
  (( FINISHED )) || rm -rf "$OUT"
}
trap cleanup EXIT

STARTED=$SECONDS
step "VeloDive voice pack $PACK_VERSION: $MODE_NAME for $REPO"
print "  pack: $PACK_URL"
print "  from the full app $VERSION (build $BUILD_NUMBER), built here and never published"

if (( ! DRY_RUN )); then
  [[ "$PINNED_TEAM" =~ '^[A-Z0-9]{10}$' ]] || die "scripts/updates/release-identity must pin TEAM_ID, the Developer ID team (10 letters and digits)"
  [[ -n "$PINNED_KEYS" ]] || die "scripts/updates/release-identity pins no UPDATE_PUBLIC_KEY yet"
  check_private_key_location
fi
if (( PUBLISH )); then
  command -v gh >/dev/null 2>&1 || die "gh (GitHub's command line tool) is missing"
  gh auth status >/dev/null 2>&1 || die "gh isn't signed in: run gh auth login"
  out=$(gh release view "$TAG" --repo "$REPO" 2>&1) && die "a release $TAG already exists on $REPO: a published pack is never replaced (make PACK_VERSION=$(( PACK_VERSION + 1 )))"
  [[ "$out" == *"release not found"* ]] || die "couldn't ask GitHub whether $TAG exists: $out"
fi

if (( DRY_RUN )); then
  step "Dry run: no Xcode, no notarization, no network, nothing published, the source's pin left alone"
  UPDATE_PRIVATE_KEY="$WORK/keys/update-signing-key"
  UPDATE_PUBLIC_KEY=$(swift scripts/updates/make-update-keys.swift --no-passphrase "$UPDATE_PRIVATE_KEY" 2>/dev/null) \
    || die "couldn't make throwaway update keys"
  print "Throwaway update keys for this dry run (public key $UPDATE_PUBLIC_KEY)"
  TRUSTED_KEYS="$UPDATE_PUBLIC_KEY"
else
  find_xcode
  UPDATE_PUBLIC_KEY="$PINNED_KEYS"
  read_update_key_passphrase
  # The copies that download this pack are the releases built with the pinned keys.
  TRUSTED_KEYS="$PINNED_KEYS"
fi
check_private_key_trusted

step "Building the full VeloDive (voice engine inside): universal, ad hoc with the hardened runtime"
VELODIVE_VERSION="$VERSION" VELODIVE_BUILD="$BUILD_NUMBER" VELODIVE_FEED_URL="$FEED_URL" \
  VELODIVE_UPDATE_PUBLIC_KEY="$UPDATE_PUBLIC_KEY" VELODIVE_ALLOW_UNPINNED_KEY="$DRY_RUN" \
  VELODIVE_SIGN_IDENTITY=- VELODIVE_HARDENED=1 VELODIVE_VOICE_PACK=1 VELODIVE_OUT_DIR="$WORK/build" scripts/build.sh 2>&1 | sed 's/^/  | /'
APP="$WORK/build/VeloDive.app"
[[ -d "$APP" ]] || die "build.sh made no VeloDive.app"
xattr -cr "$APP"
FULL_SIZE=$(du -sk "$APP" | awk '{ print $1 }')

step "Checking the full app's signature and Info.plist"
codesign --verify --deep --strict "$APP" || die "the app's signature doesn't verify"
details=$(codesign -dvvv "$APP" 2>&1)
check_info "$APP"
print -r -- "$details" | grep -q 'flags=.*runtime' || die "the app isn't signed with the hardened runtime"
print -r -- "$details" | grep -q '^Signature=adhoc' || die "the app for Xcode should be signed ad hoc"
print -r -- "$details" | grep -qx "Identifier=$BUNDLE_ID" || die "the app's signature isn't for $BUNDLE_ID"
check_entitlements "$APP"
check_code "$APP" "" 0
for f in Frameworks/voice/libsherpa-onnx-c-api.dylib Frameworks/voice/libonnxruntime.dylib Resources/Voice/campplus_en_voxceleb_16k.onnx; do
  [[ -f "$APP/Contents/$f" ]] || die "the full app has no Contents/$f"
done
print "  the voice engine is inside; Developer ID signing comes next"

TEAM=""
if (( DRY_RUN )); then
  dry_run_sign_like_xcode
  [[ -n "$TEAM" ]] || die "a dry run needs a code-signing identity on this Mac (Apple Development), so the pack's libraries have a team as VeloDive's must"
  step "Notarizing and stapling: skipped (dry run)"
  TRUSTED_TEAM="$TEAM"
else
  step "Signing with Developer ID and notarizing with Xcode"
  xcode_sign_and_notarize
  step "Checking the notarized app as Gatekeeper and installed copies will"
  verify_notarized "$APP"
  check_entitlements "$APP"
  check_code "$APP" "$PINNED_TEAM" 1
  TRUSTED_TEAM="$PINNED_TEAM"
fi

step "Taking the voice engine out of the $( (( DRY_RUN )) && print -n signed || print -n notarized) app"
PACK_DIR="$WORK/pack/VoicePack"
mkdir -p "$PACK_DIR"
ditto "$APP/Contents/Frameworks/voice/libsherpa-onnx-c-api.dylib" "$PACK_DIR/libsherpa-onnx-c-api.dylib"
ditto "$APP/Contents/Frameworks/voice/libonnxruntime.dylib" "$PACK_DIR/libonnxruntime.dylib"
ditto "$APP/Contents/Resources/Voice/campplus_en_voxceleb_16k.onnx" "$PACK_DIR/campplus_en_voxceleb_16k.onnx"
xattr -cr "$PACK_DIR"
chmod 755 "$PACK_DIR" "$PACK_DIR"/*.dylib
chmod 644 "$PACK_DIR/campplus_en_voxceleb_16k.onnx"
for f in "$PACK_DIR"/*.dylib; do
  d=$(codesign -dvvv "$f" 2>&1) || die "${f:t} isn't signed"
  codesign --verify --strict "$f" 2>/dev/null || die "${f:t}'s signature doesn't verify"
  print -r -- "$d" | grep -qx "TeamIdentifier=$TRUSTED_TEAM" || die "${f:t} isn't signed by team $TRUSTED_TEAM"
  if (( ! DRY_RUN )); then
    print -r -- "$d" | grep -q "^Authority=Developer ID Application: .*($PINNED_TEAM)\$" || die "${f:t} isn't signed with Developer ID"
    print -r -- "$d" | grep -q '^Timestamp=' || die "${f:t}'s signature has no secure timestamp"
    codesign --verify --strict -R "=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$PINNED_TEAM\"" "$f" \
      || die "${f:t} doesn't meet the Developer ID requirement for team $PINNED_TEAM"
  fi
  [[ "$(lipo -archs "$f")" == *x86_64* && "$(lipo -archs "$f")" == *arm64* ]] || die "${f:t} isn't universal ($(lipo -archs "$f"))"
  print "  ${f:t}: $(lipo -archs "$f"), team $TRUSTED_TEAM$( (( DRY_RUN )) || print -n ', Developer ID, secure timestamp'), $(stat -f %z "$f") bytes"
done
MODEL_SHA=$(shasum -a 256 "$PACK_DIR/campplus_en_voxceleb_16k.onnx" | awk '{ print $1 }')
print "  campplus_en_voxceleb_16k.onnx: $(stat -f %z "$PACK_DIR/campplus_en_voxceleb_16k.onnx") bytes, SHA-256 $MODEL_SHA"

step "Zipping $PACK_NAME"
ZIP="$OUT/$PACK_NAME"
( cd "$WORK/pack" && ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent VoicePack "$ZIP" )
listing=$(zipinfo -1 "$ZIP" | sort | tr '\n' ' ')
[[ "$listing" == "VoicePack/ VoicePack/campplus_en_voxceleb_16k.onnx VoicePack/libonnxruntime.dylib VoicePack/libsherpa-onnx-c-api.dylib " ]] \
  || die "the ZIP holds something else than the three files: $listing"
print "  $PACK_NAME: $(stat -f %z "$ZIP") bytes ($(du -sh "$PACK_DIR" | awk '{ print $1 }') unpacked)"

step "Signing the pack with the update key"
signed=$(swift scripts/updates/sign-update.swift --public-key "$UPDATE_PUBLIC_KEY" "$UPDATE_PRIVATE_KEY" "$ZIP") || die "signing the pack failed"
SHA=$(print -r -- "$signed" | awk '$1=="sha256"{print $2}')
LENGTH=$(print -r -- "$signed" | awk '$1=="length"{print $2}')
SIGNATURE=$(print -r -- "$signed" | awk '$1=="signature"{print $2}')
[[ "$SHA" =~ '^[0-9a-f]{64}$' && "$LENGTH" =~ '^[0-9]+$' && "$SIGNATURE" =~ '^[A-Za-z0-9+/]{86}==$' ]] || die "sign-update printed something unexpected"
print -r -- "$signed" | sed 's/^/  /'

# The pin: what the app will download and check. A dry run's goes only here (with its throwaway key), for a debug
# build's VELODIVE_VOICE_PACK_PIN; a real pack's also goes into VoicePackPin.swift at the end.
PIN="$OUT/voice-pack.pin"
{
  print "# VeloDive voice pack $PACK_VERSION ($MODE_NAME), made $(date -u +%Y-%m-%dT%H:%M:%SZ) by scripts/make-voice-pack.sh"
  print "VOICE_PACK_VERSION=$PACK_VERSION"
  print "VOICE_PACK_URL=$PACK_URL"
  print "VOICE_PACK_LENGTH=$LENGTH"
  print "VOICE_PACK_SHA256=$SHA"
  print "VOICE_PACK_SIGNATURE=$SIGNATURE"
  print "VOICE_PACK_MODEL_SHA256=$MODEL_SHA"
  print "VOICE_PACK_TEAM=$TRUSTED_TEAM"
  (( DRY_RUN )) && print "VOICE_PACK_TEST_PUBLIC_KEY=$UPDATE_PUBLIC_KEY"
} > "$PIN"

step "Checking the pack with VeloDive's own installer, as an installed copy would"
build_check_binary
check=$(VD_PACK_PIN="$PIN" VD_PACK_PUBLIC_KEY="$TRUSTED_KEYS" VD_PACK_TEAM="$TRUSTED_TEAM" VD_PACK_DEVELOPER_ID=$(( ! DRY_RUN )) \
  "$CHECK_BIN" --check-voice-pack "$ZIP" 2>&1) || { print -u2 -- "$check"; die "VeloDive's installer refuses this pack" }
print -r -- "$check" | sed 's/^/  /'
[[ "$check" == PASS* ]] || die "VeloDive's installer refuses this pack"

if (( PUBLISH )); then
  step "Publishing $TAG on GitHub ($REPO): a prerelease, never \"latest\""
  # The update feed before: publishing the pack must leave it exactly as it is.
  feed_before=0
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 60 -o "$WORK/feed-before.json" "$FEED_URL" 2>/dev/null && feed_before=1
  print -r -- "VeloDive's voice engine for Only Listen to My Voice (voice pack $PACK_VERSION). VeloDive downloads and checks it by itself when the feature is turned on: this isn't an app release. Get VeloDive from the latest release." > "$WORK/notes.md"
  gh release create "$TAG" --repo "$REPO" --draft --prerelease --latest=false --title "VeloDive voice pack $PACK_VERSION" \
    --notes-file "$WORK/notes.md" "$ZIP" \
    || die "couldn't create the draft release $TAG. If a draft was made, it is invisible: delete it on GitHub (or with gh release delete $TAG --repo $REPO) and run make-voice-pack.sh again"
  gh release edit "$TAG" --repo "$REPO" --draft=false --prerelease --latest=false \
    || die "the draft release $TAG has the pack, but couldn't be published: publish it on GitHub as a prerelease, not Latest"
  latest=$(gh release view --repo "$REPO" --json tagName --jq .tagName 2>/dev/null || true)
  [[ "$latest" != "$TAG" ]] || die "GitHub made $TAG the latest release, which moves the update feed: mark the app's own release Latest again on GitHub now"
  print "  the latest release is still ${latest:-none (no app release yet)}"
  if (( feed_before )); then
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 60 -o "$WORK/feed-after.json" "$FEED_URL" \
      && cmp -s "$WORK/feed-before.json" "$WORK/feed-after.json" \
      || die "the update feed $FEED_URL changed while the pack was published: check the latest release on GitHub"
    print "  the update feed is unchanged, byte for byte"
  fi
  live_ok=0
  for attempt in 1 2 3 4 5 6; do
    if curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 300 -o "$WORK/live.zip" "$PACK_URL" && cmp -s "$WORK/live.zip" "$ZIP"; then
      live_ok=1
      break
    fi
    print "  not yet (try $attempt of 6); asking again in 10 s"
    sleep 10
  done
  (( live_ok )) || die "$TAG is published, but $PACK_URL doesn't serve this pack yet: check the release on GitHub (the pin isn't written; the files are in $OUT)"
  print "  $PACK_URL serves this pack, byte for byte"
fi

if (( ! DRY_RUN )); then
  step "Pinning the pack in Sources/VeloDiveShared/VoicePackPin.swift"
  pin_swift="$ROOT/Sources/VeloDiveShared/VoicePackPin.swift"
  header=$(sed -n '/^enum VoicePackPin {/q;p' "$pin_swift")
  {
    print -r -- "$header"
    print
    print "enum VoicePackPin {"
    print "    static let version = $PACK_VERSION"
    print "    static let url = \"$PACK_URL\""
    print "    static let length = $LENGTH"
    print "    static let sha256 = \"$SHA\""
    print "    static let signature = \"$SIGNATURE\""
    print "    static let modelSHA256 = \"$MODEL_SHA\""
    print "    static let team = \"$TRUSTED_TEAM\""
    print "}"
  } > "$WORK/VoicePackPin.swift"
  mv "$WORK/VoicePackPin.swift" "$pin_swift"
  print "  pack $PACK_VERSION, $LENGTH bytes, SHA-256 $SHA"
fi

FINISHED=1
step "Done in $(minutes $(( SECONDS - STARTED )))"
print "  $OUT"
print "    $PACK_NAME ($LENGTH bytes)"
print "    voice-pack.pin (what the app is pinned to)"
print "  the full app was $(( FULL_SIZE / 1024 )) MB; the slim app is that less the $(du -sh "$PACK_DIR" | awk '{ print $1 }') engine"
if (( DRY_RUN )); then
  print "\nDry run done: signed with throwaway update keys and no Developer ID, never to be published. To try it in a debug build:"
  print "  (cd \"$OUT\" && python3 -m http.server 8765 --bind 127.0.0.1) &"
  print "  VELODIVE_VOICE_PACK_PIN=\"$PIN\" VELODIVE_VOICE_PACK_URL=http://127.0.0.1:8765/$PACK_NAME \\"
  print "    VELODIVE_VOICE_PACK_ROOT=<an empty folder> build/VeloDive.app/Contents/MacOS/VeloDive --install-voice-pack"
elif (( PUBLISH )); then
  print "\nVoice pack $PACK_VERSION is published: https://github.com/$REPO/releases/tag/$TAG"
  print "Commit Sources/VeloDiveShared/VoicePackPin.swift and push it; the next scripts/release.sh ships the slim app pinned to it."
else
  print "\nVoice pack $PACK_VERSION is made, signed and pinned, but not published. Publish these very files (the pin matches them) with:"
  print "  gh release create $TAG --repo $REPO --prerelease --latest=false --title \"VeloDive voice pack $PACK_VERSION\" --notes \"Voice engine for Only Listen to My Voice\" \"$ZIP\""
  print "then commit Sources/VeloDiveShared/VoicePackPin.swift and push it before scripts/release.sh."
fi
