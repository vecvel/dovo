#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it: the
# harness files (main.swift, the disc fixtures and checks) plus every engine source in apple/ (all
# its domain folders) except the AirPlay cast and the ones that need UIKit/AVKit (the player, the
# subtitle renderer with what draws through it), the SIMD kernels in kernels/ (C, compiled with clang
# and seen by Swift through dovo_simd.h, as the pod's umbrella header does in the app) and the
# kernel checks in tool/native_codecs/simd. DOVO_HARNESS_OUT names the binary (drivers build once
# and run it many times); DOVO_HARNESS_FLAGS adds Swift compiler flags (-g, -sanitize=address for
# the fuzzer) and DOVO_HARNESS_CFLAGS clang flags for the C kernels (-g -fsanitize=address, so the
# address sanitizer covers them too); DOVO_HARNESS_BUILD_ONLY=1 skips the run.
#
#   tool/native_codecs/run.sh simd [name]     kernel equality checks and speed-ups (all, or matching)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../apple"
kernels="$here/../../kernels"
out="${DOVO_HARNESS_OUT:-${TMPDIR:-/tmp}/dovo_native_codecs}"
objs="$out.objs"
rm -rf "$objs" && mkdir -p "$objs"
for c in "$kernels"/*.c; do
  [ -e "$c" ] || continue
  # shellcheck disable=SC2086
  xcrun clang -O3 -std=c11 -Wall -Werror $DOVO_HARNESS_CFLAGS -c "$c" -o "$objs/$(basename "$c" .c).o"
done
sources=$(find "$src" -name "*.swift" -print0 | xargs -0 grep -L "^import UIKit\|^import AVKit\|^import Flutter" | grep -v "/NativeSubtitles.swift$" | grep -v "/NativeAirPlayCast.swift$")
# shellcheck disable=SC2086
xcrun swiftc -O -enforce-exclusivity=unchecked $DOVO_HARNESS_FLAGS -import-objc-header "$kernels/dovo_simd.h" -o "$out" \
  "$here"/*.swift "$here"/simd/*.swift $sources $(ls "$objs"/*.o 2>/dev/null) 2> "$out.log" \
  || { grep -v warning "$out.log"; exit 1; }
[ -n "$DOVO_HARNESS_BUILD_ONLY" ] && exit 0
exec "$out" "$@"
