#!/bin/bash
# Builds ios/Frameworks/Dav1d.xcframework: the AV1 decoder for iPhones without hardware AV1 (before
# the A17 Pro), from VideoLAN's official dav1d release, as static libraries for iOS devices and the
# Apple-silicon simulator. A build output (git-ignored), like WhisperCore.xcframework.
#
#   tool/build_dav1d_xcframework.sh [--if-missing]
#
# Needs Xcode and meson + ninja (any recent version; `pip install meson ninja` in a venv is enough,
# put its bin/ on PATH). Downloads the release tarball once into ~/.cache/dovo and checks its
# SHA-256. Licence: BSD-2-Clause (shown on the Licences screen).
set -euo pipefail

VERSION=1.5.1
SHA256=fa635e2bdb25147b1384007c83e15de44c589582bb3b9a53fc1579cb9d74b695
URL="https://code.videolan.org/videolan/dav1d/-/archive/$VERSION/dav1d-$VERSION.tar.gz"
MIN_IOS=15.0

HERE="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$HERE/ios/Frameworks/Dav1d.xcframework"
if [[ "${1:-}" == "--if-missing" && -d "$OUT" ]]; then exit 0; fi

command -v meson >/dev/null && command -v ninja >/dev/null || {
  echo "dav1d: meson and ninja are needed (pip install meson ninja)" >&2
  exit 1
}

CACHE="$HOME/.cache/dovo"
mkdir -p "$CACHE"
TARBALL="$CACHE/dav1d-$VERSION.tar.gz"
if [[ ! -f "$TARBALL" ]]; then curl -sSfL -o "$TARBALL.part" "$URL" && mv "$TARBALL.part" "$TARBALL"; fi
echo "$SHA256  $TARBALL" | shasum -a 256 -c - >/dev/null || { echo "dav1d: checksum mismatch" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tar xzf "$TARBALL" -C "$WORK"
SRC="$WORK/dav1d-$VERSION"

# One static library per slice: device arm64, simulator arm64.
build() { # $1 name, $2 sdk, $3 target triple
  local sdk_path cc cross
  sdk_path="$(xcrun --sdk "$2" --show-sdk-path)"
  cc="$(xcrun --sdk "$2" -f clang)"
  cross="$WORK/$1.ini"
  cat >"$cross" <<EOF
[binaries]
c = '$cc'
ar = '$(xcrun --sdk "$2" -f ar)'
strip = '$(xcrun --sdk "$2" -f strip)'

[built-in options]
c_args = ['-target', '$3', '-isysroot', '$sdk_path']
c_link_args = ['-target', '$3', '-isysroot', '$sdk_path']

[host_machine]
system = 'darwin'
subsystem = '$( [[ $2 == iphoneos ]] && echo ios || echo ios-simulator )'
kernel = 'xnu'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF
  meson setup "$WORK/build-$1" "$SRC" --cross-file "$cross" --buildtype release --default-library static \
    -Denable_tools=false -Denable_tests=false -Denable_examples=false -Dbitdepths=8,16 -Dlogging=false >/dev/null
  ninja -C "$WORK/build-$1" >"$WORK/$1-ninja.log" 2>&1 || { tail -30 "$WORK/$1-ninja.log" >&2; exit 1; }
  mkdir -p "$WORK/$1/Headers/dav1d"
  cp "$WORK/build-$1/src/libdav1d.a" "$WORK/$1/libdav1d.a"
  cp "$SRC"/include/dav1d/*.h "$WORK/$1/Headers/dav1d/"
  # Generated headers (version.h) land in the build tree.
  find "$WORK/build-$1/include" -name '*.h' -path '*dav1d*' -exec cp {} "$WORK/$1/Headers/dav1d/" \;
  cat >"$WORK/$1/Headers/module.modulemap" <<'EOF'
module Dav1d {
  header "dav1d/dav1d.h"
  link "dav1d"
  export *
}
EOF
}

build device iphoneos "arm64-apple-ios$MIN_IOS"
build simulator iphonesimulator "arm64-apple-ios$MIN_IOS-simulator"

rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
xcodebuild -create-xcframework \
  -library "$WORK/device/libdav1d.a" -headers "$WORK/device/Headers" \
  -library "$WORK/simulator/libdav1d.a" -headers "$WORK/simulator/Headers" \
  -output "$OUT" >/dev/null
echo "dav1d $VERSION: $OUT"
