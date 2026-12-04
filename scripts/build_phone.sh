#!/usr/bin/env bash
# Builds the iOS release app from a clean build folder and installs it on the iPhone, keeping its
# data (devicectl replaces the app; `flutter install` would uninstall it first).
#
# Always clean: an incremental build keeps frameworks a later pod install no longer produces and
# packs them into the app (65.0 MB once rebuilt clean from a 67.3 MB incremental build).
#
# The Dart code is built without its debug symbols and with its names obfuscated (smaller and
# harder to read). What decodes its crash stacks and names is kept per build, outside the repo, in
# $DOVO_SYMBOLS_DIR/ios-<date>-<commit>/ (default ~/Desktop/vecvel/dovo-symbols): the Dart symbols
# (app.ios-arm64.symbols), the obfuscation map (app.obfuscation.map.json), the app's native dSYMs and
# build.txt (commit, Flutter version, defines). Decode a stack with
#   flutter symbolize -d <dir>/app.ios-arm64.symbols -i <stack file>
#
# Usage: scripts/build_phone.sh [device id]   (from the checkout to build)
set -euo pipefail

device="${1:-00008150-001A7C140C92401C}"
cd "$(git rev-parse --show-toplevel)"

commit="$(git rev-parse --short HEAD)"
git diff --quiet HEAD || commit="$commit-dirty"
symbols="${DOVO_SYMBOLS_DIR:-$HOME/Desktop/vecvel/dovo-symbols}/ios-$(date +%Y%m%d-%H%M%S)-$commit"
mkdir -p "$symbols"

rm -rf build/ios
flutter pub get
# The engine core builds when CocoaPods reads its podspec, but `flutter build` skips `pod install`
# while the Podfile is unchanged, so rebuild it here whenever its Rust or C sources are newer.
packages/dovo_media_engine/core/build-apple.sh --if-stale
defines=()
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] || defines+=("--dart-define=$line")
done < scripts/release_defines.txt
flutter build ios --release "${defines[@]}" \
  --obfuscate --split-debug-info="$symbols" \
  --extra-gen-snapshot-options=--save-obfuscation-map="$symbols/app.obfuscation.map.json"
# The app's and the extensions' native dSYMs (Flutter's own engine dSYM, 129 MB, is published by
# Flutter for each engine version, so it is not copied).
cp -R build/ios/Release-iphoneos/Runner.app.dSYM build/ios/Release-iphoneos/*.appex.dSYM "$symbols/"
{
  echo "commit $(git rev-parse HEAD)$([[ "$commit" == *-dirty ]] && echo ' (uncommitted changes)')"
  flutter --version | head -1
  printf '%s\n' "${defines[@]}"
} > "$symbols/build.txt"
echo "Symbols for this build: $symbols"
xcrun devicectl device install app --device "$device" build/ios/iphoneos/Runner.app
