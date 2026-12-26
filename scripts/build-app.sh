#!/bin/sh
# Builds Guffy.app in ./build. Needs macOS 13.3 and Apple's command line tools (xcode-select --install).
#
#   scripts/build-app.sh              for this Mac
#   scripts/build-app.sh --universal  for Intel and Apple Silicon in one app
#   scripts/build-app.sh --install    and put it in /Applications
set -eu
cd "$(dirname "$0")/.."

[ "$(uname)" = Darwin ] || { echo "The app can only be built on a Mac. Elsewhere, 'swift build' builds the terminal version."; exit 1; }
xcrun --find swift >/dev/null 2>&1 || { echo "Apple's command line tools are missing. Run: xcode-select --install"; exit 1; }

archs=$(uname -m)
install=no
for option in "$@"; do
  case $option in
    --universal) archs="arm64 x86_64" ;;
    --install) install=yes ;;
    *) echo "Unknown option: $option"; exit 1 ;;
  esac
done

app=build/Guffy.app
rm -rf build/Guffy.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/engine"

# The programs built, one argument each, so that a space in the folder's name does no harm.
set --
for arch in $archs; do
  echo "Building for $arch"
  # A folder for each kind: in a shared one SwiftPM can reuse the other kind's build plan and fail.
  swift build -c release --arch "$arch" --scratch-path ".build/app-$arch" --product Guffy
  bin=$(swift build -c release --arch "$arch" --scratch-path ".build/app-$arch" --show-bin-path)
  set -- "$@" "$bin/Guffy"
  scripts/get-engine.sh "$arch" "$app/Contents/Resources/engine"
done
lipo -create "$@" -output "$app/Contents/MacOS/Guffy"

cp app/Info.plist "$app/Contents/"
cp app/AppIcon.icns app/GGUFIcon.icns Sources/Guffy/ui/popup.html "$app/Contents/Resources/"
cp LICENSE THIRD_PARTY.md "$app/Contents/Resources/"
plutil -lint -s "$app/Contents/Info.plist"

# "-" signs for this Mac only. Set GUFFY_SIGN to a Developer ID to give the app to other people.
sign=${GUFFY_SIGN:--}
extra=""
[ "$sign" = - ] || extra="--options runtime --timestamp"
find "$app/Contents/Resources/engine" -type f \( -name '*.dylib' -o -name llama-server \) | while read -r file; do
  # shellcheck disable=SC2086
  codesign --force --sign "$sign" $extra "$file"
done
# shellcheck disable=SC2086
codesign --force --sign "$sign" $extra "$app"
codesign --verify --deep --strict "$app"

if [ $install = yes ]; then
  rm -rf /Applications/Guffy.app
  cp -R "$app" /Applications/
  app=/Applications/Guffy.app
  # Tells macOS now that Guffy opens .gguf files.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
fi
echo "Done: $app"
