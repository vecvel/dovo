#!/bin/sh
# Builds the core (with the C kernels) for Android arm64-v8a and armeabi-v7a with cargo-ndk, as
# static libraries under target/android/<abi>/libdovo_core.a for the Android layer's JNI build.
# Needs the NDK (ANDROID_NDK_HOME, or the newest one under ~/Library/Android/sdk/ndk).
set -e
here="$(cd "$(dirname "$0")" && pwd)"
if [ -z "$ANDROID_NDK_HOME" ]; then
  ANDROID_NDK_HOME="$(ls -d "$HOME"/Library/Android/sdk/ndk/* 2>/dev/null | sort -V | tail -1)"
  export ANDROID_NDK_HOME
fi
cd "$here"
cargo ndk --platform 24 -t arm64-v8a -t armeabi-v7a build --release --locked
for pair in aarch64-linux-android:arm64-v8a armv7-linux-androideabi:armeabi-v7a; do
  mkdir -p "target/android/${pair#*:}"
  cp "target/${pair%%:*}/release/libdovo_core.a" "target/android/${pair#*:}/"
done
echo "built $here/target/android"
