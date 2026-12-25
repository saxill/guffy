#!/bin/sh
# Downloads the official llama.cpp build for one kind of Mac, checks it, and keeps the files Guffy uses.
#
#   scripts/get-engine.sh arm64|x86_64 FOLDER
#
# b13171 (10 December 2026) is the last llama.cpp release that has an Intel Mac build.
set -eu
build=b13171
case $1 in
  arm64) name=arm64 sum=2aabc6be47f7287c30c734c6af2118a765b8e1db17bde84af3a34c134561d84b ;;
  x86_64) name=x64 sum=bae9cd399cb4d676a85c736edbc7c0ef4e186a5be615efd0b8d17bdaaff04b86 ;;
  *) echo "Unknown kind of Mac: $1"; exit 1 ;;
esac

cache=${GUFFY_CACHE:-build/engine}
file=$cache/llama-$build-bin-macos-$name.tar.gz
mkdir -p "$cache"
if [ ! -f "$file" ]; then
  echo "Downloading llama.cpp $build for $name"
  curl --fail --location --silent --show-error --output "$file.part" \
    "https://github.com/ggml-org/llama.cpp/releases/download/$build/llama-$build-bin-macos-$name.tar.gz"
  mv "$file.part" "$file"
fi
found=$( (shasum -a 256 "$file" 2>/dev/null || sha256sum "$file") | cut -d ' ' -f 1)
if [ "$found" != "$sum" ]; then
  rm -f "$file"
  echo "The llama.cpp download doesn't match its checksum, so it was deleted. Try again."
  exit 1
fi

out=$2/$name
rm -rf "$out"
mkdir -p "$out"
work=$(mktemp -d)
tar -xzf "$file" -C "$work"
from=$work/llama-$build
# The server and the libraries it names. Everything else in the package is other tools.
for item in llama-server LICENSE \
  libllama-server-impl.dylib libllama-common.1.dylib libmtmd.1.dylib libllama.1.dylib libggml.1.dylib \
  libggml-cpu.1.dylib libggml-blas.1.dylib libggml-metal.1.dylib libggml-rpc.1.dylib libggml-base.1.dylib; do
  # The names are links to files with the full version. Copy what they point to.
  if [ -e "$from/$item" ]; then cp -L "$from/$item" "$out/$item"; fi
done
rm -rf "$work"
chmod +x "$out/llama-server"
echo "Engine ready: $out"
