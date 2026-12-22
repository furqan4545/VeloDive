#!/bin/zsh
# Serves Meta's Muse Glimmer 1.5 at http://127.0.0.1:9931 (OpenAI-style API, model id "muse-glimmer-1.5-30b") for
# VeloDive and opencode. Sees pictures (mmproj) and uses the DFlash helper to write faster. Uses 20 GB of memory at
# work, plus what it keeps of earlier prompts, so don't run Ollama models at the same time. Installed as
# ~/models/glimmer-tools/glimmer-server.sh.
M=~/models/Muse-Glimmer-1.5-30B-GGUF
# The engine setup.sh downloaded and tried, else one built on this Mac (scripts/glimmer/build-llama.sh): the same
# source. That order, because an older build in ~/models/llama.cpp can't load Muse Glimmer.
BIN=~/models/llama.cpp-b13546/llama-server
[ -x $BIN ] || BIN=~/models/llama.cpp/build/bin/llama-server
# Under 48 GB: less room to remember, and 2 GB instead of 8 for earlier prompts (it fills up within half an hour).
# Not under 2: one of VeloDive's prompts takes up to 1.1 GB, and one that doesn't fit is read again every time.
C=131072 KEEP=8192
[ $(sysctl -n hw.memsize) -ge 51539607552 ] || C=32768 KEEP=2048
exec $BIN \
  -m $M/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf \
  --mmproj $M/mmproj-Muse-Glimmer-1.5-30B-INT4.gguf --image-max-tokens 4096 \
  --model-draft $M/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf \
  --spec-type draft-dflash --spec-draft-n-max 4 -ngld 999 \
  -ngl 999 -fa on \
  --alias muse-glimmer-1.5-30b \
  --host 127.0.0.1 --port 9931 \
  -c $C -np 2 --kv-unified --cache-ram $KEEP \
  --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0 \
  "$@"
