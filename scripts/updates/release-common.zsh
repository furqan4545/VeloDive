# What scripts/release.sh and scripts/make-voice-pack.sh share, sourced by both (zsh; nothing runs when it is sourced):
# reading scripts/updates/release-identity, finding Xcode, the update key and its passphrase, Xcode's cloud Developer ID
# signing and Apple's notarization (xcodebuild -exportArchive, then -exportNotarizedApp every 30 s), the dry run's
# stand-in for it, and the checks a signed and notarized VeloDive.app must pass.
#
# The functions read and set the calling script's variables: ROOT, WORK, APP, BUNDLE_ID, VERSION, BUILD_NUMBER,
# PINNED_TEAM, PINNED_KEYS, PINNED_FEED, REPO, FEED_URL, UPDATE_PUBLIC_KEY, UPDATE_PRIVATE_KEY, TRUSTED_KEYS,
# MINIMUM_SYSTEM_VERSION, NOTARY_TIMEOUT_MINUTES, XCODE_DEV, XCODE_USER_TMP, TEAM, CHECK_BIN. The caller defines die
# and step.

minutes() { print -- "$(( $1 / 60 )) min $(( $1 % 60 )) s" }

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

# scripts/updates/release-identity: KEY=value lines, read here (nothing in it is run). Sets PINNED_TEAM, PINNED_KEYS,
# PINNED_FEED, and REPO from the feed's address, which is built into every copy for good: the latest GitHub release's
# appcast.json.
read_release_identity() {
  local line identity_file="$ROOT/scripts/updates/release-identity"
  PINNED_TEAM="" PINNED_KEYS="" PINNED_FEED=""
  [[ -f "$identity_file" ]] || die "scripts/updates/release-identity is missing"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
      TEAM_ID=*) PINNED_TEAM="${line#TEAM_ID=}" ;;
      UPDATE_PUBLIC_KEY=*) PINNED_KEYS="${line#UPDATE_PUBLIC_KEY=}" ;;
      FEED_URL=*) PINNED_FEED="${line#FEED_URL=}" ;;
    esac
  done < "$identity_file"
  PINNED_KEYS=$(normalize_keys "$PINNED_KEYS")
  [[ "$PINNED_FEED" =~ '^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/releases/latest/download/appcast\.json$' ]] \
    || die "FEED_URL in scripts/updates/release-identity must be https://github.com/<owner>/<repo>/releases/latest/download/appcast.json (got '$PINNED_FEED')"
  REPO="${match[1]}/${match[2]}"
}

# The private update key (UPDATE_PRIVATE_KEY): never where it would be committed, published or synced sooner or later.
check_private_key_location() {
  local place
  UPDATE_PRIVATE_KEY="${UPDATE_PRIVATE_KEY/#\~/$HOME}"
  for place in "$ROOT" "$HOME/Desktop" "$HOME/Documents" "$HOME/Library/Mobile Documents"; do
    is_inside "$UPDATE_PRIVATE_KEY" "$place" \
      && die "the private key must not be inside $place (committed, published or synced sooner or later): keep it in ~/.velodive, or off this Mac"
  done
  [[ -f "$UPDATE_PRIVATE_KEY" ]] || die "no private key at $UPDATE_PRIVATE_KEY (set UPDATE_PRIVATE_KEY)"
}

# The encrypted update key's passphrase, exported as UPDATE_KEY_PASSPHRASE for sign-update.swift.
read_update_key_passphrase() {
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
}

# The private key must be one of UPDATE_PUBLIC_KEY's keys, and one installed copies trust (TRUSTED_KEYS).
check_private_key_trusted() {
  step "Checking that the private key is one of the update keys installed copies trust"
  print -n "VeloDive" > "$WORK/probe"
  swift "$ROOT/scripts/updates/sign-update.swift" --public-key "$UPDATE_PUBLIC_KEY" "$UPDATE_PRIVATE_KEY" "$WORK/probe" >/dev/null \
    || die "the private key isn't one of UPDATE_PUBLIC_KEY's keys (or its passphrase is wrong)"
  swift "$ROOT/scripts/updates/sign-update.swift" --public-key "$TRUSTED_KEYS" "$UPDATE_PRIVATE_KEY" "$WORK/probe" >/dev/null \
    || die "installed copies don't trust this private key (they trust $TRUSTED_KEYS)"
  print "  yes"
}

# Xcode signs (cloud-managed Developer ID) and notarizes (its Apple Account). build.sh signs ad hoc with the hardened
# runtime, which Xcode keeps when it puts its Developer ID signature on. The active developer folder may be the Command
# Line Tools, so xcodebuild runs with DEVELOPER_DIR set to Xcode's. Sets XCODE_DEV.
find_xcode() {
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
    die "this Mac's screen is locked, and Xcode can reach its Apple Account only while it is unlocked: unlock it and run ${ZSH_ARGZERO:t} again (keep it unlocked until Apple has notarized the app)"
  fi
  # Keep the display awake while this runs, so an idle lock doesn't cut Xcode off from the account.
  caffeinate -d -i -w $$ &!
}

# xcodebuild writes its distribution logs, which hold the Apple Account's session tokens, into this user's own temporary
# folder whatever TMPDIR says: each is deleted as soon as its call ends, and any left by a run cut short are swept up on
# the way out (call from the EXIT trap; $WORK/.started marks when the run began).
sweep_xcode_logs() {
  if [[ -n "$XCODE_USER_TMP" && -d "$XCODE_USER_TMP" && -f "$WORK/.started" ]]; then
    find "$XCODE_USER_TMP" -maxdepth 1 \( -name 'VeloDive_*.xcdistributionlogs' -o -name 'XcodeDistPipeline.~~~*' \) \
      -newer "$WORK/.started" -exec rm -rf {} + 2>/dev/null
  fi
  return 0
}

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
  [[ "$(plist_value "$ents" com.apple.security.cs.disable-library-validation)" != true ]] \
    || die "${1:t} has com.apple.security.cs.disable-library-validation: library validation must stay on"
  print "  entitlements: microphone (com.apple.security.device.audio-input), no get-task-allow, library validation on"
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
      die "Xcode couldn't use its Apple Account to sign or upload. Keep this Mac unlocked while ${ZSH_ARGZERO:t} runs (Xcode reads the account only then), check Xcode › Settings › Accounts shows the team's account signed in (sign in again if it asks), then run ${ZSH_ARGZERO:t} again. Nothing was published."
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
      die "Apple hadn't finished notarizing after $NOTARY_TIMEOUT_MINUTES minutes (last answer: $last). Nothing was published. The upload is kept in $kept: once Apple is done, run ${ZSH_ARGZERO:t} again (it uploads afresh), or fetch this upload's app with: DEVELOPER_DIR=$XCODE_DEV xcodebuild -exportNotarizedApp -archivePath $kept/VeloDive.xcarchive -exportPath $kept/notarized"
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

# A dry run's stand-in for Xcode: this Mac's own identity signs the ad-hoc $APP again the way Xcode will (the libraries,
# then the app with the hardened runtime and the entitlements it already has), so the team checks have a team. Sets
# TEAM (empty when this Mac has no signing identity: the app stays ad hoc).
dry_run_sign_like_xcode() {
  local local_line local_hash local_name f
  TEAM=""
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
    print -u2 "${ZSH_ARGZERO:t}: no code-signing identity on this Mac: the dry run's app stays ad hoc"
  fi
}

# VeloDive built in debug for this Mac, for the checks that read a release or a voice pack with VeloDive's own code (the
# same scratch folder as build.sh --dev, so this is quick after a dev build). Sets CHECK_BIN.
build_check_binary() {
  local check_triple check_arch check_scratch
  local -a check_flags
  if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || print 0)" == 1 ]]; then
    check_triple=arm64-apple-macosx11.0 check_arch=arm64 check_flags=()
  else
    check_triple=x86_64-apple-macosx10.15 check_arch=x86_64 check_flags=(-Xswiftc -runtime-compatibility-version -Xswiftc none)
  fi
  check_scratch="$ROOT/build/swift-dev-$check_arch.nosync"
  swift build -c debug --triple "$check_triple" --scratch-path "$check_scratch" --product VeloDive "${check_flags[@]}" \
    > "$WORK/check-build.log" 2>&1 || { tail -20 "$WORK/check-build.log" >&2; die "the debug build for the check failed" }
  CHECK_BIN="$(swift build -c debug --triple "$check_triple" --scratch-path "$check_scratch" "${check_flags[@]}" --show-bin-path)/VeloDive"
}

# The voice pack the app's source pins (Sources/VeloDiveShared/VoicePackPin.swift, written by make-voice-pack.sh): sets
# PIN_VERSION, PIN_URL, PIN_LENGTH, PIN_SHA256, PIN_SIGNATURE, PIN_MODEL_SHA256, PIN_TEAM ('' when a value is missing).
read_voice_pack_pin() {
  local file="$ROOT/Sources/VeloDiveShared/VoicePackPin.swift"
  [[ -f "$file" ]] || die "Sources/VeloDiveShared/VoicePackPin.swift is missing"
  pin_value() { sed -nE "s/^[[:space:]]*static let $1 = \"?([^\"]*)\"?[[:space:]]*\$/\\1/p" "$file" | head -1 }
  PIN_VERSION=$(pin_value version) PIN_URL=$(pin_value url) PIN_LENGTH=$(pin_value length) PIN_SHA256=$(pin_value sha256)
  PIN_SIGNATURE=$(pin_value signature) PIN_MODEL_SHA256=$(pin_value modelSHA256) PIN_TEAM=$(pin_value team)
}
