#!/bin/sh
# Builds the native codec harness for macOS from the app's own Swift files and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
src="$here/../../ios/Classes/Native"
out="${TMPDIR:-/tmp}/dovo_native_codecs"
xcrun swiftc -O -o "$out" "$here/main.swift" "$src/NativePcm.swift" "$src/NativeSamples.swift" \
  "$src/DtsFraming.swift" "$src/TrueHdFraming.swift" "$src/MkvDemuxer.swift" "$src/ByteSource.swift" \
  "$src/NativeFormats.swift" "$src/NativeAudioDecoder.swift" "$src/TrueHdDecoder.swift" "$src/DtsTables.swift" "$src/TrueHdTables.swift" "$src/DtsCoreDecoder.swift" "$src/DtsSubstream.swift" "$src/DtsLosslessDecoder.swift" "$src/DtsDecoder.swift" "$src/NativeRewrapper.swift" "$src/NativeMkvProbe.swift" \
  "$src/NativeMdct.swift" "$src/NativeRawBits.swift" "$src/NativeVlc.swift" "$src/NativeSpeakerLayouts.swift" \
  "$src/VorbisCodebook.swift" "$src/VorbisFloor.swift" "$src/VorbisSetup.swift" "$src/VorbisDecoder.swift" \
  "$src/OpusMultistreamDecoder.swift" "$src/WmaTables.swift" "$src/WmaFormat.swift" "$src/WmaDecoder.swift" \
  "$src/WmaProDecoder.swift" "$src/WmaLosslessDecoder.swift" 2> "$out.log" || { grep -v warning "$out.log"; exit 1; }
exec "$out" "$@"
