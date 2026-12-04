#!/usr/bin/env bash
# OWNER: IOS-09
#
# Prebuilds the Dovo Core Image kernels (DovoKernels.metal) into one `-fcikernel` metallib per
# SDK in the dovo_render plugin's resources (packages/dovo_render/ios/dovo_render/Sources/dovo_render/
# Prebuilt/, the folder the module bundle copies), plus BUILD_INFO.txt next to this script with the
# source and output SHA-256 (IOS-01 §3, V-N9, ARCH §13.2). The app build never compiles .metal files
# (Xcode 26 ships no Metal toolchain); run this by hand whenever DovoKernels.metal changes and commit
# the metallibs and BUILD_INFO.txt.
#
# Needs the Metal Toolchain component (`xcodebuild -downloadComponent MetalToolchain`) or
# DV_METAL_TOOLCHAIN pointing at a mounted Metal.xctoolchain.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/DovoKernels.metal"
OUT="$HERE/../../../../../dovo_render/ios/dovo_render/Sources/dovo_render/Prebuilt"
BASE=dv_kernels
MIN_IOS=15.0

if [[ -n "${DV_METAL_TOOLCHAIN:-}" ]]; then
  METAL="$DV_METAL_TOOLCHAIN/usr/bin/metal"
  METALLIB="$DV_METAL_TOOLCHAIN/usr/bin/metallib"
elif xcrun metal --version >/dev/null 2>&1; then
  METAL="xcrun metal"
  METALLIB="xcrun metallib"
else
  echo "No Metal compiler: install the Metal Toolchain component or set DV_METAL_TOOLCHAIN" >&2
  exit 1
fi

mkdir -p "$OUT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# -fcikernel records the source path: compile a copy from a neutral folder so the metallibs carry no
# checkout path and are reproducible across machines.
mkdir -p "$TMP/src"
cp "$SRC" "$TMP/src/"
for pair in "iphoneos:air64-apple-ios${MIN_IOS}" "iphonesimulator:air64-apple-ios${MIN_IOS}-simulator"; do
  sdk="${pair%%:*}"
  triple="${pair#*:}"
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  (cd "$TMP/src" && $METAL -c -fcikernel -ffile-prefix-map="$TMP/src"=. -target "$triple" -isysroot "$sysroot" \
    DovoKernels.metal -o "$TMP/$BASE.$sdk.air")
  $METALLIB -cikernel "$TMP/$BASE.$sdk.air" -o "$OUT/$BASE.$sdk.metallib"
done
{
  echo "source: $(basename "$SRC")"
  echo "source_sha256: $(shasum -a 256 "$SRC" | cut -d' ' -f1)"
  echo "compiler: $($METAL --version 2>&1 | head -1)"
  echo "flags: metal -c -fcikernel -target air64-apple-ios${MIN_IOS}[-simulator] / metallib -cikernel"
  echo "min_ios: $MIN_IOS"
  for f in "$OUT"/*.metallib; do echo "$(basename "$f"): $(shasum -a 256 "$f" | cut -d' ' -f1)"; done
} > "$HERE/BUILD_INFO.txt"
ls -la "$OUT"
