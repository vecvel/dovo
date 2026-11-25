#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
xcrun swiftc -O -enforce-exclusivity=unchecked -o "$out" "$here/main.swift" "$src/NativePcm.swift" "$src/NativeSamples.swift" \
  "$src/DtsFraming.swift" "$src/TrueHdFraming.swift" "$src/MkvDemuxer.swift" "$src/ByteSource.swift" \
  "$src/NativeFormats.swift" "$src/NativeAudioDecoder.swift" "$src/TrueHdDecoder.swift" "$src/DtsTables.swift" "$src/TrueHdTables.swift" "$src/DtsCoreDecoder.swift" "$src/DtsSubstream.swift" "$src/DtsLosslessDecoder.swift" "$src/DtsDecoder.swift" "$src/NativeRewrapper.swift" "$src/NativeMkvProbe.swift" \
  "$src/NativeVideoDecoder.swift" "$src/VpxBoolDecoder.swift" "$src/VpxPicture.swift" "$src/VpxParallel.swift" "$src/VpxSimd.swift" "$src/VpxPixelOutput.swift" "$src/Vp8Tables.swift" "$src/Vp8Decoder.swift" "$src/Vp8Modes.swift" "$src/Vp8Reconstruction.swift" "$src/Vp8LoopFilter.swift" "$src/Vp9Tables.swift" "$src/Vp9Constants.swift" "$src/Vp9Butterflies.swift" "$src/Vp9Probabilities.swift" "$src/Vp9FrameState.swift" "$src/Vp9Tile.swift" "$src/Vp9Residual.swift" "$src/Vp9Transform.swift" "$src/Vp9Prediction.swift" "$src/Vp9Reconstruction.swift" "$src/Vp9LoopFilter.swift" "$src/Vp9Decoder.swift" 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
