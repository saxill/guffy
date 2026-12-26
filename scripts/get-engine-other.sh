#!/bin/sh
# Downloads the official llama.cpp build for Windows or Linux (x86_64), checks it, and puts the
# files Guffy uses in rust/app/engine. The same release as get-engine.sh.
#
#   scripts/get-engine-other.sh linux|windows
set -eu
cd "$(dirname "$0")/.."
build=b13171
case $1 in
  linux) file=llama-$build-bin-ubuntu-x64.tar.gz sum=9dfd06783e12d2d03db426fa77497f380acea847b8b3ce1c24b9d6b11b401e9b ;;
  windows) file=llama-$build-bin-win-cpu-x64.zip sum=5d91f747a77f5418ba825ec7f6b7a51c31fdbada720a51ad6ba3c3982525fbef ;;
  *) echo "linux or windows"; exit 1 ;;
esac
cache=${GUFFY_CACHE:-build/engine}
mkdir -p "$cache"
if [ ! -f "$cache/$file" ]; then
  echo "Downloading $file"
  curl --fail --location --silent --show-error --output "$cache/$file.part" \
    "https://github.com/ggml-org/llama.cpp/releases/download/$build/$file"
  mv "$cache/$file.part" "$cache/$file"
fi
found=$( (sha256sum "$cache/$file" 2>/dev/null || shasum -a 256 "$cache/$file") | cut -d ' ' -f 1)
if [ "$found" != "$sum" ]; then
  rm -f "$cache/$file"
  echo "The llama.cpp download doesn't match its checksum, so it was deleted. Try again."
  exit 1
fi
work=$(mktemp -d)
out=rust/app/engine
rm -rf "$out"
mkdir -p "$out"
case $1 in
  linux)
    tar -xzf "$cache/$file" -C "$work"
    server=$(find "$work" -name llama-server -type f | head -1)
    from=$(dirname "$server")
    cp -L "$server" "$from"/*.so* "$out/"
    chmod +x "$out/llama-server" ;;
  windows)
    # Git's shell on Windows has no unzip everywhere, and its tar can't open zips. Windows' own tar can.
    if command -v unzip >/dev/null 2>&1; then
      unzip -q "$cache/$file" -d "$work"
    else
      "${SYSTEMROOT:?}/System32/tar.exe" -xf "$cache/$file" -C "$work"
    fi
    from=$(dirname "$(find "$work" -name llama-server.exe | head -1)")
    cp "$from/llama-server.exe" "$from"/*.dll "$out/" ;;
esac
find "$work" -name 'LICENSE*' -type f -exec cp {} "$out/" \;
rm -rf "$work"
echo "Engine ready: $out"
