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
LANG=en_US.UTF-8 pod install --project-directory=ios
flutter build ios --release \
  --dart-define=DOVO_NATIVE_ENGINE=true \
  --dart-define=DOVO_EDITOR=true \
  --dart-define=DOVO_AUTO_CAPTIONS=true \
  --dart-define=DOVO_WIFI_SHARE=true
# pod install rewrites the lock with this machine's resolution; the repo keeps its own.
git checkout -- ios/Podfile.lock 2>/dev/null || true
xcrun devicectl device install app --device "$device" build/ios/iphoneos/Runner.app
