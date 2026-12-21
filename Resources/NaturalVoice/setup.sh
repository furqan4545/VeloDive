#!/bin/zsh
# The natural voice for VeloDive's spoken replies: Caramel-2 (github.com/naklecha/caramel-2,
# Apache 2.0, a 1.1B text-to-speech model on MLX). Installs into ~/models/caramel-2 (or
# $CARAMEL_DIR), outside the iCloud-synced Desktop. Safe to run again: done steps are skipped.
#
# VeloDive runs it from its setup window (NaturalVoiceSetup.swift) and shows each "STEP n/4 text"
# line. It needs no developer tools: the code comes as a zip, and uv (which brings its own
# Python 3.12) is downloaded into ~/models/caramel-tools/bin when it isn't on this Mac.
set -e
DIR=${CARAMEL_DIR:-$HOME/models/caramel-2}
TOOLS=$HOME/models/caramel-tools
step() { print -r -- "STEP $1/4 $2" }
mkdir -p "$DIR" "$TOOLS/bin"

[ "$(uname -m)" = arm64 ] || { print -r -- "ERROR The natural voice needs a Mac with Apple silicon."; exit 2 }

step 1 "Getting the voice's code"
if [ ! -f "$DIR/caramel.py" ]; then
    tmp=$(mktemp -d)
    curl -fLsS https://github.com/naklecha/caramel-2/archive/HEAD.zip -o "$tmp/code.zip"
    ditto -x -k "$tmp/code.zip" "$tmp"
    src=("$tmp"/caramel-2-*(N/))
    [ -n "$src" ] || { print -r -- "ERROR The voice's code didn't unpack."; exit 3 }
    ditto "$src[1]" "$DIR"
    rm -rf "$tmp"
fi
UV=$(command -v uv || true)
if [ -z "$UV" ]; then
    if [ ! -x "$TOOLS/bin/uv" ]; then
        curl -fLsS https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz \
            | tar -xz -C "$TOOLS/bin" --strip-components 1
    fi
    UV="$TOOLS/bin/uv"
fi

step 2 "Installing Python and its packages (about 150 MB)"
cd "$DIR"
[ -x .venv/bin/python ] || "$UV" venv -q --python 3.12 .venv
"$UV" pip install -q --python .venv/bin/python -r requirements.txt hf_transfer

step 3 "Downloading the voice (about 2.4 GB)"
find weights/.cache -name "*.incomplete" -delete 2> /dev/null || true
HF_HUB_ENABLE_HF_TRANSFER=1 HF_HUB_DISABLE_PROGRESS_BARS=1 .venv/bin/hf download naklecha/caramel-2 \
    config.json tokenizer.json model.safetensors vocoder.safetensors voices.safetensors --local-dir weights > /dev/null

step 4 "Checking that it loads"
.venv/bin/python -c "import caramel"
print -r -- "DONE"
