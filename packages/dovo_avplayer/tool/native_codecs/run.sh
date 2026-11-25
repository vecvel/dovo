#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
xcrun swiftc -O -o "$out" "$here/main.swift" "$src/NativePcm.swift" "$src/NativeSamples.swift" \
  "$src/DtsFraming.swift" "$src/TrueHdFraming.swift" "$src/MkvDemuxer.swift" "$src/ByteSource.swift" \
  "$src/NativeFormats.swift" "$src/NativeAudioDecoder.swift" "$src/TrueHdDecoder.swift" "$src/DtsTables.swift" "$src/TrueHdTables.swift" "$src/DtsCoreDecoder.swift" "$src/DtsSubstream.swift" "$src/DtsLosslessDecoder.swift" "$src/DtsDecoder.swift" "$src/NativeRewrapper.swift" "$src/NativeMkvProbe.swift" \
  "$src/NativeVideoDecoder.swift" "$src/VfwBitmapHeader.swift" "$src/VideoBitReader.swift" "$src/VideoFrameBuffers.swift" \
  "$src/Vc1Tables.swift" "$src/Vc1CoefficientTables.swift" "$src/Vc1FieldTables.swift" "$src/Vc1Codes.swift" \
  "$src/Vc1Headers.swift" "$src/Vc1Context.swift" "$src/Vc1Picture.swift" "$src/Vc1PictureHeader.swift" \
  "$src/Vc1Transform.swift" "$src/Vc1Filters.swift" "$src/Vc1Interpolation.swift" "$src/Vc1Blocks.swift" \
  "$src/Vc1Prediction.swift" "$src/Vc1MotionCompensation.swift" "$src/Vc1Macroblocks.swift" \
  "$src/Vc1Interlaced.swift" "$src/Vc1PostFilter.swift" "$src/Vc1IntraX8Tables.swift" \
  "$src/Vc1IntraX8.swift" "$src/Vc1Sprites.swift" "$src/Vc1Decoder.swift" 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
