#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
xcrun swiftc -O -o "$out" "$here/main.swift" "$src/NativePcm.swift" "$src/NativeSamples.swift" \
  "$src/NativeVideoDecoder.swift" "$src/NativeVideoPipeline.swift" "$src/NativePicturePool.swift" "$src/NativeDeinterlacer.swift" "$src/NativeHardwareVideoDecoder.swift" "$src"/Mpeg2Video*.swift "$src"/Theora*.swift \
  "$src/DtsFraming.swift" "$src/TrueHdFraming.swift" "$src/MkvDemuxer.swift" "$src/ByteSource.swift" \
  "$src/NativeFormats.swift" "$src/NativeAudioDecoder.swift" "$src/TrueHdDecoder.swift" "$src/DtsTables.swift" "$src/TrueHdTables.swift" "$src/DtsCoreDecoder.swift" "$src/DtsSubstream.swift" "$src/DtsLosslessDecoder.swift" "$src/DtsDecoder.swift" "$src/NativeRewrapper.swift" "$src/NativeMkvProbe.swift" 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
