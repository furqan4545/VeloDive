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

die() { print -u2 -- "release.sh: $*"; exit 1 }
step() { print -- "\n==> $*" }
minutes() { print -- "$(( $1 / 60 )) min $(( $1 % 60 )) s" }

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

is_version() { [[ "$1" =~ '^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$' ]] }
# True when version $1 is higher than $2 (number by number; missing parts are 0).
version_gt() {
  local -a a b
  a=(${(s:.:)1}) b=(${(s:.:)2})
  local i x y
  for i in 1 2 3; do
    x=${a[i]:-0} y=${b[i]:-0}
    (( x > y )) && return 0
    (( x < y )) && return 1
  done
  return 1
}
# Keys separated by single spaces, so two spellings of the same list compare equal.
normalize_keys() { local -a k; k=(${=${1//,/ }}); print -r -- "${(j: :)k}" }
# True when key $1 is in the list $2; when lists $1 and $2 share a key.
key_in() { local k; for k in ${=2}; do [[ "$k" == "$1" ]] && return 0; done; return 1 }
lists_share() { local k; for k in ${=1}; do key_in "$k" "$2" && return 0; done; return 1 }
# True when path $1 (which need not exist) is inside folder $2: some existing folder above it is $2 itself, compared by
# device and inode, so letter case and Unicode spelling can't hide it.
is_inside() {
  local p="${1:A}" target
  [[ -d "$2" ]] || return 1
  target=$(stat -f '%d:%i' "$2") || return 1
  while true; do
    if [[ -e "$p" && "$(stat -f '%d:%i' "$p")" == "$target" ]]; then return 0; fi
    [[ "$p" == / ]] && return 1
    p="${p:h}"
  done
}
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true }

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

# scripts/updates/release-identity: KEY=value lines, read here (nothing in it is run).
PINNED_TEAM="" PINNED_KEYS="" PINNED_FEED=""
IDENTITY_FILE="$ROOT/scripts/updates/release-identity"
[[ -f "$IDENTITY_FILE" ]] || die "scripts/updates/release-identity is missing"
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  case "$line" in
    TEAM_ID=*) PINNED_TEAM="${line#TEAM_ID=}" ;;
    UPDATE_PUBLIC_KEY=*) PINNED_KEYS="${line#UPDATE_PUBLIC_KEY=}" ;;
    FEED_URL=*) PINNED_FEED="${line#FEED_URL=}" ;;
  esac
done < "$IDENTITY_FILE"
PINNED_KEYS=$(normalize_keys "$PINNED_KEYS")
# The feed's address is built into every copy for good: the latest GitHub release's appcast.json.
[[ "$PINNED_FEED" =~ '^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/releases/latest/download/appcast\.json$' ]] \
  || die "FEED_URL in scripts/updates/release-identity must be https://github.com/<owner>/<repo>/releases/latest/download/appcast.json (got '$PINNED_FEED')"
REPO="${match[1]}/${match[2]}"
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
  if [[ -n "$XCODE_USER_TMP" && -d "$XCODE_USER_TMP" && -f "$WORK/.started" ]]; then
    find "$XCODE_USER_TMP" -maxdepth 1 \( -name 'VeloDive_*.xcdistributionlogs' -o -name 'XcodeDistPipeline.~~~*' \) \
      -newer "$WORK/.started" -exec rm -rf {} + 2>/dev/null
  fi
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
  UPDATE_PRIVATE_KEY="${UPDATE_PRIVATE_KEY/#\~/$HOME}"
  # Never where it would be committed, published or synced sooner or later.
  for place in "$ROOT" "$HOME/Desktop" "$HOME/Documents" "$HOME/Library/Mobile Documents"; do
    is_inside "$UPDATE_PRIVATE_KEY" "$place" \
      && die "the private key must not be inside $place (committed, published or synced sooner or later): keep it in ~/.velodive, or off this Mac"
  done
  [[ -f "$UPDATE_PRIVATE_KEY" ]] || die "no private key at $UPDATE_PRIVATE_KEY (set UPDATE_PRIVATE_KEY)"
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
  # Xcode signs (cloud-managed Developer ID) and notarizes (its Apple Account). build.sh signs ad hoc with the hardened
  # runtime, which Xcode keeps when it puts its Developer ID signature on. The active developer folder may be the
  # Command Line Tools, so xcodebuild runs with DEVELOPER_DIR set to Xcode's.
  XCODE_DEV="${XCODE_DEVELOPER_DIR:-}"
  if [[ -z "$XCODE_DEV" ]]; then
    XCODE_DEV=$(xcode-select -p 2>/dev/null || true)
    [[ -x "$XCODE_DEV/usr/bin/xcodebuild" && "$XCODE_DEV" == */Contents/Developer ]] || XCODE_DEV=/Applications/Xcode.app/Contents/Developer
  fi
  [[ -x "$XCODE_DEV/usr/bin/xcodebuild" ]] \
    || die "Xcode isn't at ${XCODE_DEV%/Contents/Developer}: install it, sign in to the team's account, or set XCODE_DEVELOPER_DIR (…/Xcode.app/Contents/Developer)"
  xcrun --find stapler >/dev/null 2>&1 || die "stapler is missing (install Xcode or its command line tools)"
  step "Checking Xcode"
  print "  $(DEVELOPER_DIR="$XCODE_DEV" "$XCODE_DEV/usr/bin/xcodebuild" -version 2>/dev/null | tr '\n' ' ')(${XCODE_DEV%/Contents/Developer})"
  # Xcode keeps its Apple Account where it can be read only while this Mac is unlocked: locked, it signs and uploads
  # nothing ("No Accounts").
  if ioreg -n Root -d1 -a 2>/dev/null | grep -A1 CGSSessionScreenIsLocked | grep -q '<true/>'; then
    die "this Mac's screen is locked, and Xcode can reach its Apple Account only while it is unlocked: unlock it and run release.sh again (keep it unlocked until Apple has notarized the app)"
  fi
  # Keep the display awake while this runs, so an idle lock doesn't cut Xcode off from the account.
  caffeinate -d -i -w $$ &!
fi

if (( DRY_RUN )); then
  UPDATE_PRIVATE_KEY="$WORK/keys/update-signing-key"
  UPDATE_PUBLIC_KEY=$(swift scripts/updates/make-update-keys.swift --no-passphrase "$UPDATE_PRIVATE_KEY" 2>/dev/null) \
    || die "couldn't make throwaway update keys"
  print "Throwaway update keys for this dry run (public key $UPDATE_PUBLIC_KEY)"
  TRUSTED_KEYS="$UPDATE_PUBLIC_KEY"
else
  UPDATE_PUBLIC_KEY="$PINNED_KEYS"
  if [[ "$(head -1 "$UPDATE_PRIVATE_KEY")" == "velodive-update-key 2" && -z "${UPDATE_KEY_PASSPHRASE:-}" ]]; then
    # The login keychain first (service velodive-update-key, account release; save it once with
    # security add-generic-password -s velodive-update-key -a release -w), else ask on the terminal.
    UPDATE_KEY_PASSPHRASE=$(security find-generic-password -s velodive-update-key -a release -w 2>/dev/null) || UPDATE_KEY_PASSPHRASE=""
    if [[ -n "$UPDATE_KEY_PASSPHRASE" ]]; then
      print "Passphrase for $UPDATE_PRIVATE_KEY: from the login keychain (velodive-update-key)"
    else
      read -rs "UPDATE_KEY_PASSPHRASE?Passphrase for $UPDATE_PRIVATE_KEY: " < /dev/tty || die "no passphrase for the encrypted private key"
      print
    fi
  fi
  export UPDATE_KEY_PASSPHRASE="${UPDATE_KEY_PASSPHRASE:-}"
  # What the copies out there trust: the published release's keys, or (for the first release) the pinned ones.
  TRUSTED_KEYS="${PUBLISHED_KEYS:-$PINNED_KEYS}"
fi

step "Checking that the private key is one of the update keys installed copies trust"
print -n "VeloDive" > "$WORK/probe"
swift scripts/updates/sign-update.swift --public-key "$UPDATE_PUBLIC_KEY" "$UPDATE_PRIVATE_KEY" "$WORK/probe" >/dev/null \
  || die "the private key isn't one of UPDATE_PUBLIC_KEY's keys (or its passphrase is wrong)"
swift scripts/updates/sign-update.swift --public-key "$TRUSTED_KEYS" "$UPDATE_PRIVATE_KEY" "$WORK/probe" >/dev/null \
  || die "installed copies don't trust this private key (they trust $TRUSTED_KEYS)"
print "  yes"

RELEASE_STARTED=$SECONDS
step "Building VeloDive $VERSION ($BUILD_NUMBER): universal, ad hoc with the hardened runtime"
VELODIVE_VERSION="$VERSION" VELODIVE_BUILD="$BUILD_NUMBER" VELODIVE_FEED_URL="$FEED_URL" \
  VELODIVE_UPDATE_PUBLIC_KEY="$UPDATE_PUBLIC_KEY" VELODIVE_ALLOW_UNPINNED_KEY="$DRY_RUN" \
  VELODIVE_SIGN_IDENTITY=- VELODIVE_HARDENED=1 VELODIVE_OUT_DIR="$WORK/build" scripts/build.sh 2>&1 | sed 's/^/  | /'
APP="$WORK/build/VeloDive.app"
[[ -d "$APP" ]] || die "build.sh made no VeloDive.app"
xattr -cr "$APP"

# The Info.plist values this release must carry, in the app at $1.
check_info() {
  local p="$1/Contents/Info.plist" minimum
  [[ "$(plist_value "$p" CFBundleIdentifier)" == "$BUNDLE_ID" ]] || die "${1:t} isn't $BUNDLE_ID"
  [[ "$(plist_value "$p" CFBundleVersion)" == "$BUILD_NUMBER" ]] || die "${1:t} has the wrong build number"
  [[ "$(plist_value "$p" CFBundleShortVersionString)" == "$VERSION" ]] || die "${1:t} has the wrong version"
  [[ "$(plist_value "$p" VDUpdatePublicKey)" == "$UPDATE_PUBLIC_KEY" ]] || die "${1:t} doesn't carry the update keys"
  [[ "$(plist_value "$p" VDUpdateFeedURL)" == "$FEED_URL" ]] || die "${1:t} doesn't carry the feed address"
  minimum=$(plist_value "$p" LSMinimumSystemVersion)
  version_gt "$minimum" "$MINIMUM_SYSTEM_VERSION" \
    && die "MINIMUM_SYSTEM_VERSION $MINIMUM_SYSTEM_VERSION is below the app's own LSMinimumSystemVersion $minimum"
  return 0
}

# The entitlements a hardened-runtime VeloDive needs, in the app at $1: the microphone, and nothing notarization refuses.
check_entitlements() {
  local ents="$WORK/entitlements-check.plist"
  codesign -d --entitlements - --xml "$1" > "$ents" 2>/dev/null || die "couldn't read ${1:t}'s entitlements"
  [[ "$(plist_value "$ents" com.apple.security.device.audio-input)" == true ]] \
    || die "${1:t} lacks com.apple.security.device.audio-input: with the hardened runtime macOS would keep the microphone off"
  [[ "$(plist_value "$ents" com.apple.security.get-task-allow)" != true ]] \
    || die "${1:t} has com.apple.security.get-task-allow, which notarization refuses"
  print "  entitlements: microphone (com.apple.security.device.audio-input), no get-task-allow"
}

# Every piece of code in the app at $1 (the executable and the speech and voice libraries): signed by team $2 (with
# Developer ID and a secure timestamp when $3 is 1), or ad hoc when $2 is empty. Xcode re-signs nested code itself;
# this says whether it reached every library.
check_code() {
  local app=$1 team=$2 devid=$3 f d n=0
  for f in "$app"/Contents/**/*(.N); do
    [[ "$(file -b "$f")" == *Mach-O* ]] || continue
    d=$(codesign -dvvv "$f" 2>&1) || die "${f#$app/} isn't signed"
    if [[ -n "$team" ]]; then
      print -r -- "$d" | grep -qx "TeamIdentifier=$team" \
        || die "${f#$app/} isn't signed by team $team ($(print -r -- "$d" | grep -E '^(Authority|Signature|TeamIdentifier)=' | head -2 | tr '\n' ' '))"
      if (( devid )); then
        print -r -- "$d" | grep -q '^Authority=Developer ID Application: ' || die "${f#$app/} isn't signed with Developer ID"
        print -r -- "$d" | grep -q '^Timestamp=' || die "${f#$app/}'s signature has no secure timestamp"
      fi
    else
      print -r -- "$d" | grep -q '^Signature=adhoc' || die "${f#$app/} isn't signed ad hoc like the rest"
    fi
    codesign --verify --strict "$f" 2>/dev/null || die "${f#$app/}'s signature doesn't verify"
    n=$(( n + 1 ))
  done
  (( n > 1 )) || die "found only $n pieces of code in ${app:t}"
  if [[ -n "$team" ]]; then
    print "  all $n pieces of code are signed by team $team$( (( devid )) && print -n ' with Developer ID and a secure timestamp')"
  else
    print "  all $n pieces of code are signed ad hoc"
  fi
}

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

# xcodebuild from Xcode: xcode <log> <arguments…>. Its output goes to <log>; the distribution-log bundle it reports
# making (it holds the Apple Account's session tokens) is deleted right away, if it is in this user's temporary folder.
xcode() {
  local log=$1 rc=0 b
  shift
  DEVELOPER_DIR="$XCODE_DEV" "$XCODE_DEV/usr/bin/xcodebuild" "$@" > "$log" 2>&1 || rc=$?
  for b in ${(f)"$(sed -nE 's/.*Created bundle at path "([^"]+\.xcdistributionlogs)".*/\1/p' "$log")"}; do
    [[ -n "$b" && -n "$XCODE_USER_TMP" && "${b:A}" == "${XCODE_USER_TMP:A}"/*.xcdistributionlogs ]] && rm -rf -- "$b"
  done
  return $rc
}
# What xcodebuild said, without its log-bundle chatter.
said() { grep -v -e 'xcdistributionlogs' -e '^[[:space:]]*$' "$1" | sed 's/^/  /' || true }

# Xcode signs $APP with the team's cloud-managed Developer ID certificate and uploads it to Apple's notary service
# (xcodebuild -exportArchive, destination upload, on an archive made here), then hands back the notarized app with its
# ticket stapled once Apple has accepted it (xcodebuild -exportNotarizedApp, asked every 30 s). Sets APP to it.
xcode_sign_and_notarize() {
  local archive="$WORK/VeloDive.xcarchive" started=$SECONDS deadline=$(( SECONDS + NOTARY_TIMEOUT_MINUTES * 60 ))
  local answer last="" waited kept
  mkdir -p "$archive/Products/Applications"
  ditto "$APP" "$archive/Products/Applications/VeloDive.app"
  cat > "$archive/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ApplicationProperties</key>
  <dict>
    <key>ApplicationPath</key><string>Applications/VeloDive.app</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>SigningIdentity</key><string>-</string>
    <key>Team</key><string>$PINNED_TEAM</string>
  </dict>
  <key>ArchiveVersion</key><integer>2</integer>
  <key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
  <key>Name</key><string>VeloDive</string>
  <key>SchemeName</key><string>VeloDive</string>
</dict>
</plist>
PLIST
  cat > "$WORK/upload-options.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$PINNED_TEAM</string>
  <key>destination</key><string>upload</string>
</dict>
</plist>
PLIST
  plutil -lint -s "$archive/Info.plist" "$WORK/upload-options.plist" || die "couldn't write the archive for Xcode"
  print "Xcode signs the app with team $PINNED_TEAM's cloud-managed Developer ID certificate and uploads it to Apple's notary service"
  if ! xcode "$WORK/upload.log" -exportArchive -archivePath "$archive" -exportOptionsPlist "$WORK/upload-options.plist" \
       -exportPath "$WORK/upload" -allowProvisioningUpdates; then
    said "$WORK/upload.log" >&2
    if grep -qE 'No Accounts|No signing certificate|missing Xcode-Username' "$WORK/upload.log"; then
      die "Xcode couldn't use its Apple Account to sign or upload. Keep this Mac unlocked while release.sh runs (Xcode reads the account only then), check Xcode › Settings › Accounts shows the team's account signed in (sign in again if it asks), then run release.sh again. Nothing was published."
    fi
    die "Xcode couldn't sign and upload the app, so nothing was published"
  fi
  said "$WORK/upload.log"
  print "Signed and uploaded in $(minutes $(( SECONDS - started ))). Waiting for Apple's notary service (asking every 30 s, for up to $NOTARY_TIMEOUT_MINUTES minutes)"
  while true; do
    rm -rf "$WORK/notarized"
    if xcode "$WORK/poll.log" -exportNotarizedApp -archivePath "$archive" -exportPath "$WORK/notarized"; then
      [[ -d "$WORK/notarized/VeloDive.app" ]] && break
      said "$WORK/poll.log" >&2
      die "Xcode exported the notarized app, but no VeloDive.app ($(ls "$WORK/notarized" 2>/dev/null | tr '\n' ' '))"
    fi
    answer=$(grep -m1 -E '^(error|warning|note):' "$WORK/poll.log" | sed -E 's/^(error|warning|note): *//' || true)
    [[ -n "$answer" ]] || answer=$(grep -v -e xcdistributionlogs -e '^[[:space:]]*$' -e '^\*\*' "$WORK/poll.log" | tail -1 || true)
    waited=$(minutes $(( SECONDS - started )))
    if grep -qiE 'hasn.t been uploaded' "$WORK/poll.log"; then
      said "$WORK/poll.log" >&2
      die "Xcode uploaded the app but doesn't find that upload in the archive, so it can't hand back the notarized app; nothing was published"
    fi
    if grep -qiE 'notarization failed|was not notarized|rejected|status: *invalid' "$WORK/poll.log"; then
      said "$WORK/poll.log" >&2
      kept=$(mktemp -d "${TMPDIR:-/tmp}/velodive-notarization.XXXXXX")
      find "$archive" -iname '*notarization*log*.json' -exec cp {} "$kept/" \; 2>/dev/null || true
      [[ -n "$(ls -A "$kept")" ]] && print -u2 "The notary service's log: $kept"
      die "Apple's notary service didn't accept the app ($waited after starting), so nothing was published"
    fi
    if grep -qE 'No Accounts|missing Xcode-Username' "$WORK/poll.log"; then
      answer="Xcode can't reach its Apple Account (is this Mac locked?): still waiting"
    fi
    if [[ "$answer" != "$last" ]]; then
      print -r -- "  [$waited] $answer"
      last="$answer"
    fi
    if (( SECONDS >= deadline )); then
      # The archive records the upload: keep it, so the notarized app can still be fetched once Apple is done.
      kept=$(mktemp -d "${TMPDIR:-/tmp}/velodive-notarization.XXXXXX")
      ditto "$archive" "$kept/VeloDive.xcarchive"
      die "Apple hadn't finished notarizing after $NOTARY_TIMEOUT_MINUTES minutes (last answer: $last). Nothing was published. The upload is kept in $kept: once Apple is done, run release.sh again (it uploads afresh), or fetch this upload's app with: DEVELOPER_DIR=$XCODE_DEV xcodebuild -exportNotarizedApp -archivePath $kept/VeloDive.xcarchive -exportPath $kept/notarized"
    fi
    sleep 30
  done
  said "$WORK/poll.log"
  print "Apple notarized it: $(minutes $(( SECONDS - started ))) from Xcode's signing to the stapled app"
  APP="$WORK/notarized/VeloDive.app"
  xattr -cr "$APP"
  TEAM="$PINNED_TEAM"
}

# What Gatekeeper and installed copies require of the app at $1: Developer ID (leaf and intermediate) of the pinned
# team, com.velodive.mac, the hardened runtime, a secure timestamp, the stapled ticket, and spctl's approval as
# notarized. Prints what it checked.
verify_notarized() {
  local app=$1 d requirement out
  out=$(codesign --verify --deep --strict --verbose=2 "$app" 2>&1) || { print -u2 -r -- "$out"; die "${app:t}'s signature doesn't verify"; }
  print -r -- "$out" | sed 's/^/  /'
  check_info "$app"
  d=$(codesign -dvvv "$app" 2>&1)
  print -r -- "$d" | grep -qx "Identifier=$BUNDLE_ID" || die "${app:t} isn't signed as $BUNDLE_ID"
  print -r -- "$d" | grep -qx "TeamIdentifier=$PINNED_TEAM" || die "${app:t} isn't signed by the pinned team $PINNED_TEAM"
  print -r -- "$d" | grep -q 'flags=.*runtime' || die "${app:t} isn't signed with the hardened runtime"
  print -r -- "$d" | grep -q "^Authority=Developer ID Application: .*($PINNED_TEAM)\$" || die "${app:t} isn't signed with a Developer ID Application certificate"
  print -r -- "$d" | grep -qx 'Authority=Developer ID Certification Authority' || die "${app:t}'s certificate isn't issued by the Developer ID Certification Authority"
  print -r -- "$d" | grep -q '^Timestamp=' || die "${app:t}'s signature has no secure timestamp"
  # The Developer ID markers installed copies require (leaf 1.2.840.113635.100.6.1.13, intermediate 6.2.6).
  requirement="=anchor apple generic and identifier \"$BUNDLE_ID\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$PINNED_TEAM\""
  codesign --verify --strict -R "$requirement" "$app" || die "${app:t} doesn't meet the Developer ID requirement for team $PINNED_TEAM"
  print -r -- "$d" | grep -E '^(Identifier=|Authority=|TeamIdentifier=|Timestamp=|CodeDirectory |CDHash=)' | sed 's/^/  /'
  print "  Developer ID requirement (leaf and intermediate markers, team $PINNED_TEAM): satisfied"
  out=$(xcrun stapler validate "$app" 2>&1) || { print -u2 -r -- "$out"; die "${app:t}'s stapled ticket doesn't validate"; }
  print -r -- "$out" | sed 's/^/  /'
  spctl --assess --type execute --verbose=4 "$app" > "$WORK/spctl.txt" 2>&1 || true
  sed 's/^/  spctl: /' "$WORK/spctl.txt"
  grep -q ': accepted$' "$WORK/spctl.txt" && grep -qx 'source=Notarized Developer ID' "$WORK/spctl.txt" \
    || die "Gatekeeper doesn't accept ${app:t} as notarized"
  if command -v syspolicy_check >/dev/null 2>&1; then
    out=$(syspolicy_check distribution "$app" 2>&1) || { print -u2 -r -- "$out"; die "syspolicy_check says ${app:t} isn't ready for distribution"; }
    print -r -- "$out" | grep -v '^[[:space:]]*$' | sed 's/^/  syspolicy_check: /'
  fi
}

if (( DRY_RUN )); then
  # Stands in for Xcode: this Mac's own identity signs the ad-hoc app again the way Xcode will (the libraries, then
  # the app with the hardened runtime and the entitlements it already has), so the team checks below have a team.
  local_line=$( { security find-identity -v -p codesigning 2>/dev/null || true; } | grep -E '"(Developer ID Application|Apple Development): ' | head -1 || true)
  if [[ -n "$local_line" ]]; then
    local_hash=$(print -r -- "$local_line" | awk '{print $2}')
    local_name=$(print -r -- "$local_line" | sed -E 's/^[^"]*"(.*)"[^"]*$/\1/')
    step "Signing again with $local_name (stands in for Xcode's Developer ID signing; no timestamp)"
    codesign -d --entitlements - --xml "$APP" > "$WORK/resign-entitlements.plist" 2>/dev/null || die "couldn't read the app's entitlements"
    for f in "$APP"/Contents/Frameworks/**/*(.N); do
      [[ "$(file -b "$f")" == *Mach-O* ]] || continue
      codesign --force --sign "$local_hash" --timestamp=none --options runtime "$f" 2>/dev/null || die "couldn't sign ${f#$APP/}"
    done
    codesign --force --sign "$local_hash" --timestamp=none --options runtime --entitlements "$WORK/resign-entitlements.plist" "$APP" \
      2>/dev/null || die "couldn't sign the app with $local_name"
    codesign --verify --deep --strict "$APP" || die "the app signed again doesn't verify"
    TEAM=$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')
    [[ "$TEAM" == "not set" ]] && TEAM=""
    print "  signed by team ${TEAM:-none}"
    [[ -n "$PINNED_TEAM" && -n "$TEAM" && "$TEAM" != "$PINNED_TEAM" ]] && print "  (not the pinned team $PINNED_TEAM: a real release is signed by that one)"
    print -r -- "$(codesign -dvvv "$APP" 2>&1)" | grep -q 'flags=.*runtime' || die "the app signed again lost the hardened runtime"
    check_entitlements "$APP"
    check_code "$APP" "$TEAM" 0
  else
    print -u2 "release.sh: no code-signing identity on this Mac: the dry run's app stays ad hoc"
  fi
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
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || print 0)" == 1 ]]; then
  check_triple=arm64-apple-macosx11.0 check_arch=arm64 check_flags=()
else
  check_triple=x86_64-apple-macosx10.15 check_arch=x86_64 check_flags=(-Xswiftc -runtime-compatibility-version -Xswiftc none)
fi
# The same scratch folder as build.sh --dev, so this is quick after a dev build.
check_scratch="$ROOT/build/swift-dev-$check_arch.nosync"
swift build -c debug --triple "$check_triple" --scratch-path "$check_scratch" --product VeloDive "${check_flags[@]}" \
  > "$WORK/check-build.log" 2>&1 || { tail -20 "$WORK/check-build.log" >&2; die "the debug build for the check failed" }
check_bin="$(swift build -c debug --triple "$check_triple" --scratch-path "$check_scratch" "${check_flags[@]}" --show-bin-path)/VeloDive"
adhoc=0; [[ -z "$TRUSTED_TEAM" ]] && adhoc=1
developer_id=$(( ! DRY_RUN ))
check=$(VD_RELEASE_PUBLIC_KEY="$TRUSTED_KEYS" VD_RELEASE_FEED_URL="$FEED_URL" VD_RELEASE_TEAM="$TRUSTED_TEAM" \
  VD_RELEASE_ALLOW_ADHOC=$adhoc VD_RELEASE_DEVELOPER_ID=$developer_id VD_RELEASE_INSTALLED_BUILD="${PUBLISHED_BUILD:-0}" \
  "$check_bin" --check-update-release "$OUT" 2>&1) || { print -u2 -- "$check"; die "VeloDive's updater refuses this release" }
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
