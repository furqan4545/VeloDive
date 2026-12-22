#!/bin/zsh
# Downloads one of VeloDive's two models, or its voice, into ~/models, outside the iCloud-synced Desktop:
#   setup.sh glimmer   Muse Glimmer 1.5 (Meta, Apache 2.0) and llama.cpp's ready-made server (MIT)
#   setup.sh kinglet   Kinglet 2B (lfm1.0) with OpenDive's scoring code (MIT, in kinglet/opendive)
#   setup.sh kokoro    Kokoro-82M (hexgrad, Apache 2.0), the voice of its replies, and the same server as glimmer
#
# VeloDive runs it from the AI Model page and the voice step (LocalModelSetup.swift) and reads its lines:
#   "STEP n/3 text", "GOT <bytes> <all bytes>" about once a second, "WAIT <site>" while a site can't be
#   reached and it keeps trying (about 15 minutes, counted afresh whenever something arrives), "ERROR why", "DONE".
# <model>.files lists every file: SHA-256, size, address, place in ~/models. Nothing is used before its size and
# checksum match. Stopped half way, it goes on from there the next time: whole files stay, a part is a *.part file.
# The server script, which tells VeloDive that the model is here, is copied last. Run with zsh -f, so the
# person's own ~/.zshenv can't change anything here.
set -e
zmodload zsh/stat
KIND=$1
HERE=${0:A:h}
M=$HOME/models
LIST=$HERE/$KIND.files
step() { print -r -- "STEP $1/3 $2" }
fail() { print -r -- "ERROR $1"; exit 2 }
[ -f "$LIST" ] || fail "This copy of VeloDive is missing its model list. Download VeloDive again."
[ "$(uname -m)" = arm64 ] || fail "This model needs a Mac with Apple silicon."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "This model needs macOS 14 or later."
mkdir -p "$M/.velodive" 2> /dev/null && [ -w "$M/.velodive" ] && [ -w "$M" ] || fail "Couldn't write to $M."

# One installer per model: two would write into the same file. One that a crashed VeloDive left goes first.
stop_tree() { local k=($(pgrep -P $1)) c; kill -TERM $1 2> /dev/null || true; for c in $k; do stop_tree $c; done }
OWNER=$M/.velodive/$KIND.pid
old=$(cat "$OWNER" 2> /dev/null || true)
if [[ "$old" = <2-> && "$old" != $$ && "$(ps -o command= -p $old 2> /dev/null || true)" = *setup.sh\ $KIND* ]]; then
    stop_tree $old
    sleep 1
fi
print $$ > "$OWNER"

size() { zstat +size "$1" 2> /dev/null || print 0 }
# The engine is part of two downloads that may run at the same time: each gets its own copy of it.
place() { [ "$1" = engine ] && print -r -- "$M/.velodive/engine-$KIND.tar.gz" || print -r -- "$M/$1" }
ENGINE=$M/llama.cpp-b13546
total=0
got() {        # bytes of this model on this Mac so far, finished files and parts
    local sha bytes url to n=0 f
    while read -r sha bytes url to; do
        f=$(place "$to")
        if [ "$to" = engine ] && [ -x "$ENGINE/llama-server" ]; then n=$(( n + bytes ))
        elif [ -f "$f" ]; then n=$(( n + $(size "$f") ))
        else n=$(( n + $(size "$f.part") )); fi
    done < "$LIST"
    print $n
}
while read -r sha bytes url to; do total=$(( total + bytes )); done < "$LIST"

# Room for what is left, what it unpacks to (Kinglet's Python parts are about 900 MB) and 2 GB to spare.
left=$(( total - $(got) + 2000000000 ))
[ "$KIND" = kinglet ] && (( left += 900000000 ))
free=$(( $(df -k "$M" | awk 'NR == 2 { print $4 }') * 1024 ))
# What Finder calls available: macOS clears old snapshots and caches by itself when the room is needed.
if (( ${VELODIVE_FREE_BYTES:-0} > free )); then free=$VELODIVE_FREE_BYTES; fi
(( free > left )) || fail "Not enough free space: it needs $(( left / 1000000000 + 1 )) GB, and this Mac has $(( free / 1000000000 )) GB free."

fetch() {      # sha bytes url file
    local sha=$1 bytes=$2 url=$3 f=$4 site=${${3#*://}%%/*} tries=0 afresh=0 code had http why=$M/.velodive/curl-$KIND.txt
    [ -f "$f" ] && [ "$(size "$f")" = "$bytes" ] && return 0       # it was checked before it got this name
    [ -n "$VELODIVE_MODEL_MIRROR" ] && url="$VELODIVE_MODEL_MIRROR/$sha"
    mkdir -p "${f:h}"
    while true; do
        had=$(size "$f.part")
        if (( had > bytes )); then rm -f "$f.part"; had=0; fi
        [ "$had" = "$bytes" ] && break
        code=0
        curl -fLsS --connect-timeout 20 --speed-limit 1000 --speed-time 60 -C - -o "$f.part" "$url" 2> "$why" || code=$?
        [ "$(size "$f.part")" = "$bytes" ] && break
        (( $(size "$f.part") > had )) && tries=0
        tries=$(( tries + 1 ))
        case $code in
            23) fail "Couldn't write the file. Check this Mac's free space." ;;
            33) # This network doesn't let a download go on from the middle: from the start, twice at most.
                afresh=$(( afresh + 1 ))
                (( afresh > 2 )) && fail "This network keeps breaking the download off. Try again on another one."
                rm -f "$f.part" ;;
            22) http=$(grep -oE '[45][0-9][0-9]' "$why" | tail -1 || true)
                if [[ "$http" = 4?? && "$http" != 408 && "$http" != 429 ]] && (( tries >= 3 )); then
                    fail "$site answered with an error ($http). Try again later."
                fi ;;
        esac
        (( tries >= 60 )) && fail "Couldn't reach $site. Check the internet connection; this network may block it. Try again, and it goes on from here."
        (( tries >= 2 )) && print -r -- "WAIT $site"
        sleep $(( tries < 8 ? tries * 2 : 15 ))
    done
    if [ "$(/usr/bin/openssl dgst -sha256 "$f.part" | awk '{ print $NF }')" != "$sha" ]; then
        rm -f "$f.part"
        fail "A file arrived damaged and was removed. Try again."
    fi
    mv -f "$f.part" "$f"
}

# Once a second: how far it is, and whether VeloDive is still there (after a crash or a force quit nobody would
# see the rest, and the next VeloDive starts its own installer).
( while sleep 1; do
      kill -0 $PPID 2> /dev/null || { kill -TERM $$; pkill -TERM -P $$; exit }
      print "GOT $(got) $total"
  done ) &
ticker=$!
trap 'kill $ticker 2> /dev/null' EXIT
trap 'exit 143' TERM INT

if [ "$KIND" != kinglet ]; then
    step 1 "Getting the engine"
    works() { "$ENGINE/llama-server" --version > /dev/null 2>&1 }
    if ! works; then           # not here yet, or damaged
        grep ' engine$' "$LIST" | read -r sha bytes url to
        fetch "$sha" "$bytes" "$url" "$(place engine)"
        tmp=$(mktemp -d "$M/.velodive/engine.XXXXXX")
        tar -xzf "$(place engine)" -C "$tmp" || fail "The engine didn't unpack. Check this Mac's free space."
        bin=("$tmp"/**/llama-server(.N))
        [ -n "$bin" ] || fail "The engine didn't unpack."
        "${bin[1]}" --version > /dev/null 2>&1 || { rm -rf "$tmp"; fail "The engine doesn't run on this version of macOS." }
        # The other download may be putting it there at this moment: one at a time, and only if it isn't there yet.
        # (A lock older than 20 s is one that a crash left.)
        lock=$M/.velodive/engine.lock
        for i in {1..20}; do mkdir "$lock" 2> /dev/null && break; sleep 1; done
        if ! works; then rm -rf "$ENGINE"; mv "${bin[1]:h}" "$ENGINE" || { rmdir "$lock"; fail "Couldn't write to $M." }; fi
        rmdir "$lock" 2> /dev/null || true
        rm -rf "$tmp"; rm -f "$(place engine)"
    fi
else
    step 1 "Installing Python and its packages"
    # VeloDive's own uv and its own Python, whatever the person has: an old or Intel copy, or settings of
    # theirs (another package index, "offline", a locked cache folder), would stop this for no visible reason.
    UV=$M/.velodive/uv
    if ! "$UV" --version > /dev/null 2>&1; then
        fetch 9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1 14761448 \
            https://github.com/astral-sh/uv/releases/download/0.14.0/uv-aarch64-apple-darwin.tar.gz "$M/.velodive/uv.tar.gz"
        tar -xzf "$M/.velodive/uv.tar.gz" -C "$M/.velodive" --strip-components 1
        rm -f "$M/.velodive/uv.tar.gz"
    fi
    K=$M/kinglet
    mkdir -p "$K"
    for v in ${(k)parameters[(I)UV_*]} PYTHONPATH PYTHONHOME VIRTUAL_ENV; do unset $v; done
    export UV_NO_CONFIG=1 UV_SYSTEM_CERTS=1 UV_CACHE_DIR=$M/.velodive/uv-cache UV_PYTHON_INSTALL_DIR=$K/python
    # A few hundred MB in small files: a dropped connection starts only the current one again.
    parts() {
        if ! "$K/venv/bin/python" -c '' 2> /dev/null; then
            rm -rf "$K/venv"
            "$UV" venv -q --managed-python --python cpython-3.12-macos-aarch64 "$K/venv" 2> "$M/.velodive/uv.txt" || return 1
        fi
        "$UV" pip install -q --require-hashes --python "$K/venv/bin/python" -r "$HERE/kinglet/requirements.txt" 2> "$M/.velodive/uv.txt"
    }
    for try in {1..20}; do
        parts && break
        (( try == 20 )) && fail "Kinglet's Python parts didn't arrive. Check the internet connection; this network may block pypi.org or github.com."
        (( try >= 2 )) && print "WAIT pypi.org"
        sleep $(( try < 8 ? try * 2 : 15 ))
    done
    rm -rf "$UV_CACHE_DIR"
fi

step 2 "Downloading"
while read -r sha bytes url to; do
    [ "$to" = engine ] || fetch "$sha" "$bytes" "$url" "$(place "$to")"
done < "$LIST"
print "GOT $total $total"

step 3 "Finishing"
if [ "$KIND" = glimmer ]; then
    mkdir -p "$M/glimmer-tools"
    install -m 755 "$HERE/glimmer-server.sh" "$M/glimmer-tools/glimmer-server.sh"
elif [ "$KIND" = kinglet ]; then
    rm -rf "$K/opendive"; ditto "$HERE/kinglet/opendive" "$K/opendive"
    mkdir -p "$M/kinglet-tools"
    install -m 644 "$HERE/kinglet/kinglet_server.py" "$M/kinglet-tools/kinglet_server.py"
    install -m 755 "$HERE/kinglet/kinglet-server.sh" "$M/kinglet-tools/kinglet-server.sh"
fi
rm -f "$OWNER"
print "DONE"
