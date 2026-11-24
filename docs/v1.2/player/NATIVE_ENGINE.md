# Native engine (iOS)

Owner decision, 2026-11-24: a hybrid player where each file takes the cheapest path, with Picture in
Picture for every format.

| File | Path |
|---|---|
| MP4, MOV and M4V in formats iOS plays itself | AVPlayer, as before. Keeps AirPlay video to the TV. |
| MKV and WebM with H.264 or HEVC video, and AAC, AC3, E-AC3 or MP3 audio | **Native engine**: our own Matroska reader, Apple's hardware decoder, PiP |
| Everything else | libmpv, as before, until later phases cover it |

The native engine is behind `DOVO_NATIVE_ENGINE`, which is off by default. The owner's builds pass
`--dart-define=DOVO_NATIVE_ENGINE=true`.

## Phase 1: built 2026-11-24

**Scope.** Local MKV and WebM files whose video the device decodes in hardware (H.264 or HEVC), and
whose every audio track is AAC, AC3, E-AC3 or MP3.

A file with any other audio track (Opus, FLAC, DTS, TrueHD…) stays with libmpv, so no track is ever
lost. Links stay with libmpv in this phase.

**How it plays.** The code lives in `packages/dovo_avplayer/ios/Classes/Native/`.

- **`MkvDemuxer.swift`** is our own Matroska reader:
  - It reads the EBML header, Info, Tracks, SeekHead, Cues and Clusters.
  - It handles SimpleBlock and BlockGroup, Xiph/EBML/fixed lacing and header-stripping compression.
  - It reads through `pread` with a 512 KB read-ahead window, with no memory mapping, so files of
    any size work.
  - It finds Cues through the SeekHead, or by walking the top-level elements.
- **`NativeFormats.swift`** builds the format descriptions:
  - H.264 from avcC and HEVC from hvcC, checked with `VTIsHardwareDecodeSupported`;
  - AAC with an esds cookie built from the AudioSpecificConfig;
  - AC3, E-AC3 and MP3;
  - the anamorphic pixel aspect;
  - SRT text and the text of SSA/ASS lines.
- **`NativeMkvPlayer.swift`** plays the file:
  - **Video:** compressed frames go to `AVSampleBufferDisplayLayer`, which decodes them on the media
    engine and composites them with no copy through the CPU.
  - **Audio:** goes to `AVSampleBufferAudioRenderer`.
  - **Clock:** one `AVSampleBufferRenderSynchronizer` drives both.
  - **Reading:** a demux queue reads about a second ahead on a 25 ms pump, slowed to 150 ms while
    paused.
  - **Seeking:** jumps to the cue before the target, flushes both renderers, and decodes from that
    keyframe. Frames before the target are marked "do not display", so seeks land on the exact
    frame.
  - **PiP:** an `AVPictureInPictureController` with a sample-buffer content source (iOS 15), with
    play, pause, the time range and skipping.
  - **Background:** without PiP the video is dropped and only the sound plays. On return, an exact
    seek brings the picture back.
  - **Snapshot:** a second reader and a `VTDecompressionSession` decode the frame at the playhead to
    PNG, so playback is never disturbed. Save frame and resume thumbnails use it.
  - **Subtitles:** drawn by the surface above the picture. They follow libmpv's choice: a forced
    track first, otherwise the one flagged default.
  - **Errors:** a renderer that fails is restarted from the playhead. After three failures in a row
    the player reports `decode`.

**Wiring.**

- `AvPlayerSession` hands a local `.mkv` or `.webm` file to the native player. Every call and the
  state go through the same Pigeon contract, so the Dart `AvPlayerEngine` drives it unchanged.
- `AvCanPlayProbe` asks the native probe for those files.
- `routeFor(source, nativeEngine:)` sends a local MKV or WebM to the native side first. A file the
  probe refuses plays on libmpv.

**Tests.**

- `packages/dovo_engine/test/engine_route_test.dart` and `hybrid_playback_engine_test.dart` check the
  routing on and off, and that a refused MKV, a link and an AVI go to libmpv.
- `integration_test/native_engine/native_engine_smoke_test.dart` runs on the iPhone 17 Pro simulator
  with generated MKVs. It checks:
  - H.264, AAC and SRT play, with 30 s duration, tracks and the default subtitle shown;
  - 1× timing;
  - an exact seek;
  - pause holding its position;
  - the PNG snapshot;
  - 2× speed;
  - HEVC with two AC3 tracks, switching audio tracks and reaching the end;
  - the probe refusing an Opus file.

## Later phases

| Phase | What | Estimate |
|---|---|---|
| 2 | Every audio codec (FLAC, Opus, Vorbis, DTS, TrueHD decoded to PCM), ASS styling, PGS picture subtitles, HDR and Dolby Vision, links (range reads), sidecar subtitles | ~1.5 weeks |
| 3 | Optimised software decoding for what the chip lacks (dav1d AV1, VP9, old formats), heat control from the thermal state and Low Power Mode | ~1 week |
| 4 | AirPlay to a TV for every file: on-the-fly remux to HLS on the local network, and audio or video transcoding where the TV needs it. Needs the Local Network permission. | ~2 weeks |
| 5 | Our own TS and AVI readers, a slim FFmpeg for the long tail, removing libmpv | ~2 weeks |
