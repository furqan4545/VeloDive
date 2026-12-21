#!/bin/zsh
# Serves Meta's Muse Glimmer 1.5 at http://127.0.0.1:9931 (OpenAI-style API, model id
# "muse-glimmer-1.5") for VeloDive and opencode. Sees pictures (mmproj) and uses the DFlash
# helper to write faster. Uses about 22-26 GB of memory, so don't run Ollama models at the
# same time.
M=~/models/Muse-Glimmer-1.5-30B-GGUF
exec ~/models/llama.cpp/build/bin/llama-server \
  -m $M/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf \
  --mmproj $M/mmproj-Muse-Glimmer-1.5-30B-INT4.gguf --image-max-tokens 4096 \
  --model-draft $M/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf \
  --spec-type draft-dflash --spec-draft-n-max 15 -ngld 999 \
  -ngl 999 -fa on \
  --alias muse-glimmer-1.5-30b \
  --host 127.0.0.1 --port 9931 \
  -c 131072 -np 2 --kv-unified \
  --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0 \
  "$@"
