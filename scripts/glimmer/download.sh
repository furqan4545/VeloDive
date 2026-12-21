#!/bin/zsh
# Downloads Meta's Muse Glimmer 1.5 (GGUF for llama.cpp) into ~/models.
set -e
DIR=~/models/Muse-Glimmer-1.5-30B-GGUF
echo "Muse Glimmer 1.5 download, 19.2 GB in 3 files:"
echo "  1. Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf   15.7 GB  the model"
echo "  2. mmproj-Muse-Glimmer-1.5-30B-INT4.gguf  1.7 GB  the part that sees pictures"
echo "  3. dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K   1.9 GB  speed helper"
echo "Bars below show speed and time left."
echo "Folder: $DIR"
echo
uvx --from huggingface_hub hf download meta-models/Muse-Glimmer-1.5-30B-GGUF --local-dir "$DIR"
echo
ls -lh "$DIR"/*.gguf
echo "DONE: Glimmer 1.5 downloaded"
