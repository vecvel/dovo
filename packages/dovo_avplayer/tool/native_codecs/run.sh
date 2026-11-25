#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it: main.swift
# and robust.swift plus every engine source in ios/Classes/Native except the ones that need UIKit/AVKit (the player
# and the subtitle renderer with what draws through it).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
# DOVO_HARNESS_OUT names the binary (drivers build once and run it many times); DOVO_HARNESS_FLAGS
# adds compiler flags (-sanitize=address for the fuzzer); DOVO_HARNESS_BUILD_ONLY=1 skips the run.
out="${DOVO_HARNESS_OUT:-${TMPDIR:-/tmp}/dovo_native_codecs}"
sources=$(grep -L "^import UIKit\|^import AVKit\|^import Flutter" "$src"/*.swift | grep -v "/NativeSubtitles.swift$")
# shellcheck disable=SC2086
xcrun swiftc -O -enforce-exclusivity=unchecked $DOVO_HARNESS_FLAGS -o "$out" "$here/main.swift" "$here/robust.swift" $sources 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
[ -n "$DOVO_HARNESS_BUILD_ONLY" ] && exit 0
exec "$out" "$@"
