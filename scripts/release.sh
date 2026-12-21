#!/bin/zsh
# Makes a VeloDive release and publishes it on GitHub, where installed copies look for updates (adapted from
# YummyOrange's Tools/updates/release.sh):
#
#   VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh               a real release: built, signed with Developer ID and
#                                                                 notarized by Xcode, checked, published as v1.0.0
#   VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh --no-publish  the same, but nothing goes to GitHub: the release's
#                                                                 files stay in the folder it prints
#   VERSION=1.0.0 BUILD_NUMBER=2 scripts/release.sh --dry-run     everything on this Mac, quickly: throwaway update keys
#                                                                 (never the release key), no Xcode, no notarization,
#                                                                 no network, nothing published
#
# scripts/updates/release-identity pins the team (TEAM_ID), the update keys (UPDATE_PUBLIC_KEY) and the feed's address
# (FEED_URL, https://github.com/<owner>/<repo>/releases/latest/download/appcast.json, which names the repository). A
# real release refuses anything else, reads the release already published (gh release download) to check its build
# is higher and that the copies out there trust this release's team and key, and refuses a tag that exists.
#
# Steps: scripts/build.sh (universal, ad hoc with the hardened runtime and Resources/VeloDive.entitlements, built in a
# temporary folder so build/VeloDive.app stays as it is); Xcode signs it with the team's cloud-managed Developer ID
# certificate and has Apple notarize it (xcodebuild -exportArchive, then -exportNotarizedApp every 30 s), and hands it
# back stapled; the checks Gatekeeper and installed copies make (Developer ID of the pinned team on every piece of
# code, com.velodive.mac, the hardened runtime, the microphone entitlement, a secure timestamp, the stapled ticket,
# spctl's "Notarized Developer ID"); VeloDive-<version>-<build>.zip (ditto --keepParent, the update); VeloDive.dmg
# (the app and an Applications link; checked mounted from a quarantined copy, as a download arrives); the ZIP and then
# the feed signed with the update key; the whole release read by VeloDive's own updater code as an installed copy
# would (VeloDive --check-update-release); then a draft GitHub release v<version> at the commit that was built, with
# the ZIP, VeloDive.dmg, appcast.json and appcast.json.sig, published and marked latest only once every file is up;
# last, the live feed address must serve exactly this appcast.json and its signature.
#
# A dry run instead signs the ad-hoc app again with this Mac's own Apple Development identity (when it has one),
# standing in for Xcode, so the same checks run against a team signature.
#
# The release is the slim app (build.sh with VELODIVE_VOICE_PACK=0): the engine behind "Only Listen to My Voice" is the
# voice pack, which installed copies download once from the GitHub release voicepack-<n> that
# Sources/VeloDiveShared/VoicePackPin.swift pins (made and published with scripts/make-voice-pack.sh --publish). A real
# release refuses to start unless that pin is complete and the pack's file is on GitHub at its pinned length (a HEAD
# request); --no-publish and --dry-run only say how it stands. The signing, notarizing and checking steps live in
# scripts/updates/release-common.zsh, which make-voice-pack.sh uses too.
#
# Needs for a real release: Xcode at /Applications/Xcode.app (or XCODE_DEVELOPER_DIR) signed in to the team's account,
# this Mac unlocked while it runs, gh signed in (gh auth login) with access to the repository, a clean working tree
# whose commit is pushed, and the private update key (UPDATE_PRIVATE_KEY, default ~/.velodive/update-signing-key) with
# its passphrase (UPDATE_KEY_PASSPHRASE, or asked for once on the terminal).
#
# Optional: RELEASE_NOTES (a few lines the update alert and the release page show), MINIMUM_SYSTEM_VERSION (default
# 10.15), NOTARY_TIMEOUT_MINUTES (how long to wait for Apple's notary service; default 120).
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"

source "$ROOT/scripts/updates/release-common.zsh"
die() { print -u2 -- "release.sh: $*"; exit 1 }
step() { print -- "\n==> $*" }

DRY_RUN=0
NO_PUBLISH=0
while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --no-publish) NO_PUBLISH=1 ;;
    -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done
(( DRY_RUN && NO_PUBLISH )) && die "--dry-run already publishes nothing: use one of --dry-run and --no-publish"
PUBLISH=$(( ! DRY_RUN && ! NO_PUBLISH ))
MODE_NAME=release
(( DRY_RUN )) && MODE_NAME=dry-run
(( NO_PUBLISH )) && MODE_NAME=no-publish
BUNDLE_ID=com.velodive.mac

VERSION="${VERSION:-}"
BUILD_NUMBER="${BUILD_NUMBER:-}"
is_version "$VERSION" || die "set VERSION, up to three numbers joined by dots (got '$VERSION')"
is_version "$BUILD_NUMBER" || die "set BUILD_NUMBER, up to three numbers joined by dots (got '$BUILD_NUMBER')"
RELEASE_NOTES="${RELEASE_NOTES:-}"
MINIMUM_SYSTEM_VERSION="${MINIMUM_SYSTEM_VERSION:-10.15}"
is_version "$MINIMUM_SYSTEM_VERSION" || die "MINIMUM_SYSTEM_VERSION must be a version such as 10.15"
NOTARY_TIMEOUT_MINUTES="${NOTARY_TIMEOUT_MINUTES:-120}"
[[ "$NOTARY_TIMEOUT_MINUTES" =~ '^[0-9]{1,4}$' ]] && (( NOTARY_TIMEOUT_MINUTES > 0 )) \
  || die "NOTARY_TIMEOUT_MINUTES must be a number of minutes (got '$NOTARY_TIMEOUT_MINUTES')"
(( DRY_RUN )) && [[ -n "${UPDATE_PRIVATE_KEY:-}" ]] \
  && die "--dry-run signs with throwaway update keys only: unset UPDATE_PRIVATE_KEY"
UPDATE_PRIVATE_KEY="${UPDATE_PRIVATE_KEY:-$HOME/.velodive/update-signing-key}"

# scripts/updates/release-identity (release-common.zsh): PINNED_TEAM, PINNED_KEYS, PINNED_FEED and REPO.
read_release_identity
FEED_URL="$PINNED_FEED"
TAG="v$VERSION"
ZIP_NAME="VeloDive-$VERSION-$BUILD_NUMBER.zip"
ZIP_URL="https://github.com/$REPO/releases/download/$TAG/$ZIP_NAME"
NOTES_URL="https://github.com/$REPO/releases/tag/$TAG"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/velodive-release-work.XXXXXX")
# The release's files, outside the project (it sits in an iCloud-synced Desktop). Kept when the run succeeds.
OUT=$(mktemp -d "${TMPDIR:-/tmp}/velodive-$MODE_NAME-$VERSION-$BUILD_NUMBER.XXXXXX")
OUT="${OUT:A}"
MOUNTED=""
FINISHED=0
# xcodebuild writes its distribution logs, which hold the Apple Account's session tokens, into this user's own
# temporary folder whatever TMPDIR says: each is deleted as soon as its call ends, and any left by a release cut short
# are swept up on the way out.
XCODE_USER_TMP=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
XCODE_USER_TMP="${XCODE_USER_TMP%/}"
: > "$WORK/.started"
cleanup() {
  [[ -n "$MOUNTED" ]] && hdiutil detach -quiet -force "$MOUNTED" 2>/dev/null
  sweep_xcode_logs
  rm -rf "$WORK"
  (( FINISHED )) || rm -rf "$OUT"
}
trap cleanup EXIT

step "VeloDive $VERSION (build $BUILD_NUMBER): $MODE_NAME for $REPO"
print "  feed: $FEED_URL"
print "  update: $ZIP_URL"

# Everything that can be refused without the keychain, Xcode or the key's contents comes first.
if (( ! DRY_RUN )); then
  [[ "$PINNED_TEAM" =~ '^[A-Z0-9]{10}$' ]] || die "scripts/updates/release-identity must pin TEAM_ID, the Developer ID team (10 letters and digits)"
  [[ -n "$PINNED_KEYS" ]] \
    || die "scripts/updates/release-identity pins no UPDATE_PUBLIC_KEY yet: make the key with swift scripts/updates/make-update-keys.swift ~/.velodive/update-signing-key and put its public half there (with a backup key's after a space)"
  check_private_key_location
  command -v gh >/dev/null 2>&1 || die "gh (GitHub's command line tool) is missing"
  gh auth status >/dev/null 2>&1 || die "gh isn't signed in: run gh auth login"
fi
COMMIT=$(git rev-parse HEAD 2>/dev/null || true)
if (( PUBLISH )); then
  # The tag is made at the commit that was built, so the release's source is what it says.
  [[ -n "$COMMIT" ]] || die "this isn't a git checkout"
  [[ -z "$(git status --porcelain)" ]] || die "the working tree has changes that aren't committed: commit them (and push) first, so the release's tag matches what is built"
  git fetch --quiet origin || die "couldn't reach origin to check that $COMMIT is pushed"
  [[ -n "$(git branch -r --contains "$COMMIT" 2>/dev/null)" ]] || die "commit $COMMIT isn't pushed: push it first, so $TAG can point at it"
  if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
    die "the tag $TAG already exists on GitHub: a release is made once per version"
  fi
fi
if (( ! DRY_RUN )); then
  out=$(gh release view "$TAG" --repo "$REPO" 2>&1) && die "a release $TAG already exists on $REPO"
  [[ "$out" == *"release not found"* ]] || die "couldn't ask GitHub whether $TAG exists: $out"
fi

# The voice pack this release is pinned to (release-common.zsh reads VoicePackPin.swift): installed copies download it
# when Only Listen to My Voice is turned on, so a release goes out only once it is on GitHub.
read_voice_pack_pin
PACK_NAME="VeloDive-VoicePack-$PIN_VERSION.zip"
PACK_URL="https://github.com/$REPO/releases/download/voicepack-$PIN_VERSION/$PACK_NAME"
step "Voice pack $PIN_VERSION (Only Listen to My Voice)"
PACK_PINNED=0
[[ "$PIN_VERSION" =~ '^[1-9][0-9]{0,5}$' && "$PIN_URL" == "$PACK_URL" && "$PIN_LENGTH" =~ '^[1-9][0-9]{0,9}$' \
   && "$PIN_SHA256" =~ '^[0-9a-f]{64}$' && "$PIN_SIGNATURE" =~ '^[A-Za-z0-9+/]{86}==$' && "$PIN_MODEL_SHA256" =~ '^[0-9a-f]{64}$' \
   && "$PIN_TEAM" == "$PINNED_TEAM" ]] && PACK_PINNED=1
if (( PUBLISH )); then
  (( PACK_PINNED )) || die "Sources/VeloDiveShared/VoicePackPin.swift pins no complete voice pack of $REPO and team $PINNED_TEAM: make and publish one with PACK_VERSION=$PIN_VERSION scripts/make-voice-pack.sh --publish, commit the pin it writes, then release"
  headers=$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSIL --max-time 30 "$PACK_URL" 2>&1) \
    || die "the pinned voice pack isn't on GitHub ($PACK_URL): publish it first (PACK_VERSION=$PIN_VERSION scripts/make-voice-pack.sh --publish), or installed copies couldn't download it"
  pack_length=$(print -r -- "$headers" | tr -d '\r' | awk 'tolower($1) == "content-length:" { n = $2 } END { print n }')
  [[ "$pack_length" == "$PIN_LENGTH" ]] || die "the voice pack on GitHub is ${pack_length:-of unknown length} bytes, not the pinned $PIN_LENGTH ($PACK_URL)"
  print "  on GitHub: $PACK_URL ($pack_length bytes, as pinned)"
elif (( PACK_PINNED )); then
  print "  pinned: $PACK_URL ($PIN_LENGTH bytes); not looked up on GitHub ($MODE_NAME)"
else
  print "  VoicePackPin.swift pins no complete voice pack yet: a real release refuses until one is made and published"
fi

# The release already published: installed copies trust its team and its keys, so this one must be made with them, and
# its build must be higher. A dry run stays off the network, so the published build doesn't bound it.
PUBLISHED_KEYS=""
PUBLISHED_BUILD=""
if (( ! DRY_RUN )); then
  step "Reading the release published on GitHub"
  mkdir -p "$WORK/published"
  rc=0
  out=$(gh release download --repo "$REPO" --pattern appcast.json --dir "$WORK/published" 2>&1) || rc=$?
  if (( rc != 0 )); then
    [[ "$out" == *"release not found"* ]] || die "couldn't read the latest release of $REPO: $out"
    print "  none yet: this is the first release, so installed copies are none and the pinned keys are the ones to use"
  else
    feed="$WORK/published/appcast.json"
    PUBLISHED_BUILD=$(plutil -extract build raw -o - "$feed" 2>/dev/null || true)
    published_version=$(plutil -extract version raw -o - "$feed" 2>/dev/null || true)
    published_url=$(plutil -extract url raw -o - "$feed" 2>/dev/null || true)
    is_version "$PUBLISHED_BUILD" || die "the published appcast.json has no build number ('$PUBLISHED_BUILD')"
    print "  VeloDive $published_version (build $PUBLISHED_BUILD)"
    version_gt "$BUILD_NUMBER" "$PUBLISHED_BUILD" || die "BUILD_NUMBER $BUILD_NUMBER isn't higher than the published build $PUBLISHED_BUILD"
    rest="${published_url#https://github.com/$REPO/releases/download/}"
    published_tag="${rest%%/*}" published_name="${rest#*/}"
    [[ "$rest" != "$published_url" && "$published_name" == VeloDive-*.zip && "$published_name" != */* ]] \
      || die "the published feed's url ('$published_url') isn't a ZIP of a release of $REPO, so what installed copies trust can't be read"
    out=$(gh release download "$published_tag" --repo "$REPO" --pattern "$published_name" --dir "$WORK/published" 2>&1) \
      || die "couldn't download the published release's $published_name: $out"
    ditto -x -k "$WORK/published/$published_name" "$WORK/published/app" || die "the published release doesn't unpack"
    published_app="$WORK/published/app/VeloDive.app"
    [[ -d "$published_app" ]] || die "the published release has no VeloDive.app"
    PUBLISHED_KEYS=$(normalize_keys "$(plist_value "$published_app/Contents/Info.plist" VDUpdatePublicKey)")
    published_team=$(codesign -dvvv "$published_app" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')
    [[ "$published_team" == "$PINNED_TEAM" ]] \
      || die "the published release is signed by team ${published_team:-none}, not the pinned $PINNED_TEAM, so its copies would refuse this release"
    [[ -n "$PUBLISHED_KEYS" ]] && lists_share "$PUBLISHED_KEYS" "$PINNED_KEYS" \
      || die "the published release trusts none of the update keys pinned in scripts/updates/release-identity (it trusts ${PUBLISHED_KEYS:-none}), so its copies would refuse this release"
    print "  signed by team $published_team; trusts ${PUBLISHED_KEYS}"
  fi
fi

if (( DRY_RUN )); then
  step "Dry run: no Xcode, no notarization, no network, nothing published"
  [[ -z "$PINNED_KEYS" ]] && print "  (scripts/updates/release-identity pins no UPDATE_PUBLIC_KEY yet: a real release needs it)"
else
  # Xcode signs (cloud-managed Developer ID) and notarizes (its Apple Account): release-common.zsh's find_xcode.
  find_xcode
fi

if (( DRY_RUN )); then
  UPDATE_PRIVATE_KEY="$WORK/keys/update-signing-key"
  UPDATE_PUBLIC_KEY=$(swift scripts/updates/make-update-keys.swift --no-passphrase "$UPDATE_PRIVATE_KEY" 2>/dev/null) \
    || die "couldn't make throwaway update keys"
  print "Throwaway update keys for this dry run (public key $UPDATE_PUBLIC_KEY)"
  TRUSTED_KEYS="$UPDATE_PUBLIC_KEY"
else
  UPDATE_PUBLIC_KEY="$PINNED_KEYS"
  read_update_key_passphrase
  # What the copies out there trust: the published release's keys, or (for the first release) the pinned ones.
  TRUSTED_KEYS="${PUBLISHED_KEYS:-$PINNED_KEYS}"
fi

check_private_key_trusted

RELEASE_STARTED=$SECONDS
step "Building VeloDive $VERSION ($BUILD_NUMBER): universal, ad hoc with the hardened runtime"
VELODIVE_VERSION="$VERSION" VELODIVE_BUILD="$BUILD_NUMBER" VELODIVE_FEED_URL="$FEED_URL" \
  VELODIVE_UPDATE_PUBLIC_KEY="$UPDATE_PUBLIC_KEY" VELODIVE_ALLOW_UNPINNED_KEY="$DRY_RUN" \
  VELODIVE_SIGN_IDENTITY=- VELODIVE_HARDENED=1 VELODIVE_VOICE_PACK=0 VELODIVE_OUT_DIR="$WORK/build" scripts/build.sh 2>&1 | sed 's/^/  | /'
APP="$WORK/build/VeloDive.app"
[[ -d "$APP" ]] || die "build.sh made no VeloDive.app"
[[ ! -e "$APP/Contents/Frameworks/voice" && ! -e "$APP/Contents/Resources/Voice" ]] \
  || die "the app has the voice engine inside: a release is the slim app, and the engine is the voice pack"
print "  slim: no voice engine inside ($(du -sh "$APP" | awk '{ print $1 }'))"
xattr -cr "$APP"

# check_info, check_entitlements and check_code: release-common.zsh.
step "Checking the app's signature and Info.plist"
codesign --verify --deep --strict "$APP" || die "the app's signature doesn't verify"
details=$(codesign -dvvv "$APP" 2>&1)
check_info "$APP"
print -r -- "$details" | grep -q 'flags=.*runtime' || die "the app isn't signed with the hardened runtime"
print -r -- "$details" | grep -q '^Signature=adhoc' || die "the app for Xcode should be signed ad hoc"
print -r -- "$details" | grep -qx "Identifier=$BUNDLE_ID" || die "the app's signature isn't for $BUNDLE_ID"
check_entitlements "$APP"
check_code "$APP" "" 0
print "  ad hoc with the hardened runtime: Developer ID signing comes next"
TEAM=""

# xcode_sign_and_notarize and verify_notarized: release-common.zsh.
if (( DRY_RUN )); then
  # Stands in for Xcode (release-common.zsh): this Mac's own identity signs the app again, so the team checks have a team.
  dry_run_sign_like_xcode
  step "Notarizing and stapling: skipped (dry run)"
else
  step "Signing with Developer ID and notarizing with Xcode"
  xcode_sign_and_notarize
  step "Checking the notarized app as Gatekeeper and installed copies will"
  verify_notarized "$APP"
  check_entitlements "$APP"
  check_code "$APP" "$PINNED_TEAM" 1
fi
# The team installed copies trust: the pinned one (a dry run: whoever signed it here, which proves less).
TRUSTED_TEAM="$PINNED_TEAM"
(( DRY_RUN )) && TRUSTED_TEAM="$TEAM"

step "Zipping the update"
# The build is in the name: a re-release of the same version with a higher build never reuses an address that caches
# and the previous feed point at.
ZIP="$WORK/$ZIP_NAME"
ditto -c -k --keepParent "$APP" "$ZIP"
print "  $ZIP_NAME ($(stat -f %z "$ZIP") bytes)"

step "Building VeloDive.dmg"
DMG="$WORK/VeloDive.dmg"
mkdir -p "$WORK/dmg"
ditto "$APP" "$WORK/dmg/VeloDive.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname VeloDive -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO -ov "$DMG"
hdiutil verify -quiet "$DMG"
print "  not signed: a disk image is signed only with a Developer ID key on this Mac. It holds the$( (( DRY_RUN )) || print -n ' notarized') app$( (( DRY_RUN )) || print -n ' with its ticket stapled')."

# The disk image as a download arrives: a copy marked as downloaded (quarantined), mounted read-only (its files are
# quarantined too). The app in it must be the one checked above, and Gatekeeper must accept it as notarized there.
step "Checking the app in the disk image as a download would arrive"
cp "$DMG" "$WORK/downloaded.dmg"
xattr -w com.apple.quarantine "0083;$(printf %x "$(date +%s)");release.sh;$(uuidgen)" "$WORK/downloaded.dmg"
mkdir -p "$WORK/mnt"
if diskutil image attach --help >/dev/null 2>&1; then
  diskutil image attach --readOnly --nobrowse --mountPoint "$WORK/mnt" "$WORK/downloaded.dmg" >/dev/null || die "the disk image doesn't mount"
else
  hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$WORK/mnt" "$WORK/downloaded.dmg" || die "the disk image doesn't mount"
fi
MOUNTED="$WORK/mnt"
[[ -d "$WORK/mnt/VeloDive.app" && "$(readlink "$WORK/mnt/Applications")" == /Applications ]] \
  || die "the disk image doesn't hold VeloDive.app and the Applications link"
mount | grep -F " on ${WORK:A}/mnt (" | grep -q quarantine && print "  mounted with its files quarantined, as a downloaded image is"
cdhash() { codesign -dvvv "$1" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}' }
[[ "$(cdhash "$WORK/mnt/VeloDive.app")" == "$(cdhash "$APP")" ]] && diff -rq "$WORK/mnt/VeloDive.app" "$APP" >/dev/null \
  || die "the app in the disk image isn't the one checked above"
print "  the app in it is the one checked above (CDHash $(cdhash "$APP"))"
if (( ! DRY_RUN )); then
  xcrun stapler validate "$WORK/mnt/VeloDive.app" >/dev/null || die "the app in the disk image has no valid stapled ticket"
  spctl --assess --type execute --verbose=4 "$WORK/mnt/VeloDive.app" > "$WORK/spctl-mounted.txt" 2>&1 || true
  sed 's/^/  app in the disk image: /' "$WORK/spctl-mounted.txt"
  grep -q ': accepted$' "$WORK/spctl-mounted.txt" && grep -qx 'source=Notarized Developer ID' "$WORK/spctl-mounted.txt" \
    || die "Gatekeeper doesn't accept the app in the disk image as notarized"
fi
hdiutil detach -quiet "$WORK/mnt" || hdiutil detach -quiet -force "$WORK/mnt"
MOUNTED=""

step "Signing the update with the update key"
signed=$(swift scripts/updates/sign-update.swift --public-key "$UPDATE_PUBLIC_KEY" "$UPDATE_PRIVATE_KEY" "$ZIP") || die "signing the update failed"
SHA=$(print -r -- "$signed" | awk '$1=="sha256"{print $2}')
LENGTH=$(print -r -- "$signed" | awk '$1=="length"{print $2}')
SIGNATURE=$(print -r -- "$signed" | awk '$1=="signature"{print $2}')
[[ -n "$SHA" && -n "$LENGTH" && -n "$SIGNATURE" ]] || die "sign-update printed something unexpected"
print -r -- "$signed" | sed 's/^/  /'

step "Writing the feed and its signature"
cp "$ZIP" "$OUT/$ZIP_NAME"
cp "$DMG" "$OUT/VeloDive.dmg"
swift scripts/updates/make-appcast.swift --version "$VERSION" --build "$BUILD_NUMBER" --minimum-system "$MINIMUM_SYSTEM_VERSION" \
  --url "$ZIP_URL" --length "$LENGTH" --sha256 "$SHA" --signature "$SIGNATURE" \
  --notes-url "$NOTES_URL" --notes "$RELEASE_NOTES" "$OUT/appcast.json" >/dev/null || die "make-appcast refused the feed"
# The feed's own signature (of its exact bytes): installed copies read the feed only once it checks out.
feed_signed=$(swift scripts/updates/sign-update.swift --public-key "$UPDATE_PUBLIC_KEY" "$UPDATE_PRIVATE_KEY" "$OUT/appcast.json") \
  || die "signing the feed failed"
print -r -- "$feed_signed" | awk '$1=="signature"{print $2}' > "$OUT/appcast.json.sig"
[[ -s "$OUT/appcast.json.sig" ]] || die "sign-update printed no signature for the feed"
# The release page's text (not one of the release's files).
if [[ -n "$RELEASE_NOTES" ]]; then
  print -r -- "$RELEASE_NOTES" > "$OUT/release-notes.md"
else
  print -r -- "VeloDive $VERSION (build $BUILD_NUMBER). Download VeloDive.dmg, open it and drag VeloDive to Applications. Installed copies update themselves." > "$OUT/release-notes.md"
fi
sed 's/^/  /' "$OUT/appcast.json"

step "Checking the release with VeloDive's own updater code, as an installed copy would"
build_check_binary
adhoc=0; [[ -z "$TRUSTED_TEAM" ]] && adhoc=1
developer_id=$(( ! DRY_RUN ))
check=$(VD_RELEASE_PUBLIC_KEY="$TRUSTED_KEYS" VD_RELEASE_FEED_URL="$FEED_URL" VD_RELEASE_TEAM="$TRUSTED_TEAM" \
  VD_RELEASE_ALLOW_ADHOC=$adhoc VD_RELEASE_DEVELOPER_ID=$developer_id VD_RELEASE_INSTALLED_BUILD="${PUBLISHED_BUILD:-0}" \
  "$CHECK_BIN" --check-update-release "$OUT" 2>&1) || { print -u2 -- "$check"; die "VeloDive's updater refuses this release" }
print -r -- "$check" | sed 's/^/  /'
[[ "$check" == PASS* ]] || die "VeloDive's updater refuses this release"

RELEASE_FILES=("$OUT/$ZIP_NAME" "$OUT/VeloDive.dmg" "$OUT/appcast.json" "$OUT/appcast.json.sig")
if (( PUBLISH )); then
  step "Publishing $TAG on GitHub ($REPO)"
  # A draft first: nothing is visible (and the feed address still serves the previous release) until every file is
  # up; then one edit publishes it and makes it the latest, which moves the feed address to it.
  gh release create "$TAG" --repo "$REPO" --draft --title "VeloDive $VERSION" --notes-file "$OUT/release-notes.md" \
    --target "$COMMIT" "${RELEASE_FILES[@]}" \
    || die "couldn't create the draft release $TAG. If a draft was made, it is invisible: delete it on GitHub (or with gh release delete $TAG --repo $REPO) and run release.sh again"
  gh release edit "$TAG" --repo "$REPO" --draft=false --latest \
    || die "the draft release $TAG has every file, but couldn't be published: publish it on GitHub, marked Latest"
  step "Checking that $FEED_URL now serves this release"
  live_ok=0
  for attempt in 1 2 3 4 5 6; do
    if curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 60 -o "$WORK/live-appcast.json" "$FEED_URL" \
       && curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --max-time 60 -o "$WORK/live-appcast.json.sig" "$FEED_URL.sig" \
       && cmp -s "$WORK/live-appcast.json" "$OUT/appcast.json" && cmp -s "$WORK/live-appcast.json.sig" "$OUT/appcast.json.sig"; then
      live_ok=1
      break
    fi
    print "  not yet (try $attempt of 6); asking again in 10 s"
    sleep 10
  done
  (( live_ok )) || die "$TAG is published, but $FEED_URL (or its .sig) doesn't serve this release's files yet. Check on GitHub that $TAG is marked Latest and has appcast.json and appcast.json.sig; the files are in $OUT"
  print "  appcast.json and appcast.json.sig at the feed address are this release's, byte for byte"
fi

FINISHED=1
step "Done in $(minutes $(( SECONDS - RELEASE_STARTED )))"
print "  $OUT"
for f in "${RELEASE_FILES[@]}"; do print "    ${f:t} ($(stat -f %z "$f") bytes)"; done
print "    release-notes.md (the release page's text)"
if (( DRY_RUN )); then
  print "\nDry run done: signed with throwaway update keys and no Developer ID, never to be published."
elif (( NO_PUBLISH )); then
  print "\nVeloDive $VERSION ($BUILD_NUMBER) is signed, notarized and checked, but not published. To publish these files"
  print "as they are, run release.sh again without --no-publish (it makes them afresh), or attach them to a release $TAG."
else
  print "\nVeloDive $VERSION ($BUILD_NUMBER) is published: https://github.com/$REPO/releases/tag/$TAG"
  print "Installed copies find it within an hour."
fi
