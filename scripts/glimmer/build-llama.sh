#!/bin/zsh
# Builds the newest llama.cpp, which can see pictures with Glimmer 1.5 (merged 18 Dec 2026,
# after the latest release 1.2.0, so Homebrew's llama.cpp can't do it yet).
set -e
SRC=~/models/llama.cpp
echo "Step 1/3: build tool (cmake)"
command -v cmake >/dev/null || brew install cmake
echo
echo "Step 2/3: newest llama.cpp source"
if [ -d $SRC/.git ]; then git -C $SRC pull --ff-only; else git clone --filter=blob:none https://github.com/ggml-org/llama.cpp $SRC; fi
git -C $SRC log -1 --format='  at %h (%cd) %s'
if git -C $SRC merge-base --is-ancestor b4db4ebf88c515e9d525c4065748741e0912e829 HEAD; then
  echo "  Glimmer 1.5 picture support: included"
else
  echo "  WARNING: Glimmer 1.5 picture support not found in this source"
fi
echo
echo "Step 3/3: build (about 3-6 minutes)"
cmake -S $SRC -B $SRC/build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON
cmake --build $SRC/build --config Release -j $(sysctl -n hw.ncpu) --target llama-server llama-mtmd-cli llama-cli
echo
$SRC/build/bin/llama-server --version
echo "DONE: llama.cpp built at $SRC/build/bin"
