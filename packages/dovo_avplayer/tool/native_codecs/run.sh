#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it: the
# harness files (main.swift, the disc fixtures and checks) plus every engine source in
# ios/Classes/Native except the ones that need UIKit/AVKit (the player and the subtitle renderer
# with what draws through it).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
sources=$(grep -L "^import UIKit\|^import AVKit\|^import Flutter" "$src"/*.swift | grep -v "/NativeSubtitles.swift$")
# shellcheck disable=SC2086
xcrun swiftc -O -enforce-exclusivity=unchecked -o "$out" "$here"/*.swift $sources 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
