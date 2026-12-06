#!/bin/sh
# Builds the core (with the C kernels) for Android arm64-v8a and armeabi-v7a with cargo-ndk: the
# static libraries under target/android/<abi>/libdovo_core.a for the Android layer's JNI build,
# and libdovo_core.so beside them, which exports only the C interface (dovo_*) for the Dart
# layer's lookups by name (16 KB page aligned).
# Needs the NDK (ANDROID_NDK_HOME, or the newest one under ~/Library/Android/sdk/ndk).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
if [ -z "$ANDROID_NDK_HOME" ]; then
  ANDROID_NDK_HOME="$(ls -d "$HOME"/Library/Android/sdk/ndk/* 2>/dev/null | sort -V | tail -1)"
  export ANDROID_NDK_HOME
fi
api=24
cd "$here"
cargo ndk --platform $api -t arm64-v8a -t armeabi-v7a build --release --locked
bin="$(ls -d "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin | head -1)"
exports="$here/target/android/exports.map"
mkdir -p "$here/target/android"
printf '{\n  global: dovo_*;\n  local: *;\n};\n' > "$exports"
for triple in aarch64-linux-android:arm64-v8a:aarch64-linux-android armv7-linux-androideabi:armeabi-v7a:armv7a-linux-androideabi; do
  rust=${triple%%:*}
  rest=${triple#*:}
  abi=${rest%%:*}
  clang=${rest#*:}
  out="target/android/$abi"
  mkdir -p "$out"
  cp "target/$rust/release/libdovo_core.a" "$out/"
  "$bin/clang" --target="$clang$api" -shared -o "$out/libdovo_core.so" \
    -Wl,--whole-archive "$out/libdovo_core.a" -Wl,--no-whole-archive \
    -Wl,--version-script="$exports" -Wl,--gc-sections -Wl,-z,max-page-size=16384 \
    -Wl,-soname,libdovo_core.so -lm -ldl -llog -s
done
echo "built $here/target/android"
