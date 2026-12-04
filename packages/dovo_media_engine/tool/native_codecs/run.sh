#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it: the
# harness files (main.swift, the disc fixtures and checks) plus every engine source in apple/ (all
# its domain folders but the render layer in Render/, which needs UIKit, Metal and Core Image)
# except the AirPlay cast and the ones that need UIKit/AVKit (the player, the subtitle renderer
# with what draws through it), the engine core (core/, Rust, built for this Mac
# with the SIMD kernels of kernels/ in it; Swift sees dovo_core.h and dovo_simd.h, as the Swift
# package's modules do in the app) and the kernel checks in tool/native_codecs/simd.
# DOVO_HARNESS_OUT names the binary (drivers build once and run it many times); DOVO_HARNESS_FLAGS
# adds Swift compiler flags (-g, -sanitize=address for the fuzzer) and DOVO_HARNESS_CFLAGS clang
# flags for the C kernels (-g -fsanitize=address, so the address sanitizer covers them too);
# DOVO_HARNESS_BUILD_ONLY=1 skips the run.
#
#   tool/native_codecs/run.sh simd [name]     kernel equality checks and speed-ups (all, or matching)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../apple"
kernels="$here/../../kernels"
out="${DOVO_HARNESS_OUT:-${TMPDIR:-/tmp}/dovo_native_codecs}"
core="$here/../../core"
# The core with the kernels built in; a sanitizer build of the kernels gets its own target folder
# and the fuzz profile (overflow checks and debug assertions on).
target="$core/target/harness"
profile=release
if [ -n "$DOVO_HARNESS_CFLAGS" ]; then
  target="$core/target/harness-sanitized"
  profile=fuzz
fi
DOVO_KERNEL_CFLAGS="$DOVO_HARNESS_CFLAGS" CARGO_TARGET_DIR="$target" \
  "${CARGO:-$HOME/.cargo/bin/cargo}" build --quiet --profile "$profile" --locked --manifest-path "$core/Cargo.toml"
bridge="$out.bridge.h"
printf '#include "%s"\n#include "%s"\n' "$kernels/base/dovo_simd.h" "$core/include/dovo_core.h" > "$bridge"
sources=$(find "$src" -path "$src/Render" -prune -o -name "*.swift" -print0 | xargs -0 grep -L "^import UIKit\|^import AVKit\|^import Flutter" | grep -v "/NativeSubtitles.swift$" | grep -v "/NativeAirPlayCast.swift$")
# shellcheck disable=SC2086
xcrun swiftc -O -enforce-exclusivity=unchecked $DOVO_HARNESS_FLAGS -I "$core/include" -import-objc-header "$bridge" -o "$out" \
  "$here"/*.swift "$here"/simd/*.swift $sources "$target/$profile/libdovo_core.a" 2> "$out.log" \
  || { grep -v warning "$out.log"; exit 1; }
[ -n "$DOVO_HARNESS_BUILD_ONLY" ] && exit 0
exec "$out" "$@"
