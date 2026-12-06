#!/bin/sh
# Builds the core (with the C kernels) for iOS devices, the iOS simulator (arm64 and x86_64) and
# macOS (arm64), and wraps the static libraries in ../Frameworks/DovoCore.xcframework (git-ignored),
# which ../Package.swift links. scripts/build_phone.sh and the release lanes (ios/fastlane) run it
# with --if-stale before `flutter build ios`; run it yourself after changing the core's sources.
#
#   core/build-apple.sh             build
#   core/build-apple.sh --if-stale  build only when a source is newer than the framework, or it was
#                                   built with other features
#   DOVO_CORE_FEATURES              the core's cargo features (the benches': draw-bench)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../Frameworks/DovoCore.xcframework"
stamp="$out/Info.plist"
features="${DOVO_CORE_FEATURES:-}"
if [ "$1" = "--if-stale" ] && [ -f "$stamp" ] && [ "$(cat "$out.features" 2>/dev/null)" = "$features" ]; then
  newer=$(find "$here/Cargo.toml" "$here/Cargo.lock" "$here/base" "$here/av" "$here/draw" "$here/font" "$here/image" "$here/ffi" "$here/include" "$here/../kernels" -newer "$stamp" -type f 2>/dev/null | head -1)
  [ -z "$newer" ] && exit 0
fi
# Xcode's environment (SDKROOT, ARCHS…) names one platform; cargo picks each target's own.
cargo="${CARGO:-$HOME/.cargo/bin/cargo}"
run() {
  env -i HOME="$HOME" PATH="$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    ${CARGO_BUILD_JOBS:+CARGO_BUILD_JOBS="$CARGO_BUILD_JOBS"} \
    IPHONEOS_DEPLOYMENT_TARGET=15.0 MACOSX_DEPLOYMENT_TARGET=11.0 "$@"
}
cd "$here"
for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin; do
  run "$cargo" build --release --locked --target "$target" -p dovo_core ${features:+--features "$features"}
done
lib=libdovo_core.a
sim="$here/target/apple-ios-sim"
mkdir -p "$sim"
xcrun lipo -create "target/aarch64-apple-ios-sim/release/$lib" "target/x86_64-apple-ios/release/$lib" -output "$sim/$lib"
rm -rf "$out"
xcrun xcodebuild -create-xcframework \
  -library "target/aarch64-apple-ios/release/$lib" -headers "$here/include" \
  -library "$sim/$lib" -headers "$here/include" \
  -library "target/aarch64-apple-darwin/release/$lib" -headers "$here/include" \
  -output "$out" > /dev/null
printf '%s' "$features" > "$out.features"
echo "built $out"
