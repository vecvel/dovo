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

## Direction: all our own code (owner, 2026-11-24)

The whole engine becomes our own native code: readers, decoders, the subtitle renderer and the
AirPlay and remux pipeline. That includes rare codecs, so nothing is blocked from playing.

- **Allowed:** Apple's frameworks (VideoToolbox, AudioToolbox, AVFoundation, CoreText, Metal).
- **Removed step by step:** third-party licences (libmpv, FFmpeg, libass, dav1d…).
- **Until then:** libmpv stays as the fallback until our own decoder for a format lands, so every
  file keeps playing at every step.
- **Performance target:**
  - Hardware wherever the chip has it.
  - Elsewhere, software decoders written for Apple silicon, using NEON SIMD and Metal compute for
    the heavy stages (transforms, motion compensation, filters).
  - Heat control from the thermal state and Low Power Mode.

## Roadmap

Foundation pieces come first because every later step reuses them.

| Step | What | Estimate |
|---|---|---|
| F | **Foundation:** our own MP4 / fragmented-MP4 writer (rewrap without re-encoding), a byte-source layer (files, plus http range reads for links), and decoded-frame and decoded-audio paths into the same renderers. **First users:** MKV import into the editor, Save as MP4 and Save to Photos. **Done 2026-11-24:** rewrap via AVAssetWriter (Apple's writer, no re-encode; a fragmented-MP4 writer of our own is not needed yet), `ByteSource` (files + http range reads), decoded-frame and decoded-audio paths; MKV import, Save as MP4 and Save to Photos use it. | done |
| 2 | Links; FLAC, Opus and ALAC through AudioToolbox; sidecar subtitles; HDR10, HLG and Dolby Vision; **our own PGS** picture subtitles **Done 2026-11-24:** all listed. Opus plays natively in mono and stereo (multichannel Opus stays on libmpv); links that need custom headers stay on libmpv. Dolby Vision still needs a real-device check. | done |
| 2b | **Our own ASS/SSA renderer** on CoreText: styles, positioning, outlines, shadows, basic animation and karaoke. It replaces libass. **Done 2026-11-24:** `NativeAssRenderer` with embedded fonts; libass is still used by the libmpv fallback until step 6. | done |
| 3a | **Our own DTS decoder:** core, then the DTS-HD MA lossless extension. **Done 2026-11-24.** Core (`DtsCoreDecoder.swift`, ETSI TS 102 114 V1.6.1): up to 5.1, matches reference decodes within 2×10⁻⁶ on real discs (DTS, DTS-ES, 96/24, and the cores of DTS-HD MA 5.0/5.1/7.1). DTS-HD MA (`DtsSubstream.swift`, `DtsLosslessDecoder.swift`, `DtsDecoder.swift`): extension substream and asset descriptors, XLL channel sets, Rice/hybrid/linear residuals, fixed and adaptive prediction, pairwise decorrelation, MSB/LSB assembly, core + residual, embedded downmix reversal (7.1); channel sets coded as audio are bit-exact (99.9 %). **Not bit-exact over a core:** the residual is relative to DTS's integer reference core, which the standard does not define; with our float core, 16-bit MA is exact on 98.9 % of samples (rest ±1), 24-bit MA within about −76 dBFS at the 99.9th percentile (median −108 dBFS). The LFE interpolator of the reference also differs from the D.8 table. 96 kHz MA over a 48 kHz core plays its core for now (core interpolation not written). Tables come from `gen_dts_tables.py` (spec text, two V1.6.1 print errors corrected from V1.2.1; D.11 downmix tables); the ADPCM and high-frequency VQ codebooks are FFmpeg's two number tables, credited on the Licences screen. | done (near-lossless over a core) |
| 3b | **Our own TrueHD (MLP) decoder:** up to 7.1; Atmos plays as its 7.1 bed. **Done 2026-11-24:** bit-exact against reference decodes (44.1–192 kHz, 2.0 / 5.0 / 5.1), and on a real Dolby TrueHD 5.1 movie track 4 of 6 channels are bit-exact; the two matrixed channels (L/R) differ by at most one 16-bit step because Dolby's type-1 matrix noise uses an unpublished 256-entry table (type-0 noise is generated). Real Atmos samples are still to check. **Not for a release before Dolby licensing is settled.** | done |
| 4 | AirPlay to a TV for every file: our own HLS segmenter on the local network, with Apple hardware encoders where the TV needs another codec. Needs the Local Network permission. | ~1–1.5 weeks |
| 5a | **Our own readers:** MPEG-TS/M2TS, AVI, FLV, OGG, ASF/WMV | ~2–3 weeks |
| 5b | **Our own MPEG-2 video decoder** (VideoToolbox where available) and Vorbis audio decoder | ~3–4 weeks |
| 5c | **Our own VP8 and VP9 decoders** (Apple's VP9 decoder where the system offers it) | ~6–8 weeks |
| 5d | **Our own VC-1/WMV, WMA and Theora decoders** | ~5–7 weeks |
| 6 | libmpv removed: every format runs on our engine, and the app gets smaller | ~1 week |
| 7 | **Our own AV1 decoder** (Metal-assisted). dav1d bridges AV1 on iPhones without AV1 hardware until then. | ~3–6 months |

**Total without AV1:** about 30–40 weeks. Each step is a milestone checked on the owner's iPhone,
behind a flag until finished. The order follows what users meet most (subtitles and movie audio
first, old formats later).
