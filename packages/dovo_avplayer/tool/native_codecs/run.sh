#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
xcrun swiftc -O -o "$out" "$here/main.swift" "$src/NativePcm.swift" "$src/NativeSamples.swift" \
  "$src/DtsFraming.swift" "$src/TrueHdFraming.swift" "$src/MkvDemuxer.swift" "$src/ByteSource.swift" \
  "$src/NativeFormats.swift" "$src/NativeAudioDecoder.swift" "$src/TrueHdDecoder.swift" "$src/DtsTables.swift" "$src/TrueHdTables.swift" "$src/DtsCoreDecoder.swift" "$src/DtsSubstream.swift" "$src/DtsLosslessDecoder.swift" "$src/DtsDecoder.swift" "$src/NativeRewrapper.swift" "$src/NativeMkvProbe.swift" \
  "$src/MediaReader.swift" "$src/NativeVideoConfig.swift" "$src/AudioFraming.swift" "$src/RiffFormats.swift" "$src/MpegTsDemuxer.swift" \
  "$src/AviDemuxer.swift" "$src/FlvDemuxer.swift" "$src/OggDemuxer.swift" "$src/AsfDemuxer.swift" 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
