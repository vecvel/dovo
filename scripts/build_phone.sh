#!/usr/bin/env bash
# Builds the iOS release app from a clean build folder and installs it on the iPhone, keeping its
# data (devicectl replaces the app; `flutter install` would uninstall it first).
#
# Always clean: an incremental build keeps frameworks a later pod install no longer produces and
# packs them into the app (65.0 MB once rebuilt clean from a 67.3 MB incremental build).
#
# Usage: scripts/build_phone.sh [device id]   (from the checkout to build)
set -euo pipefail

device="${1:-00008150-001A7C140C92401C}"
cd "$(git rev-parse --show-toplevel)"

rm -rf build/ios
flutter pub get
# The engine core builds when CocoaPods reads its podspec, but `flutter build` skips `pod install`
# while the Podfile is unchanged, so rebuild it here whenever its Rust or C sources are newer.
packages/dovo_media_engine/core/build-apple.sh --if-stale
defines=()
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] || defines+=("--dart-define=$line")
done < scripts/release_defines.txt
flutter build ios --release "${defines[@]}"
xcrun devicectl device install app --device "$device" build/ios/iphoneos/Runner.app
