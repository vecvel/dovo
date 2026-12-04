# Native engine (iOS)

Owner decision, 2026-11-24: a hybrid player where each file takes the cheapest path, with Picture in
Picture for every format.

| File | Path |
|---|---|
| MP4, MOV and M4V in formats iOS plays itself | AVPlayer, as before. Keeps AirPlay video to the TV. |
| MKV and WebM with H.264 or HEVC video, and AAC, AC3, E-AC3 or MP3 audio | **Native engine**: our own Matroska reader, Apple's hardware decoder, PiP |
| RealMedia (`.rm`, `.rmvb`, `.ra`): RealVideo 1.0–4.0; Cook, ATRAC3, RealAudio 14.4 / 28.8, Sipro, AAC, AC-3 | **Native engine**: our own RealMedia reader and decoders (see *RealMedia* below) |
| Everything else | libmpv, as before, until later phases cover it |

The native engine is behind `DOVO_NATIVE_ENGINE`, which is off by default. The owner's builds pass
`--dart-define=DOVO_NATIVE_ENGINE=true`.

## Phase 1: built 2026-11-24

**Scope.** Local MKV and WebM files whose video the device decodes in hardware (H.264 or HEVC), and
whose every audio track is AAC, AC3, E-AC3 or MP3.

A file with any other audio track (Opus, FLAC, DTS, TrueHD…) stays with libmpv, so no track is ever
lost. Links stay with libmpv in this phase.

**How it plays.** The code lives in `packages/dovo_media_engine/`: the Swift layer in `apple/` (by
domain: `Common/`, `Containers/`, `Video/`, `Audio/`, `Subtitles/`, `Streaming/`, `Share/`, `Player/`)
and the C kernels in `kernels/`. The Flutter package `dovo_playback` (its `ios/` bridge) imports it as the
`DovoMediaEngine` module and only converts its messages to the player's own values.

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
- **`NativePlayer.swift`** plays the file:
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

- `packages/dovo_playback/test/engine_route_test.dart` and `hybrid_playback_engine_test.dart` check the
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
| 2 | Links; FLAC, Opus and ALAC through AudioToolbox; sidecar subtitles; HDR10, HLG and Dolby Vision; **our own PGS** picture subtitles **Done 2026-11-24:** all listed. Opus plays natively in mono and stereo (multichannel Opus stays on libmpv; since step 3 every Opus track goes through Dovo's own decoder, see Known gaps); links that need custom headers stay on libmpv. Dolby Vision still needs a real-device check. | done |
| 2b | **Our own ASS/SSA renderer** on CoreText: styles, positioning, outlines, shadows, basic animation and karaoke. It replaces libass. **Done 2026-11-24:** `NativeAssRenderer` with embedded fonts; libass is still used by the libmpv fallback until step 6. | done |
| 3a | **Our own DTS decoder:** core, then the DTS-HD MA lossless extension. **Done, bit-exact (2026-11-24).** Core (`DtsCoreDecoder.swift`): the ETSI TS 102 114 V1.6.1 bitstream with the reference decoder's integer reconstruction (dequantization, ADPCM, joint subbands, the integer DCT and 32/64-band synthesis, LFE interpolation). DTS-HD MA (`DtsSubstream.swift`, `DtsLosslessDecoder.swift`, `DtsDecoder.swift`): extension substream and asset descriptors, XLL channel sets, residuals, prediction, decorrelation, core + residual at each set's resolution, MSB/LSB parts, hierarchical downmix reversal, first-frame recovery after a seek, 96 kHz XLL over a 48 kHz core (64-band synthesis). **Checked against reference decodes on real discs:** DTS 5.1, DTS-ES, 96/24 cores and a synthetic stream 100 % identical on every channel; DTS-HD MA 5.1 16-bit, 7.1 24-bit and 5.0 96 kHz 100 % identical on every complete frame. Tables: `gen_dts_tables.py` writes the Rust core's `dts/tables.rs`, deriving everything the standard prints (two V1.6.1 print errors corrected from V1.2.1) and computing the DCT matrices; the reference number tables it does not print come from a plain-numbers JSON and are listed on the Licences screen. Not yet: DTS-ES/XCH, XXCH, X96 and XBR extensions (their core plays), bands above 96 kHz (band 0 plays), DTS:X objects. | done |
| 3b | **Our own TrueHD (MLP) decoder:** up to 7.1; Atmos plays as its 7.1 bed. **Done, bit-exact (2026-11-24):** identical to reference decodes on a real Dolby TrueHD 5.1 movie track (including type-1 matrix noise) and on 44.1–192 kHz 2.0 / 5.0 / 5.1 / 7.1 test streams; type-0 and type-1 matrix noise are generated (`TrueHdTables.swift`). Real Atmos samples are still to check. **Not for a release before Dolby licensing is settled.** | done |
| 4 | AirPlay to a TV for every file: our own HLS segmenter on the local network, with Apple hardware encoders where the TV needs another codec. Needs the Local Network permission. **Code done and merged 2026-11-25** (with `gap-airplay` and `gap-fixes-2`: every container, text subtitles as WebVTT, mid-stream format changes); harness self-checks pass — a real Apple TV check is pending. | done (untested on TV) |
| 5a | **Our own readers:** MPEG-TS/M2TS, AVI, FLV, OGG, ASF/WMV **Code done and merged 2026-11-25** (TS/M2TS, AVI, FLV, Ogg, ASF, VOB/MPG, MP4/MOV); MPEG-PS video and TS past 13.25 h fixed on `reader-fixes` (merged); test pass pending. | done (untested) |
| 5b | **Our own MPEG-2 video decoder** (VideoToolbox where available) and Vorbis audio decoder **Code done and merged 2026-11-25** (with `gap-pictures`); test pass pending. | done (untested) |
| 5c | **Our own VP8 and VP9 decoders** (Apple's VP9 decoder where the system offers it) **Code done and merged 2026-11-25** (with `gap-vpx`); NEON kernels on `neon-kernels` (paused); test pass pending. | done (untested) |
| 5d | **Our own VC-1/WMV, WMA and Theora decoders** **Code done and merged 2026-11-25** (with `gap-vc1`, `gap-audio`, WMV1/WMV2/MP43); test pass pending. | done (untested) |
| 6 | libmpv removed: every format runs on our engine, and the app gets smaller. **Done on iOS 2026-11-25** (merged; see *Step 6* below): no libmpv/FFmpeg in the iOS app (85.6 → about 64 MB), the native engine is the hybrid's fallback, native audio/subtitle/picture settings, audio-only files, native thumbnails, the single video pipeline, faster link streaming. Android, macOS and Windows keep libmpv. | done on iOS (untested) |
| 7 | **Our own AV1 decoder** (Metal-assisted). Until then: VideoToolbox where the device has AV1 hardware (A17 Pro, M3 and later) and dav1d 1.5.1 elsewhere (**in since 2026-11-25**). | ~3–6 months |

**Total without AV1:** about 30–40 weeks. Each step is a milestone checked on the owner's iPhone,
behind a flag until finished. The order follows what users meet most (subtitles and movie audio
first, old formats later).

## Open limits (to solve later)

Everything we found while building steps 3–5 that is not solved yet, why, and how it could be.
Status as of 2026-11-24. Code from the parallel phase 5 builds (readers, AirPlay, DTS extensions,
video/audio decoders) is compile-checked only until the full test pass.

### Cannot be built from a public spec today

| Limit | Why | What plays instead | Route to solve |
|---|---|---|---|
| **DTS:X objects and IMAX Enhanced** (Blu-ray, objects inside DTS-HD MA) | The object metadata and the renderer are unpublished DTS (Xperi) trade secrets; no standard describes them and no public decoder renders them, so there is nothing to write from or check against. | The full channel-based presentation: the 7.1 bed plus the four DTS:X height channels (7.1.4), bit-exact where checkable. | A published spec or a licence. DTS:X Profile 2 (DTS-UHD) **is** public (ETSI TS 103 491) and is being built, which covers DTS:X in streaming/MP4 files, objects included. |
| **Dolby Atmos objects in TrueHD** (the extra substream with object audio and its metadata) | Same: Dolby's object metadata and renderer are not published. | The bit-exact 7.1 bed (substreams 0–2). | A Dolby spec or licence. Note: Atmos in E-AC-3 (streaming) is decoded and spatialized by iOS itself through AudioToolbox, so those files already play with Atmos when passed through. |

### Built on an assumption, not verifiable yet

| Limit | Detail | Route to solve |
|---|---|---|
| **DTS-HD MA at 384 kHz** | The standard prints only the 2-band assembly filter; four bands are assembled as a two-level tree of that filter. No reference decoder handles 384 kHz and no content is known. | Check against a real 384 kHz stream if one appears. |
| **DTS:X height channels, DTS-HD MA 176.4/192 kHz, TrueHD Atmos bed** | Written to match the reference decoder, but the installed reference build does not decode DTS:X heights and no 192 kHz / Atmos samples were tested. | Build a current reference decoder from its official source for the test pass, and find real samples. |
| **Bit-exactness of everything added in phase 5** | DTS extensions (XCH, XXCH, X96, XBR), the readers, AirPlay and the new decoders are compile-only. | The full test pass: re-run the DTS/TrueHD bit-exact regressions first, then readers vs `ffprobe`, then playback on the simulator and the phone. |

### Known gaps in what we built (status 2026-11-26, step 3)

Done items stay listed (struck through) so the history is visible; the open ones say what is left
and how it gets checked.

- ~~**DTS:** XLL peak-bit-rate buffering, a core carried only inside the extension substream, the
  integer 128× LFE~~ — **closed** (`gap-dts`) and **verified bit-exact 2026-11-26** against the
  reference decoder on the 18 streams of the DTS test suite (core, XCH, XXCH, X96, XBR, XLL at
  48 and 96 kHz, XLL over X96 and XCH, DTS-ES, DTS-HD MA 7.1): every sample identical. Found
  and fixed during that check: DTS-HD files (`DTSHDHDR`) now read only their stream data chunk
  (the spare silent frame after it played as an extra frame), lossless-only DTS-HD files (no core)
  open, and 192 kHz lossless streams output both frequency bands (half the samples came out).
- ~~**TrueHD:** Atmos major-sync extension blocks unconfirmed~~ — **verified 2026-11-26:** the
  Atmos test stream's 7.1 bed is bit-exact against the reference decoder, as are the other TrueHD
  test streams. ~~Mono streams 0.2 % one LSB off~~ — **fixed 2026-11-26 (`step2-fixes`):** a
  substream that codes no channels (min channel above max) still carries a presentation with its
  own matrices, bypassed LSBs and output shifts over the channels below it; the decoder used to
  output the 2-channel substream instead. `ticket-1726-monocut.thd` is now bit-exact (32200
  samples), `atmos.thd`, `spdifenc-branch-padding.thd`, `containers/raw/stream.thd` and the TrueHD
  Matroska seeds stay bit-exact.
- ~~**MPEG-4 Part 2 GMC with two or three warping points** (approximated in floating point)~~ —
  **closed 2026-11-26 (`step2-fixes`):** the integer warp of 14496-2 §7.8 (sprite reference
  points, virtual points at W′ and H′, per-sample positions at the sprite accuracy, chroma with its
  own offset), the prediction vector of a GMC macroblock (the mean of its 256 sample displacements,
  clipped to the f_code range) and the reference's edge rules. **Verified:** 12 synthetic streams
  (1, 2 and 3 points at each of the four accuracies, both rounding types, 344×264 so the edges are
  off the macroblock grid; every macroblock skipped, so each picture is the pure warp of the last)
  are bit-exact on every plane of every picture; real encoder GMC streams (3 points, coded GMC
  macroblocks) match at the level of the MPEG-4 IDCT difference (61–71 dB without B-pictures).
  Found on the way: S-VOP time widths were wrongly ruled out (GMC streams lost half their
  pictures); a B-picture skipped its macroblocks wherever the S-VOP had a not-coded GMC one;
  references are now padded from the macroblock grid, as encoders predict (the very old
  encoders that padded from the display size are recognised since step 3 and get display-size
  edges). ~~MPEG-4 B-pictures differ from the reference (26–43 dB)~~ — fixed in step 3 (below).
- ~~**MPEG-4 RVLC** (data-partitioned streams with reversible codes refused)~~ — **closed
  2026-11-26:** the texture partition reads Table B-23 forwards, with the reversible escape. Not
  done: decoding backwards from the partition's end after an error (the reference decoder doesn't
  either); a damaged packet is concealed as before. **Verified:** four data-partitioned streams
  rewritten with reversible codes (texture recoded symbol by symbol, 13 077 escapes in the largest;
  the reference decodes each to exactly the same pictures as its original) decode to exactly the
  same pictures as their originals here, at the reference's level (63.9–68.8 dB, the IDCT
  difference). No real RVLC stream exists in the test media or the public sample archives
  searched (3GP/3G2/K3G phone videos all lack data partitioning).
- **MPEG-2 data partitioning:** the base partition decodes; the second partition (a separate
  stream, normally another PID) is never read, so pictures lack whatever lies past each slice's
  priority_breakpoint. **Done 2026-11-26:** breakpoints 64–127 keep the first coefficients
  (verified: base partitions written from a progressive stream at breakpoints 64, 66, 72, 90 and
  70 with the intra VLC table decode exactly like the same stream with every block cut after those
  coefficients; that stream matches the reference at 71.8–99 dB); breakpoint 3 predicts from the
  macroblock modes and vectors without residual and conceals intra macroblocks from the reference;
  breakpoint 2 (addresses only) and 1 (slice header only) conceal from the reference (mid grey in
  an I picture without one). Before, slices below 64 were left undecoded. No real data-partitioned
  MPEG-2 stream exists (no profile includes the tool; none in the conformance suites).
- ~~**Dolby Vision profile 5 subtitle burn-in on AirPlay** (not offered)~~ — **code done
  2026-11-26:** the burn variant stays Dolby Vision (`DolbyVisionBurn.swift`): the base layer is
  decoded as plain HEVC (10-bit full range, codewords as coded), the subtitle goes in as the
  codewords that the frame's RPU maps to its colour (sRGB at 203 cd/m² → BT.2020 → LMS → PQ →
  I′P′T′ with the RPU's matrices, then the polynomial / MMR reshaping inverted), the pictures are
  re-encoded as HEVC Main 10 and each frame's RPU goes back unchanged (`dvh1` sample entry with
  the source's `dvcC`). `selfcheck` covers the RPU read (against the reference prober's dump of
  `dovi-p5.mp4`), the colour round trip, the reshaping inverse and the compositing. **Open:** an
  Apple TV check (no device here); whether the receiver accepts re-encoded Dolby Vision is
  untested.
- ~~**WMV2** (transform and deblocking written from memory)~~ — **verified 2026-11-26:** 15 of
  16 WMV2 samples (the FATE sample and 15 from the public sample archive: J-frames, ABT, mspel,
  top-left vectors, sizes off the macroblock grid) are bit-exact over 120 pictures. Fixed: the
  8×4 / 4×8 transform cosines (√2 missing, row pass 16× too small), the H.263 loop filter
  strengths from quantiser 12 on, motion reading past the picture from the macroblock grid (not
  the display size), mspel chroma limits, a skipped macroblock after a quarter-step one (the step
  stayed), J-frame flat DC (`*` / `>>` precedence in Swift), J-frame loop filter (the same),
  overflowing coefficient runs (ended as the reference does), the 8×8 transform's 32-bit
  wrapping and 16-bit truncation. Also fixed: the same precedence slip in WMA Pro's quantiser
  step for 24-bit streams. Left: `avi_wmv2_mp3_212577.AVI` differs in 4 of 120 pictures (±1–4 on
  a few dozen samples around one macroblock edge, 82.7 dB worst).
- **Step 3 (2026-11-26, `step3-video`): software video decoders against the reference decoder.**
  Checked with the harness `videoyuv` / `videoraw` modes against the reference decoder's output
  (passthrough timing, each picture at its own size) over 466 video files (FATE, the public
  sample archive, synthetic streams made from test patterns): 278 files bit-exact before, 377
  after; exact pictures 12 717 → 31 237; nothing that was bit-exact regressed.
  - ~~**MPEG-family IDCT drift (61–71 dB)**~~ — **closed:** MPEG-1/2, MPEG-4 Part 2, H.263,
    Sorenson, MS-MPEG-4 and WMV 7 now share one integer IDCT (14-bit cosines, 16-bit row results,
    the column rounding folded into the first input; NEON in `dovo_simd_idct.c`), the transform
    the reference decoder runs on arm64 and the common encoders use. MPEG-2 conformance and
    broadcast streams, P-only MPEG-4, FLV1, WMV1 became bit-exact. Streams from the encoder family
    with its own IDCT (named in the user data, or FourCC XVID/XVIX/RMP4/ZMP4/SIPP) decode with that
    transform (`M4vEncoderIdct`).
  - ~~**MPEG-4 Part 2 B-pictures (26–43 dB)**~~ — **closed.** Causes: B-VOP resync markers need
    at least 17 zeros (16 + max(f_code, 2)); with both f_codes 1 the decoder missed every video
    packet in a B-picture and concealed the rest of it. A modb '1' macroblock read a delta vector
    it doesn't have. Direct mode now follows the colocated macroblock (four vectors over 4MV, field
    direct with field distances over field macroblocks, 8×8 blocks with quarter samples), field
    vector predictors per field, the field predictor halved towards zero. MPEG quantisation was
    half the right size (÷32 instead of ÷16; I-pictures too), intra mismatch control and the
    ±2048 saturation are gone (neither the encoders nor the reference apply them), intra DC
    predictors are kept to 0…2047. Encoder identity (user data, else the AVI FourCC, now on
    `MediaTrack.fourCC`) picks what that encoder's decoder did: quarter-sample chroma rounding,
    display-size edges, DC clipping, field chroma, the UMP4 time base.
    Not-coded VOPs move the clock. **Verified:** synthetic B streams (1–3 B, 4MV, quarter sample,
    data partitioning, MPEG quantisation), DivX 5 B-frames, the 3GP/3G2 set, old-encoder streams
    (Xvid FourCC, UMP4) bit-exact. ~~Interlaced B-pictures at 39.5 dB, DivX 5.0.5 / 6.6.1
    quarter-sample streams 139 and 146 of 280 exact, a quarter-sample GMC stream 358/400~~ —
    **closed on `step3-video-2`** (see below).
  - ~~**Packed B-frames**~~ — **checked:** `packed_bframes.avi` gives the reference's 15 pictures
    exactly, plus the last packed B-picture, which the reference drops because the file ends
    before its placeholder.
  - ~~**MS-MPEG-4 v1/v2 missing, v3 at 23 dB**~~ — **closed:** v1 and v2 decode (H.263 macroblock
    syntax, MPEG-4 DC size codes inverted, v1's last-DC prediction and fixed-length escapes, v2's
    own type and intra-pattern codes, double-range vectors); v3 used the WMV scans instead of
    MPEG-4's. Every FourCC of the three (MPG4, MP41, MP42, DIV2, MP43, DIV3–DIV6, MPG3, DVX3,
    AP41, COL0/1) is recognised. **Verified:** FATE `mpg4.avi` (v1), synthetic v2 and v3 streams,
    `mpg3.avi`, `Park_auto_no_driver.wmv`, `ayaneshk-test.avi` (DIV5) bit-exact.
  - ~~**MJPEG field order**~~ — **closed:** AVI `MJPG` files without a field order are bottom field
    first (as the capture cards and the reference); Avid `AVRn`/`AVDJ` pictures keep the bottom
    container-height lines (the extra ones sit on top; `AVID_CODEC_encoded.06.AVI` 496 → 486).
    `mjpeg_field_order.avi` luma 12 → 68.7 dB (the level of the system JPEG decoder, which isn't
    ours: bit-exactness would need our own JPEG decoder).
  - **VP9 4:4:0 and 12-bit** — **verified, no change needed:** all eleven profile 1–3 test
    vectors (4:2:2, 4:4:0, 4:4:4 at 8, 10 and 12 bits) and the 10-bit HDR10+ sample are bit-exact
    in the output layout (4:4:0 as 4:4:4 with each chroma row twice, 12-bit in the top bits of
    16). The earlier mismatch was the harness's 8-bit 4:2:0 conversion; `videoraw` checks the
    native layout.
  - **Theora** 4:2:2, 4:4:4 and sizes off the macroblock grid: bit-exact (`videoraw`).
  - **MPEG-4 VOL in AVI/ASF extra data** (FourCC MP4S/M4S2/FMP4/MP4V): now read, so streams that
    don't repeat the VOL in their frames (`divx4.avi`, `T2_cif_30fps_768Kbps.asf`) decode.
  - ~~**H.263 "resize" streams** (FATE `resize_*.h263`) 142 of 150 pictures exact~~ — **closed
    on `step3-video-2`** (see below).
  - ~~**VC-1 / WMV3 / WVC1** (most samples 12–46 dB)~~, ~~**VP3 / VP3.1, H.263+ and Intel H.263 not
    decoded**~~ — **closed on `step3-video-2`** (see below). ~~Raw `.vc1`, `.rcv`, `.h263` streams and
    VP8 in Ogg have no reader~~ — readers since `step3-readers` (see "Reader parity").
  - **How it was checked:** besides the harness comparison, a reference-decoder build from its
    release source (outside the repo, oracle only) printing each macroblock's bit position, the
    direct-mode and VC-1 vectors and frame-header fields; the same printed from our decoders
    located each first divergence (the B-VOP resync length, the MS-MPEG-4 v1 MCBPC layout).
- **Step 3, second round (2026-11-26, `step3-video-2`): the video decoders left open in step 3.**
  Checked as before (harness `videoyuv` against the reference decoder, which now runs single
  threaded: its frame-threaded MPEG-4 decoding reads the colocated field vectors of interlaced
  direct macroblocks before they are written, and that was the 39.5 dB) over 514 files, the 466
  of step 3 plus 48 added: public samples from the official sample archive (the WMV9
  simple/main/advanced set, Video_Smoothing, sample-wmv9 complex/main/simple, a WMVP and a WVP2
  sprite stream, 1440×576 and 1080i WVC1, a VC-1 transport stream excerpt, I263, M263, T263,
  U263, X263, three QuickTime H.263 clips, VP3.1 clips; checksums checked against the archive's
  lists), remuxes of three of them whose container feature our readers lack, and 16 synthetic
  H.263 / H.263+ streams.
  **413 files bit-exact before, 457 after; exact pictures 38 818 → 45 023; nothing that was
  bit-exact regressed.**
  - ~~**VC-1**~~ — **closed: every sample bit-exact** except where the reference itself is the
    odd one out. Causes: escape mode 3's lengths are signalled again by each slice (SA10091,
    SA20021 lost every slice after the first); motion compensation replicates the coded size's
    edges in the Advanced profile and the macroblock grid's in Simple/Main (`vc1.cmplx.wmv`,
    240×180); interlaced frame B-pictures give the unused direction of a one-vector
    forward/backward macroblock the two-field predictor (and mark it field-predicted), and a
    switched two-field macroblock keeps one field vector per direction for the whole macroblock
    (`ilaced_twomv`, 1080i). Pictures leave at their own coded size when an entry point changes
    it. `V_VC1` (TS stream type 0xEA, MXF, MP4 `vc-1` with its `dvc1` record) now decodes.
    **Bit-exact:** SA00040/50, SA10091 (0 → 30/30), SA10143, SA20021 (0 → 60/60), SMM0005/15,
    `ilaced_twomv` (9 → 13/13), the 1080i WVC1 clip (53 → 86/86), the VC-1 transport stream
    (254/255, the last picture cut by the excerpt), `vc1-wmapro.ism` (0 → 120/120),
    `vc1.cmplx.wmv` (8 → 246/246), bloodyback, niceday, wmva, glitch-ffvc1, 480i30, the nine
    WMV9 sb samples, Video_Smoothing, the three sample-wmv9, the WMVP and WVP2 sprite streams,
    1440×576 WVC1. **Not the decoder:** `nokia_n90.wmv` 249/400 — the reference stops one
    macroblock early when exactly one bit is left for a skipped last macroblock and conceals;
    with that one guard relaxed in an oracle build, all 400 pictures match ours. `rtvc1` is a
    damaged RTP capture whose entry points use range mapping, which the reference ignores
    ("Luma scaling is not supported, expect wrong picture"); we apply it (SMPTE 421M); with it
    off, 115 of the reference's 200 pictures appear exactly in ours, the rest are its
    concealment of damaged slices and B-pictures it drops. ~~`vc1.cmplx.wmv` has 247 packets of
    which our ASF reader gives 246~~ (the cut last packet is read since `step3-readers`: 247/247,
    bit-exact), and `wmv_drm.wmv` is DRM-encrypted (not decoded by design).
  - ~~**Interlaced MPEG-4 B-pictures, DivX quarter-sample streams**~~ — **closed.** The
    interlaced case was the reference's threading (above): single threaded, `m4v_b2_ildct` is
    100/100. Quarter-sample direct mode over a one-vector colocated macroblock always predicts
    8×8 (the reference's old-encoder 16×16 workaround never reaches its direct-mode code): DivX
    5.0.5 139 → 277 and 6.6.1 146 → 279 of 280; every picture of ours is one of the reference's
    — the rest is its own order at the ends (5.0.5's first P-picture shown twice before it
    notices B-pictures, the last packed B-picture of both dropped, as with `packed_bframes`).
  - ~~**H.263 resize streams**~~ — **closed:** each 8×8 block of a four-vector macroblock (and
    the quarter-sample 8×8 direct blocks) starts at most at the display width and height,
    dropping its fractional part there, the four-vector chroma block the same. All four
    `resize_*.h263` 150/150 (142/142/120/142 before); `Kylie_Live.3gp` 79 → 90/90 and
    `xvid_gmcqpel_artifact.avi` 358 → 400/400 with it.
  - ~~**H.263+ and Intel H.263**~~ — **closed:** H.263 has its own picture and macroblock layer:
    PLUSPTYPE (UFEP, custom formats and clocks, rounding type), Intel's header, GOB and slice
    headers (Annex K), unrestricted and unlimited vectors (D), four vectors with overlapped
    block motion compensation including the reference's look ahead at the next macroblock (F),
    advanced intra coding (I), deblocking (J), alternative inter codes (S), modified
    quantisation (T). PB-frames show their P part and read past the B part, as the reference
    does. **Bit-exact:** `i263.avi` (0 → 100), `i263_2.avi` (0 → 218), U263 (1 → 400), the
    three QuickTime H.263 clips with long vectors (0 → 400/361/400), M263 (372 → 400), X263 ×2,
    T263 (remuxed: the original's AVI index gives our reader no packets), the 3GP/3G2 set, FLV1,
    and 16 synthetic streams (AP, AIC + MQ, deblocking, UMV, slices, AIV, OBMC + 4MV, custom and
    400×300 sizes, all modes together). `messenger.avi` 89/96: the remux has 32 KB chunks that
    split pictures; the original `messenger.h263` through the raw H.263 reader (`step3-readers`)
    gives all 96 pictures, 93 dB on average against the reference (which itself decodes the
    damaged stream with errors).
  - ~~**VP3 / VP3.1**~~ — **closed for VP3.1:** VP31 tracks (AVI, QuickTime) decode through the
    Theora frame decoder with VP3's fixed setup (`theora/vp3_tables.rs`, generated by
    `gen_vp3_tables.py`, credited on the Licences screen), VP3's frame header and superblock flag runs. **Bit-exact:** `vp31.avi`
    114/114, `01-vp31-0500.avi` 400/400, `vp31_crash.avi` 30/30, the two 280×200 QuickTime clips
    147/147 and 364/364 (since `step3-readers` straight from the `.mov`: its compressed `cmov`
    header is inflated, and its `ms\0U` MP3 sound cut into the reference's 272 / 674 packets). **VP3.0
    (VP30) gets no decoder:** its frames, key frames included, use a form no description covers;
    VP3.1's rules misread them, and the reference fails on 300 of the 325 frames of
    `vp30-logo.avi` and shows garbage for the rest. A format limit (no specification, no working
    decoder to learn from), not a device one.
  - **Also fixed:** MPEG-4 inter levels are dequantised as they are read, with the reference's
    rules for fixed-length escapes (level 0 → minus the rounding offset, saturation at ±2048):
    `smov0004.avi` (44 → 220/220) and `smov000012.avi` (10 → 46/46). The GMC of the commercial
    encoder's 5.00 build 413 (no marker inside a warping point, unscaled reference points,
    truncating one-point averages): `01.avi` 2 of 189 → 239/239.
  - **Damaged or reader-side, not the decoders:** `ttm1.avi` and `vidoo_MP4_audio_Qcelp13k.k3g`
    are damaged (the reference reports corrupt macroblocks and conceals; we match it up to the
    first damage). ~~`C0023S01.mxf` decodes nothing~~ — since `step3-readers` the MXF reader takes
    the VOL from the descriptor's private tag (the primer's dynamic tags): 95/95 pictures
    bit-exact.
- ~~**Robustness** (crashes, hangs and memory on damaged files; paused midway)~~ — **closed
  2026-11-26 (`step3-robustness`):** corpus of 851 files with 0 crashes, hangs or memory
  overruns (67 MB peak), nine fuzz rounds of up to 348 000 mutations over the 68 seeds with every find
  fixed and kept in `tool/native_codecs/regress/`, an address-sanitizer pass, concealment checked
  on damaged clips of every software video decoder (details in "Robustness" below).
- ~~**MPEG-2 field pictures** (13.8 dB on `mpeg2_field_encoding.ts`, 15–21 dB and 30 pictures
  missing on `t.mpg`)~~ — **closed 2026-11-26:** pictures spread over several TS packets kept
  whole, both fields of a frame in one packet, and skipped macroblocks of B field pictures
  predicting from the field of the same parity. Both files now sit at the 66–70 dB of every
  MPEG-2 stream (the reference's own IDCT; MPEG-2 is not bit-exact anywhere). The last picture of
  `mpeg2_field_encoding.ts` is cut by the file; both decoders conceal it, differently (25 dB).
- ~~**WMA Pro** output inverted (−4 dB); **WMA 1/2 and WMA Lossless** short at the end~~ —
  **closed 2026-11-26:** WMA Pro equal to the reference within float rounding; the frames a WMA
  or WMA Lossless decoder still holds at the end of the file play (`NativePcmDecoder.drain`).
- ~~**`dovi-p7.ts` one frame short at the end**~~ — **closed 2026-11-26:** the final untimed
  picture is timed after the latest picture instead of repeating a B-picture's time.
- **DTS:X** (`dtsx_7.1.4_24bit.dts`): we output the 7.1.4 presentation, the reference its embedded
  7.1 downmix (L, R, Ls, Rs carry 0.7071 × the heights). Checked to one LSB; stays by design.
- ~~**Opus through Apple's decoder** (mono/stereo and each stream of a multistream packet through
  AudioToolbox: 83–89 dB against the reference, 39 dB with DTX, 62 dB with mode switching, 2.5 / 5 /
  10 ms, 40 / 60 / 120 ms and the RFC test vectors refused or garbled, −4 to 36 dB)~~ — **closed
  2026-11-26 (`step3-opus`):** Dovo's own Opus decoder (`OpusDecoder.swift`, `OpusRangeDecoder`,
  `OpusSilk*`, `OpusCelt*`; tables in `opus/tables.rs` from `gen_opus_tables.py`): RFC 6716 with
  the RFC 8251 updates, SILK (NB/MB/WB, 10–60 ms, mid/side stereo, redundant frames parsed and skipped, the
  loss concealment and comfort noise that also keep their state on good frames, the normative
  resampler to 48 kHz), CELT (every LM, transients, tf, spreading, intensity / dual stereo,
  anti-collapse, post-filter, pitch- and noise-based concealment), hybrid, redundant CELT frames
  and the mode-switch cross-fades, packet codes 0–3 with padding and self-delimited framing, the
  header's output gain as the reference applies it. `OpusMultistreamDecoder` runs it per stream for
  every mapping family (0, 1, 255, ambisonic 2 and 3); AudioToolbox's Opus path is gone.
  **Verified:** SILK is bit-exact (integer, including the resampler); CELT and hybrid equal the
  reference decoder's float output within float rounding. All 12 RFC 8251 test vectors pass the
  reference comparison tool in stereo and mono, every frame's final range state equals the
  reference's, and the output against the reference decoder is identical (SILK-only vectors) or
  136–163 dB. The test media's 22 Opus files and 19 generated ones (SILK NB/MB/WB 8–60 ms, FEC,
  DTX, hybrid SWB/FB, CELT 2.5–120 ms, CBR, mode switching, 5.1, 7.1, family 255 with 11
  channels, Ogg / Matroska / WebM / MP4): identical or 136–178 dB. `selfcheck` covers the final
  range of 45 test-vector frames and a self-delimited two-stream packet. Fuzzing: 96 000
  mutations over 16 Opus seeds (reader and decoder), an address-sanitizer round, no finds. ~~Left
  to the readers: Opus in MPEG-TS, Matroska Opus without CodecDelay, chained Ogg links after the
  first~~ — closed on `step3-readers` (see "Reader parity").
- **Readers (5a).** Closed: HEVC/ASF reordering, HDR mastering and light-level SEI, chained Ogg,
  DVB and teletext subtitles, a lighter TS link probe (`gap-readers`); mid-stream layout changes
  (`gap-fixes-2`); MPEG-PS video and TS past 13.25 h (`reader-fixes`). Checked against the
  reference prober on the test media (`formats-containers`). **Still open:** real-file checks
  of TS seeking on Blu-ray rips, the TrueHD/AC-3 split in M2TS, Blu-ray LPCM channel order and
  AVI with B-frames (no such rips in the test media; the owner's library in the test pass);
  approximations that stay by design: AVI seeks to non-refresh keyframes may shift video by a
  frame or two.
- ~~**Audio-only files** never play on the native engine~~ — **closed in step 6.**
- **AirPlay (4).** Closed in code: PGS and sidecar subtitles on the TV, every container, mid-stream
  format changes, 10-bit/4:2:2 through software decode, PiP, snapshot and frame step while
  casting (`gap-airplay`, `gap-fixes-2`). **Still open, Apple TV only:** hand-over, permission
  prompt, HomePod fallback, seeking inside split long GOPs, track switching, E-AC-3 7.1
  signalling, WebVTT time mapping, whether the iPhone has AC-3/E-AC-3 encoders, HDR10/HLG/Dolby
  Vision 5 and 8.1.
- ~~Still on libmpv until step 6~~ — **closed on iOS:** no libmpv in the iOS app.

### Gap-closing round (2026-11-25): merged

Every branch below is merged into `v1.2-wip` (gap-fixes-2 through `reader-fixes`, 2026-11-25).
The DTS and TrueHD parts were verified against the reference decoder on 2026-11-26 (above); the
"Still open" column is what each branch left, each item either being worked or waiting for a
device or Apple TV check, as marked in ENGINE_TODO.md.

| Branch | Closes | Still open after it |
|---|---|---|
| `gap-pictures` | Own Metal deinterlacer (field rate, all chroma layouts, hardware interlaced H.264/MPEG-2 too); true 4:2:2/4:4:4 output; MPEG-2 pulldown timing, scalable streams, MPEG-1 D-pictures; Theora header changes mid-stream; seek pre-roll | ~~Data-partitioned slices whose breakpoint holds no coefficients~~ (concealed 2026-11-26, see Known gaps) |
| `gap-vpx` | Vectorised VP8/VP9 paths, row-pipelined decode on every core (single-tile VP9 included), native 8-bit VP9, 4:2:2/4:4:4/12-bit/sRGB output, no exclusivity checks in release | 12-bit full range loses 2 bits; display-layer acceptance of 16-bit formats needs a device check |
| `gap-vc1` | Interlaced frame deblocking, overlap and clamping; intensity compensation per reference; X8 intra; sprites (WMVP/WVP2); legacy transform; multires; pan-scan parsing; correct timestamps | Multires upscale filter is our choice (unspecified); pan-scan not applied on screen; sprite effects not drawn |
| `gap-dts` | XLL peak-bit-rate buffering; core carried only in the extension substream; integer 128× LFE; DTS-UHD lossless chunks, chunk 0x02, smoothing buffer, loudness/DRC (off by default), TS 103 584 rendering, presentation selection, MP4 `udts` config | DTS-UHD `compute_unmasked_levels` and `num_steps_band` are undefined in every published part; the XLL chunk layout inside DTS-UHD is assumed |
| `gap-airplay` | PGS burn-in and sidecar subtitles on the TV; keyframe-aligned segments (re-encode for very long GOPs); E-AC-3 dec3 channel fix; 10-bit/4:2:2 via software decode; PiP, snapshot and frame step while casting; "Playing on TV" card | No software H.264 High 10 decoder; ~~Dolby Vision profile 5 burn-in not offered~~ (code done 2026-11-26, Apple TV check open) |
| `gap-fixes-2` | **AirPlay reads every container** through `MediaReader` (Matroska, MPEG-TS, MPEG-PS, AVI, FLV, Ogg, ASF, MP4); re-encoding works for every codec the engine decodes (it was H.264/HEVC only), MPEG-1/2 in TS included (size measured on the first keyframe). **Subtitles on the TV:** SRT, teletext and plain SSA/ASS go as WebVTT renditions (EXT-X-MEDIA, X-TIMESTAMP-MAP), the video passes through untouched and switching text subtitles swaps no stream; PGS, VobSub, DVB and SSA/ASS that needs its styling (positions, alignment off the bottom row, karaoke, transforms, drawings, fades, font/border changes, effects, per-event margins; decided once per track from its styles and every event, `NativeAssClassifier`) burn in with the phone's own renderers. **Long events:** `NativeSubtitleIndex` reads every SRT/SSA/ASS event once (a filtered pass over a local file that skips other tracks' payload; the Cues clusters of a Matroska link), so the phone after a seek and every TV segment show events however early they started. **Seekable from the start:** keyframes from each reader's own index (Matroska Cues, MP4 sample table, AVI `idx1`/OpenDML, ASF Simple Index, FLV keyframe metadata) or a scan (MPEG-TS: a header-only pass, random-access flags used and spot-checked, 4 GB at 15 Mbit/s in 1.8 s on the Mac); a local scan gets 6 s, otherwise (or for a link) the playlists are VOD at once on a nominal 6 s grid, each segment starting at the first keyframe of its step, with pictures at their own times so a seek never lands wrong. **Mid-stream format changes on the TV:** each configuration is a period with its own video and audio init segments; EXT-X-DISCONTINUITY and the next EXT-X-MAP sit at the same segment in every rendition; each period passes through or re-encodes on its own, burn-in variants with an encoder per period; a change the playlists didn't know (a late scan, or a link meeting it) holds the affected segments and the cast swaps to a refined stream generation at the same moment. The TS reader now announces a programme change to MPEG-1/2 video (it didn't). **Phone:** software decoder reinit and hardware/software path switches at a format change, ordered by output epochs so a second switch always waits for the first (selfcheck: four switches in under 0.5 s, every frame in order). Harness `selfcheck` covers all of it | Compile and harness only: no device or Apple TV test yet. A Matroska link without subtitle Cues gets no event index (events seen from 12 s before a segment, as before), and links are never scanned. On the nominal grid a passed-through segment whose 6 s hold no keyframe starts inside a GOP (only with GOPs over 6 s). WebVTT renditions drop SSA/ASS colours. Audio packets of a configuration a pass didn't expect are left out until the refined stream takes over. Transport stream times more than 13.25 h after the first wrap negative in the reader (and so the scan). The MPEG-PS reader finds no video track in the two PS test files (`mpeg1_mp2.mpg`, `mpeg2_mp2.vob`), so the PS scan is untested |
| `worktree-agent-ae8b7f82329845e6c` | MPEG-4 Part 2/Xvid, H.263/Sorenson, MJPEG, MP1/MP2 audio, LATM AAC, VOB/MPG reader with cell clock stitching and IFO palettes, VobSub, WMV1/WMV2/MP43, codec sniffing in AVI/ASF | ~~MPEG-4 RVLC and 2–3 point GMC need sources; WMV2 transform/deblock written from memory of the reference~~ (closed and verified 2026-11-26, see Known gaps) |
| `gap-readers` | Own MP4/MOV reader, HEVC/ASF reorder, HDR SEI, chained Ogg, DVB/teletext subtitles, lighter TS link probe | Test pass |
| `gap-audio` | WMA Voice, WMA Pro DRC, WMA Lossless prediction, delay trims, Vorbis > 8 channels, Opus ambisonics | Test pass |
| `reader-fixes` | The gap-fixes-2 leftovers: **MPEG-PS video** (the track list dropped every video stream: video never set "seen"; both FATE samples now match the reference prober); **TS past 13.25 h** (times unwrapped against the previous one, or after a jump against the byte position's predicted time; checked with files restamped over 14 h and 30 h); **GOP-sized grid** (the nominal grid step is the longest keyframe gap of the first 30 s plus a quarter, 6–30 s, so pass-through segments start on keyframes); **link subtitles without Cues** (text events met while playing survive seeks, and a seek looks back up to a minute, at most 16 MB, for the subtitle's blocks through the video's Cues) | WebVTT renditions drop SSA/ASS colours; audio of an unexpected configuration waits for the refined stream; GOPs over 30 s can still start a segment mid-GOP |

## Step 6 (2026-11-25): iOS without libmpv

Merged into `v1.2-wip`; compile- and harness-checked, on the owner's phone for testing.

- **Routing:** the hybrid player's fallback on iOS is the native engine (`AvPlayerEngine.forceNative`):
  every file AVPlayer can't play, every link with HTTP headers, and every setting AVPlayer can't
  apply go there; it is the fallback whatever `DOVO_NATIVE_ENGINE` says (the flag only decides
  whether native containers skip AVPlayer's probe). A native file closing reconnects AVPlayer to
  the surface, so the next AVPlayer file shows its picture.
- **Settings (native, kept across files by the session):** audio delay (a time offset plus an
  exact seek), subtitle delay, a picked subtitle file, volume up to 300 % with a peak limiter,
  `NativeAudioProcessor` (10-band EQ, night-mode compressor, loudness levelling, stereo/mono
  downmix; compressed audio is decoded while any of it is on), subtitle style over text tracks
  (and ASS when overridden), forced deinterlacing, picture adjustments on the GPU
  (`NativePictureAdjuster`). The engine has its own setting types; the session converts the
  bridge's messages.
- **Single video pipeline:** `NativeVideoRoute.choose` sends hardware formats through
  VideoToolbox into the picture pipeline too (`NativeHardwareVideoDecoder.forPipeline`, 8/10-bit
  from the codec configuration), so adjustments and deinterlacing apply to every file and after
  format changes. Dolby Vision keeps the display layer's own decode until its pictures are
  verified; the compressed-to-layer path is the fallback when a session can't start.
- **Audio timeline:** one continuous timeline as other players keep it. Container times are
  rounded (1 ms in Matroska), so frames landed with sub-millisecond gaps and overlaps the renderer
  played as discontinuities (sound cutting in and out); a frame within the rounding of where the
  previous one ended now starts there, decoded audio using its exact decoded length.
- **Audio-only files** play; an undecodable audio track no longer refuses the file.
- **Thumbnails** of every container from the native engine (`grabFrame`).
- **AV1:** VideoToolbox where the device decodes it, dav1d 1.5.1 elsewhere
  (`tool/build_dav1d_xcframework.sh`, official release, SHA-256 pinned, git-ignored xcframework).
- **Links:** `HttpByteSource` rebuilt (small first request plus the tail in parallel, read-ahead
  sized from consumption, up to 4 parallel range requests nearest first, adaptive chunks,
  seek-aware cancelling, retries, one keep-alive session, progressive download for servers without
  ranges); the can-it-play check and the player share one source (`HttpSourceCache`); plain
  `http://` media allowed (App Transport Security).
- **Build:** `media_kit_libs_video` replaced by the Android/macOS/Windows/Linux libs, so
  media_kit_video builds its iOS stub; the app's link line drops the plugins' vendored static
  libraries (clean builds no longer race); iOS Licences list only what the iOS app ships.
- **Still open:** secondary subtitles and a stats overlay (replacing raw mpv properties);
  Dolby Vision on the single pipeline; automated simulator tests; battery and frame-timing traces;
  every item above needs the device test pass.

| `gap-readers` | (running) own MP4/MOV reader, HEVC/ASF reorder, HDR SEI, chained Ogg, DVB/teletext subtitles, lighter TS link probe | — |
| `gap-audio` | (running) WMA Voice, WMA Pro DRC, WMA Lossless prediction, delay trims, Vorbis > 8 channels, Opus ambisonics | — |

## Containers, raw streams and subtitle files (branch `formats-containers`, 2026-11-26)

Our own readers for the rest of the containers people meet, behind the same `MediaReader`
interface, plus every common subtitle file. Harness-checked against a reference prober (track detection,
packet counts, times) and against truncated, corrupted and garbage input; not yet on a device.

**Readers** (`MediaContainer` gains `mxf`, `wtv`, `elementary`, `audioFile`):

- **MXF** (`MxfDemuxer.swift`): OP1a and OP-Atom; header partition after a run-in, partitions from
  the Random Index Pack or the footer chain, header metadata completed from later partitions,
  writer junk between KLVs skipped. File-package tracks with their (sub-)descriptors; codecs from
  the coding labels. Frame- and clip-wrapped essence (clip-wrapped cut into edit units by the
  index or the sound's block size); several pictures in one element split per picture; D-10
  AES3 sound unpacked to PCM. Times from the edit rate, long-GOP order from the index's temporal
  offsets (or the GOP and temporal reference). Seeking: index table (key frame offsets, stream to
  file offsets through the partitions), else a background KLV pass.
- **WTV** (`WtvDemuxer.swift`, `DirectShowFormats.swift`): the file system (4 KB / 256 KB sector
  tables, one or two levels), the timeline's descriptor, timestamp, language and data chunks,
  times from the first timestamp; seeking through `table.0.entries.time` and the timeline event
  table, else a bisection. **DVR-MS** goes through `AsfDemuxer` (binary-media streams carry a
  DirectShow media type).
- **Raw streams** (`ElementaryStreams.swift`, `ElementaryVideo.swift`, `ElementaryAudio.swift`):
  Annex B H.264 / HEVC (avcC / hvcC built, presentation order from the picture order counts),
  VVC, MPEG-1/2 (GOP + temporal reference) and MPEG-4 Part 2 (VOL time base and VOP times), IVF
  (VP8 / VP9 / AV1), AV1 OBU streams (av1C from the sequence header), YUV4MPEG; ADTS AAC, AC-3 /
  E-AC-3, DTS (+ DTS-HD substream), MLP / TrueHD, MPEG audio with Xing / Info / VBRI tables of
  contents and the encoder tag's delay and padding, FLAC (metadata as the configuration, seektable).
  Frame rate from the stream (VUI, sequence header, VOL, timing info, IVF / Y4M header), else 25
  fps (29.97 for 480 lines); `ElementaryStreams.frameRateOverride` is the hook for a user choice.
  Seeking: a background pass over the frames records seek points while the file plays; a seek
  past where the pass has reached drives the same pass itself up to the target, so it lands where
  the whole index would put it, however the threads run. Files up to 24 MB are indexed at open
  (exact length). Constant-frame audio (CBR MP3, AC-3, DTS) and PCM seek by arithmetic.
- **Audio files** (`PcmFiles.swift`): WAV, RF64 / BW64 (ds64, files past 4 GB), Wave64, AIFF /
  AIFF-C, CAF (desc, kuki, pakt with priming and remainder); MP3 / AC-3 / DTS / ADTS in WAV are
  walked as raw streams.
- **3GP / 3G2** through `Mp4Demuxer`: `samr` / `sawb` → `A_AMR/NB` / `A_AMR/WB`, `sevc` / `sqcp` /
  `ssmv` / `secb` → `A_EVRC` / `A_QCELP` / `A_SMV` / `A_EVRC/B`, `s263` → `V_H263`; timed text
  as for MP4.

**Codec ids handed out before their decoders exist** (`CodecPlaceholders.swift`; the probe leaves
such a track out until a decoder registers the id): `A_AMR/NB`, `A_AMR/WB` (the `formats-audio`
branch's decoders), `A_EVRC`, `A_EVRC/B`, `A_QCELP`, `A_SMV`, `V_JPEG2000`, `V_QUICKTIME/AVdn`
(VC-3 / DNxHD from MXF, the id MOV's `AVdn` gets), `V_DV`, `V_UNCOMPRESSED`,
`V_UNCOMPRESSED/Y4M`, `V_VVC`, `A_PCM/INT/S8` (AIFF 8-bit). `A_PCM/FLOAT/IEEE/BE` now decodes
(AIFF-C / CAF big-endian float); since `step3-readers` `A_MLP` decodes (the TrueHD decoder) and MXF
A-law is `A_PCM/ALAW`.

**Routing:** `MediaReaders.extensions` adds mxf, wtv, dvr-ms, the raw video extensions, dts,
dtshd, mlp, thd, w64, rf64, bw64; `fallbackExtensions` (AVPlayer first, the engine when it
refuses) adds 3gp / 3g2 and the audio files iOS plays (mp3, aac, ac3, eac3, wav, aiff, caf, flac).
The Dart lists (`engine_route.dart`, library type table, MIME maps, pickers, thumbnails, stream
probe, documents wiring) and `ios/Runner/Info.plist` (document types and imported UTIs) match.

**Subtitles** (`SubtitleFiles.swift`, `SubtitleText.swift`, `SubtitleTtml.swift`,
`SubtitleMp4Text.swift`): SRT, WebVTT (settings, voices, classes, STYLE, X-TIMESTAMP-MAP),
SSA/ASS, MicroDVD / SubViewer 1 / SubViewer 2 (by content), SAMI (one track per language class),
TTML / IMSC / DFXP (times, styling, regions), LRC, SBV, MPL2, TMPlayer and VobSub `.idx` / `.sub`.
Encoding: BOMs, BOM-less UTF-16, UTF-8, then a scored guess over Windows-1250…1256, GBK, Big5,
Shift-JIS and EUC-KR; `NativeSubtitles.reloadSidecar(_:encoding:)` is the manual override.
Sidecars: same base name, language / forced / SDH suffixes, `Subs/` and `Subtitles/` folders.
In containers: Matroska `S_TEXT/WEBVTT`, MP4 `wvtt`, `tx3g` styling and `stpp` (shared TTML).

**Oracle results (2026-11-26)**, the reference prober vs our reader, per track:

| Samples | Result |
|---|---|
| MXF: DV + PCM, XDCAM proxy MPEG-4 + A-law, ProRes HDR10, D-10 IMX, J2K DCI, DNxHD OP-Atom (clip-wrapped), XDCAM HD long GOP + 8 × PCM, OP-Atom PCM | Same tracks (data tracks left out), same packet counts, keyframes, bytes and first / last times; clip-wrapped OP-Atom PCM is one packet where the reference cuts three |
| WTV recording (MPEG-2, 2 × MP2, DVB subtitles) | Same tracks, packet counts, keyframes and times; video and audio bytes match, DVB subtitle bytes differ (the reference reassembles segments) |
| Raw: H.264 (B-frames, VUI 29.97), HEVC, MPEG-1, MPEG-2, MPEG-4, VP8 / VP9 / AV1 IVF, AV1 OBU, Y4M, ADTS, AC-3, E-AC-3 5.1, DTS, CBR / VBR MP3, FLAC, MLP, TrueHD | Same counts, keyframes and times; bytes differ only where we rewrite (ADTS headers dropped, Annex B to length prefixes) |
| WAV, RF64, W64, AIFF, CAF | Same bytes and times; PCM goes out in 4096-frame packets (the reference uses 2048 for AIFF / CAF) |
| 3GP H.263 + AMR-NB, 3G2 MPEG-4 + AMR-NB | Same counts, keyframes and relative times |
| Subtitles: the public capability testers (SubRip, MicroDVD, SubViewer 1/2, SAMI, WebVTT ×6, MPL2, VPlayer, LRC, SSA/ASS) and our own samples per format and encoding | Same cue counts and times; differences are the reference counting clearing cues (SAMI, LRC) or refusing input we read (TTML sidecars, a WebVTT map in a cue block) |

Seeking (to 1.5 s) and truncated / corrupted / garbage copies of every sample: no crash, no hang.

**Not done / limits:** no DVR-MS sample was available, so that path is compile-checked only; MXF
AVC-Intra without in-band parameter sets, encrypted MXF and MXF timed text are not read; WTV
teletext and captions are listed but not decoded; VVC timestamps are decode order (no reordering);
raw MPEG-2 ignores pulldown flags; the user frame-rate override has no setting in the UI yet.

## SIMD kernels (branch `neon-kernels`)

Our own NEON kernels for the software decoders' hot loops, written from the codec specifications
and ARM's documentation. They live in `packages/dovo_media_engine/kernels/` as C with NEON intrinsics, with a
plain C path for x86_64, built into the engine core (`DovoCore.xcframework`). Swift reaches them
through the Swift package's `DovoMediaEngineKernels` module (`kernels/swiftpm/module.modulemap`,
headers only), or through `-import-objc-header kernels/base/dovo_simd.h` in the harness. The decoders
call a kernel while `NativeSimd.enabled` is set. The Swift code they replace stays as the
reference, and `tool/native_codecs/run.sh simd [name]` checks every kernel against it on random
and edge input, which must match exactly, then prints the speed-up. Run of 2026-11-25 on an M2:
39 checks pass, 0 fail. Run of 2026-11-26 after the merge of `v1.2-wip` (step 6): 64 checks pass,
0 fail (kernel checks plus the whole-decoder audio and video checks below).

| Kernel | Speed-up over the Swift reference |
|---|---|
| VP9 inverse DCT/ADST, 8-bit: 4x4 / 8x8 / 16x16 / 32x32 | 25–30 ns / 42–48 ns / 217–256 ns / 0.92 µs per block (see note) |
| VP9 inverse DCT/ADST, 10/12-bit (64-bit lanes): 8x8 / 32x32 | 137 ns / 2.6 µs per block (see note) |
| VP9 lossless iWHT 4x4 (8/10/12-bit) | x18 |
| VP9 DC-only add 16x16 (8/10/12-bit) | 25 ns per block (see note) |
| VP9 loop filter, 8-bit, 4-wide and 16-wide, vertical / horizontal edges | x11.6–14.1 / x22–38 |
| VP9 loop filter, 10/12-bit | x12.8–16.8 / x24–38 |
| VP9 8-tap MC 2D (8x8, 64x64), scaled MC, compound average, 8/10/12-bit | 61–68 ns per 8x8, 2.2–2.6 µs per 64x64 (see note) |
| VC-1 inverse transforms 8x8 / 8x4 / 4x8 / 4x4 | x2.58 / x2.44 / x3.06 / x2.49 |
| VC-1 residual add and add-constant | x1.18–4.88 |
| VC-1 legacy (RES_FASTTX = 0) 8x8 transform / add | x1.60 / x3.07 |
| WMV 7/8 IDCT 8x8 | x2.78 |
| WMV 7/8 8x4 / 4x8 transform halves and add (32-bit lanes; exact 64-bit path past 16383) | x14.1 / x18.0 |
| WMV mspel motion 8x8 (all eight phases) | x10.4 |
| WMV in-loop edge filter | x1.33 |
| X8 intra IDCT and add | x8.41 |
| X8 intra edge filter | x1.10 |
| MPEG-4 Part 2 IDCT | x9.35 |
| MPEG-2 IDCT | x1.67 |
| MPEG-1/2 half-sample MC 16x16: copy / horizontal / both, put and average | x5.69 / x2.31 / x1.64, x2.54 / x1.56 / x1.66 |
| VC-1 overlap smoothing, vertical / horizontal edge | x1.06 / x1.79 |
| VC-1 bicubic / half-pel / chroma MC | x1.69 / x2.96 / x2.73 |
| MPEG-4 half-pel MC | x2.95 |
| MPEG-4 quarter-pel MC 16x16 (half / quarter / centre phases) | x5.79 / x10.01 / x9.79 |
| MPEG-4 one-point GMC bilinear 16x16 | x15.67 |
| DTS half DCT 32 / 64 | x2.28 / x2.22 |
| DTS synthesis (DCT + QMF) 32 / 64 bands | x4.85 / x4.60 |
| DTS LFE interpolation x64 / x128 | x5.39 / x4.78 |
| TrueHD FIR+IIR, channels side by side (6 channels x 160 samples) | x2.60 (one channel at a time: x0.97) |

Note on VP9: the Swift reference transforms and MC filters are generic over sample type and lane
type and ran 12 µs (4x4 transform) to 1.6 ms (64x64 MC) per call, which suggests they are not
specialised. The ratios came out at x200–1500, so the table gives the kernels' absolute times
instead. Profile the decoder on a device before quoting a speed-up.

Whole-decoder video checks (`run.sh simd video`): every stream below decodes to identical
pictures with and without the kernels (hash of every plane). Decode time of the first 400
packets, reference -> kernels: VP9 8-bit x3.8–26.7 (lf_deltas 1538 -> 75 ms, tiling-pedestrian
1275 -> 65 ms, yuv444 884 -> 47 ms), VP9 10-bit 4:2:0 x8.1, 12-bit 4:2:2 x8.9 (with the 64-bit-lane
transform kernel; x2.4–2.6 before it), VC-1 advanced x1.39, VC-1 interlaced x1.14, WMV1 x1.45, WMV2 x1.12,
WMV2 X8 x1.19, WMV8 X8 intra x1.17, MS-MPEG4 v3 x1.74, MPEG-4 ASP x1.21, FLV1 x1.37, MPEG-2 x1.16.
The VP9 figures confirm the note above: the generic Swift paths are slow in the decoder too.

HD timing (2026-11-26): synthetic 1080p30 clips, 120 pictures each, made locally with the
installed encoder from a test pattern with noise and kept outside the repo (pass the folder in
`DOVO_EXTRA_MEDIA`). All decode to identical pictures with the kernels on and off. Reference ->
kernels: MPEG-4 ASP 3634 -> 2075 ms (x1.75, 17 ms per picture), MPEG-4 ASP quarter-pel
6983 -> 2456 ms (x2.84), MS-MPEG4 v3 749 -> 324 ms (x2.31), WMV1 668 -> 317 ms (x2.10), WMV2
413 -> 327 ms (x1.26), VP9 (2 tile columns) 21917 -> 1628 ms (x13.46, 13.6 ms per picture). No VC-1
encoder is installed, so there is no HD VC-1 clip.

Whole-decoder audio checks (same run as the kernel table): DTS-ES, DTS-HD MA 7.1 and TrueHD/Atmos test streams decode to
identical PCM with and without the kernels. DTS-ES went from 50.5 to 12.8 ms and DTS-HD MA 7.1
from 233.5 to 189.8 ms. Several `.dtshd` samples decode to 0 bytes in this harness mode on both
paths, so they don't exercise the kernels.

8x8 VP9 blocks of 8-bit video run on eight 16-bit lanes when their absolute coefficient sum is
within a limit (32767) that `gen_simd_vp9_butterflies16.py` proves from the exact linear form of
every step of `kernels/av/dovo_vp9_butterflies.inc` (the 32-bit transforms, which it reads to write the
16-bit ones): products and their sums stay in 32 bits, so the result is the reference's bit for bit;
other blocks take the 32-bit path. 16x16 and 32x32 gain nothing from it and keep the 32-bit path.

The VC-1 in-loop deblock kernel checks each four-line group's deciding line first (the Swift's
early exit) and filters with vectors only where both groups of an eight-line run qualify: VC-1
advanced decode x1.39 -> x2.26. Kept off: the VC-1 put kernel (passes its checks). WMA's MDCT already runs on Accelerate's vDSP DCT-IV
(float), so it gets no kernel of its own.

**Frame threading (2026-11-26).** MPEG-4 Part 2 and VC-1 B-pictures (never references) decode on
worker threads beside the next anchor, from about SD up (smaller pictures decode faster than the
hand-off). Each runs on its own context and target picture: MPEG-4 B-pictures read the two anchors
and the newer anchor's macroblock store (anchors alternate between two stores); VC-1 ones get the
parsed header state and bitplanes copied over. An anchor waits only for B-pictures still reading
the frame or store it overwrites (VC-1: an anchor with intensity compensation waits for all, as it
rewrites its references' maps; field-coded and intensity-compensated B-pictures stay on the
decoding thread). Pictures leave in decode order with their times handed out on the way out. The
video checks decode every stream three ways (reference, kernels, kernels with threads) and require
identical pictures and times: 33 streams pass, among them three FATE VC-1 streams with B-pictures
remuxed to MKV/AVI. 1080p MPEG-4 ASP (synthetic, I B B): 4106 -> 931 ms for 120 pictures (x4.4,
7.8 ms per picture); quarter-pel x6.5. Next for threading: row-progress waits so anchors overlap
too, then VC-1 slices and MPEG-4 video packets in parallel.

**Still to measure:** VP9 with `NativeSimd.enabled` on and off on the iPhone 17 Pro.

Unencrypted disc copies play in the native engine the way dedicated disc players open them: the
main movie starts by itself, as one continuous file with its chapters, languages and seeking.
Everything is our own code, written from the formats' published structure (ECMA-167 and the OSTA
UDF profile; the BDMV navigation files). Compile- and harness-checked; not yet tried on the phone.

**What opens** (`MediaReaders.openChecked`, `DiscLocation`): a disc image (`.iso`, a local file or
an http(s) link read by range), a disc root folder, its `BDMV` or `VIDEO_TS` folder, a Blu-ray
`BDMV/index.bdmv`, or a DVD `VIDEO_TS/VIDEO_TS.IFO`. Names on the disc match in any case.

- **Disc images** (`DiscUdf.swift`): the anchor, the volume descriptor sequence (reserve copy as a
  fallback), partition maps (physical, sparable read as physical, and the UDF 2.50/2.60
  **metadata partition** with its mirror as a fallback), the file set, file entries and extended
  file entries, short / long / extended allocation descriptors with continuation extents, data
  embedded in the entry, and unrecorded extents read as zeros. Directories load one at a time on
  request. A file inside the image is an `ExtentByteSource` over its extents, so an `.m2ts` or a
  `.VOB` is read in place with seeking and nothing is extracted. UDF 1.02 (DVD) works the same way.
  Virtual (VAT) partitions, used only by incrementally written discs, are not read.
- **Navigation files** (`BluRayFiles.swift`): `index.bdmv` (first play, top menu, titles),
  `MovieObject.bdmv` (the playlists each movie object plays by number), `*.mpls` (play items with
  in / out times, connection conditions and angles, the STN table, playlist marks) and `*.clpi`
  (the programme's PIDs and coding types, STC sequences, and the EP map whose entry points give
  each keyframe's PTS and source packet). AVCHD spellings (`.mpl` / `.cpi` / `.mts`) are read too.
- **Main title** (`BluRayDisc.swift`): playlists under a minute are left out; a playlist that
  repeats another's clips, in and out times is hidden as a duplicate. The longest playlist is the
  movie; within a second of each other, the one a title's movie object plays, then more chapters,
  then the lower number wins. When eight or more playlists sit within 10 % of the longest
  (playlist obfuscation), the one whose clip order is most sequential wins, then more chapters,
  then a movie object's choice. Every other title stays in `BluRayDisc.titles` (with duration,
  chapters, clips, angles and streams) for an "Other titles" menu later;
  `BluRayPlaylistReader(disc:playlist:)` already opens any of them. What a disc's navigation said
  is kept for a minute, so the probe, the player, the subtitle index and the AirPlay scan read it once.
- **Playback** (`BluRayPlaylistReader.swift`): one `MediaReader` over the playlist's clips, each
  read by `MpegTsDemuxer`. Item *n* starts on the timeline where item *n − 1* ended; a packet's time
  is its clip time minus the item's in time plus the item's start, so times run on across clips
  whatever each clip's clock does. A clip is entered at its in time and left once every audio and
  video track is half a second past its out time; packets outside [in, out) are dropped. A later
  clip whose stream configuration differs hands its new format out with its first packet.
  Seeking finds the item, then the CLPI EP map's last entry point at or before the target on the
  video PID (the keyframe's first packet), falling back to the TS reader's bisection when a clip
  has no EP map (entry point times keep only the PTS bits above the ninth, so a seek may start at
  a keyframe up to 5.7 ms after the target). Chapters are the playlist's entry marks (`MediaChapterProviding`). Tracks follow
  the STN table: only what it lists, in its order, with its languages; the first primary audio is
  the default and no subtitle is on by default; interactive graphics, secondary audio and
  secondary video are left out. The AirPlay keyframe scan runs each clip's own fast TS scan and
  marks item starts as possible configuration changes.
- **DVD** (`DvdDisc.swift`): the title set with the most video plays (its `VTS_nn_1…9.VOB` end to
  end through `ConcatByteSource` into `MpegPsDemuxer`, which stitches the cells' clock jumps),
  with the subpicture palette from `VTS_nn_0.IFO`; menus are never played.
- **Encrypted discs are refused**, never played as noise and never worked around. Blu-ray: the
  main title's first clip is sampled at four places, four aligned units (6144 bytes) each; a unit
  is encrypted when its packets lose their sync bytes after the first 16 bytes and its
  copy-permission bits are set. A decrypted backup that kept its `AACS` folder plays; a disc whose
  only playable title can't be found while it has `AACS` / `BDSVM` folders or scrambled streams is
  refused as encrypted too. DVD: PES scrambling-control bits on the title set's packs (CSS). The
  player fails with the error code `encrypted` (never handed over) and the app says "This disc is
  encrypted. Dovo plays only unencrypted disc copies."
- **App:** the native state carries `chapters` (Pigeon `AvChapterMsg`), mapped to the player
  snapshot's chapters; the statistics name the container "Blu-ray" and use the disc's stream
  bytes for the bit rate. `.iso`, `.bdmv` and `.ifo` are in `discExtensions` (routed to the native
  engine on iOS); the library lists a disc copied into a folder as one video (opened through its
  `index.bdmv` / `VIDEO_TS.IFO`), `.iso` files classify as video, the video picker and the app's
  document types accept `public.iso-image`.
- **Harness:** `bdinfo <disc>` (titles, the main one, chapters, STN streams, tracks), `demux <disc>`,
  `bdmake <dir> [iso]` (the synthetic test disc). `selfcheck` builds a synthetic Blu-ray from the
  seed `h264_ac3.m2ts` (two clips on unrelated clocks, a main playlist that enters a clip mid-way
  and comes back to the first clip, a duplicate, a multi-angle title, a short one, EP maps) and
  checks the title choice, multi-clip continuity (every picture once, no gap, no step back), seek
  accuracy through the EP maps, chapters, STN tracks, the keyframe scan, UDF 2.50 images with a
  metadata partition and continued allocation descriptors, UDF 1.02 images (ours and one made by
  `hdiutil`), encrypted-disc refusal (folder and image), a decrypted backup with its AACS folder,
  playlist obfuscation, and a DVD title set (folder, image, CSS refusal). The UDF 2.50 test image
  also mounts in macOS's own UDF driver with identical files, which checks the writer against an
  independent reader.
- **Limits:** no real disc has been read yet (none available); the main angle only (other angles
  are listed); text subtitles (TextST) and anything on a sub path (secondary audio, PiP video,
  out-of-mux subtitles) don't play; no disc menus (HDMV interactivity, BD-J), by design; a
  non-seamless item that enters its clip between keyframes loses the pictures up to the next
  keyframe; DVD chapters (PGC programs) and DVD title choice by the IFO's title table aren't read
  (the largest title set plays whole, including all its programme chains); multi-angle DVDs play
  their interleaved blocks as stored; incrementally written UDF (VAT) isn't read; on iOS a disc
  folder can be opened from the app's own folder (Files sharing) but there is no folder picker
  yet, so a `BDMV` folder elsewhere needs a picker that keeps a security-scoped folder bookmark.

## RealMedia (2026-11-26, branch `formats-real`)

RealMedia files play in the native engine with our own reader and decoders; nothing comes from a
library. The formats have no public specification: the decoders were written from a study of the
reference implementations and checked against a reference decode, and the number tables they need
come through the generated-table pipeline (`gen_real_video_tables.py` writes `video/real/tables.rs`,
`gen_real_audio_tables.py` writes `audio/real/tables.rs`; credited on the Licences screen).
Harness- and oracle-checked on the FATE samples; not yet tried on the phone.

| Format | Code | Status |
|---|---|---|
| RealMedia container (`.rm`, `.rmvb`), stand-alone RealAudio (`.ra` v3/v4/v5) | `RealMediaDemuxer`, `RealMediaHeaders` | Packets identical to the reference demuxer on every sample |
| RealVideo 3.0 / 4.0 (RV30, RV40) | `RealVideo34Decoder`, `…Dsp`, `…Codes`, `…Tables` | **Bit-exact**: every picture identical (RV30 352×240 and 160×120, RV40 576×320 with B-frames), presentation times identical |
| RealVideo 1.0 / 2.0 (RV10, RV20) | `RealVideo12Decoder` on the H.263 decoder's bit reader, tables, transform and motion compensation | 54–77 dB PSNR per picture (the 8×8 IDCT is not specified exactly); every picture, in order |
| Cook (RealAudio G2/8): mono, stereo, joint stereo, multichannel | `CookDecoder` | 47.7–97 dB PSNR (noise filling is random by design) |
| ATRAC3 in RealMedia (joint stereo included) | `Atrac3Decoder` | 122–160 dB PSNR against the current reference |
| RealAudio 1.0 (14.4) | `RealAudio144Decoder` | **Bit-exact** |
| RealAudio 2.0 (28.8) | `RealAudio288Decoder` | 112–118 dB PSNR |
| Sipro 5.0 / 6.5 / 8.5 / 16 kbit/s | `SiproDecoder`, `RealSpeechFilters` | 132–148 dB PSNR |
| AAC (`raac`/`racp`), AC-3 (`dnet`) in RealMedia | the existing decoders | routed as `A_AAC` / `A_AC3` |

- **Reader** (`RealMediaDemuxer.swift`): the file header, PROP (length, index and data offsets),
  CONT (title, author, copyright, comment), MDPR per stream with multi-rate MLTI groups (each
  encoding a track, the first one default) and the logical-fileinfo properties, DATA chunks
  (several in a row), version 0 and 1 packet headers, and a search for the next good header after
  damage. Video frames are gathered from whole-frame, multi-frame and sliced packets into the slice
  table layout Matroska also uses for RealVideo. Audio interleaving is undone a block at a time
  (28.8's `Int4`, the generic `genr` of Cook and ATRAC3, Sipro's `sipr` with its nibble swap);
  `vbrs`/`vbrf` AAC packets are split at their length tables; byte-swapped AC-3 is put right.
  Every audio packet leaves as one codec frame, timed from its block. Seeking uses the INDX
  chunk's keyframes, or one walk over the packet headers. Track ids follow Matroska (`V_REAL/RV40`,
  `A_REAL/COOK`, …), so RealVideo in Matroska takes the same decoders.
- **RealAudio in Matroska:** Matroska stores RealAudio as interleave rows (one row per block) with
  the RealAudio header as CodecPrivate. The Matroska reader undoes the interleaving with the same
  shared `RealAudioDeinterleaver` (`RealAudioInterleave.swift`) the RealMedia reader uses: the
  codec picks the interleaver (Cook and ATRAC3 `genr`, Sipro `sipr`, 28.8 `Int4`), the header gives
  the geometry (rows, row size, frame and sub-packet sizes). A track whose header is missing or
  doesn't hold together is marked unusable (held back, never played as noise). `selfcheck` writes
  the RealMedia samples' raw rows into synthetic Matroska files (Cook stereo and mono, Sipro 8.5
  and 16k, 28.8) and checks that they decode to exactly the same samples as the RealMedia files,
  and that a RealAudio track without its header is held back.
- **RealVideo 3.0 / 4.0:** slice headers with picture size changes (RV30's size list, RV40's
  coded sizes), intra 4×4 (nine modes from neighbour context codes) and 16×16 with a separate DC
  block, P 16×16 / 16×8 / 8×16 / 8×8 and 16×16 with separate DC, skip runs, B forward / backward /
  bidirectional / direct with distance-scaled vectors, third-sample (RV30) and quarter-sample (RV40)
  luma filters, eighth-sample chroma, RV40's distance-weighted blending, the 4×4 integer transform,
  both deblocking filters row by row, and presentation order with B-picture times from the picture
  clock. 576×320 RV40 decodes at about 220 pictures a second on one Mac core.
- **RealVideo 1.0 / 2.0:** both picture headers (RV10's DC differences and slice positions; RV20's
  clock, size list and slice addresses), H.263 macroblocks with RV20's advanced intra coding
  (DC/AC prediction, its own coefficient code), modified quantisation with the chroma quantiser,
  the in-loop deblocking filter and B pictures (direct, forward, backward, bidirectional).
- **Cook:** scrambled groups, gain profiles, envelopes, the bit allocation and vector codes,
  joint stereo coupling and multichannel groups by channel mask; the first two frames prime the
  overlap.
- **ATRAC3:** gain control, tonal components, 32-subband spectra with constant- or variable-length
  codes, four inverse MDCT bands with QMF synthesis, joint stereo matrixing and weighting.
- **Speech:** 14.4 is integer and bit-exact; 28.8's backward-adaptive synthesis and gain predictors
  (hybrid windows, Levinson-Durbin); Sipro's four modes with their postfilters.
- **Also fixed on the way:** the shared H.263 / MPEG-4 motion vector code had wrong codes for
  differences 17–32 (it broke RV10/RV20 and any H.263 or MPEG-4 Part 2 stream with large vectors).
- **Harness:** `audiopcm`, `videoyuv` and `packets` modes (see `main.swift`); every decoder was also
  fed truncated and byte-flipped packets (eight to ten seeds per sample) without a crash or hang.
- **Limits:** RealAudio Lossless (`LSD:`, `A_REAL/RALF`) has no decoder, so those files stay
  refused; RV10's overlapped motion compensation variant (sub-version micro 2) is not done; RealVideo
  6 (`.rmhd`) is not part of RealMedia's classic formats and is not handled; a damaged final
  interleave block is dropped rather than zero-filled.
- **Routing:** `.rm`, `.rmvb` and `.ra` go to the native engine (`nativeEngineExtensions`; `.ra` is
  the one audio-only extension there, since nothing else plays it on iOS, and the library files it
  as audio). `.ram` is a RealMedia playlist of links, not audio, and stays out.

## Robustness (branch `step3-robustness`, 2026-11-26)

Goal: the readers and decoders never crash, hang or use unbounded memory on broken, truncated or
hostile files, and play as much of them as a reference player does.

**Tools** (`packages/dovo_media_engine/tool/native_codecs/`; test media stays outside the repo in
`~/Desktop/vecvel/dovo-test-media/`):

- `robust.swift`: harness modes `probe`, `fuzz`, `mutate`, `replay`. Each runs in a child process
  with a time and a memory limit (exit 98 / 97), so a trap, a hang or runaway memory is recorded.
- `corpus.py`: every corpus file through `probe`, compared with the reference tools (container,
  tracks, packet counts, decoded frame and sample counts, PSNR / SNR of the output). Writes
  `report.tsv`, `report.json` and `summary.txt` (with the peak memory of the heaviest file).
- `fuzz.py`: mutations of small seed files (byte and bit flips, truncation, corrupted length
  fields, duplicated / removed / overwritten chunks), per reader and per decoder (packet bundles).
- `regress/` and `regress.sh`: every fixed fuzz finding as a small gzipped input (reader inputs
  shrunk with `minimise.py`), replayed each in its own process; all must end cleanly.
- `make_seeds.sh`: writes the seed files (68 in the test-media folder).
- `run.sh` takes `DOVO_HARNESS_OUT`, `DOVO_HARNESS_FLAGS`, `DOVO_HARNESS_CFLAGS` (clang flags for
  the C kernels) and `DOVO_HARNESS_BUILD_ONLY`. Address-sanitizer build:
  `DOVO_HARNESS_FLAGS="-g -sanitize=address -Xllvm -asan-globals=0"`,
  `DOVO_HARNESS_CFLAGS="-g -fsanitize=address"`. Global redzones stay off for Swift: the compiler
  sizes a statically laid-out array of `(UInt32, UInt8)` tuples by its last element's size, not
  its stride, so copying such a table (the VC-1 code tables) reads as a 3-byte overflow (a
  toolchain false positive, reproduced with a ten-line program). Heap, stack and the C kernels'
  globals stay checked.

**Corpus.** 851 files from 38 directories of the public sample suite (about 550 MB), each with a
120 s and 1 GB limit.

| Run | ok | mismatch | unsupported | crash | hang | memory | skipped (not ours) |
|---|---|---|---|---|---|---|---|
| Before (v1.2-wip at 207610ed) | 458 | 62 | 23 | 2 | 0 | 1 | 305 |
| After (`step3-robustness`) | 593 | 31 | 11 | 0 | 0 | 0 | 216 |

Peak memory over the whole corpus: 67 MB (`vc1/ilaced_twomv.vc1`). The 68 seeds: 56 ok, 0 crash,
hang or memory. The remaining mismatches were reader and decoder parity, not robustness: closed
on `step3-readers` (see "Reader parity").

**Fuzzing.** `fuzz.py --mode both --budget 3000` over the 68 seeds: 348 000 mutations per round
(204 000 for readers only), each round with a new generator seed. Finds per round, all fixed and
kept as inputs in `regress/` (17 files, 12 KB): round 1 (the merged build) MXF read, Wave64 chunk
size, RealAudio seek; round 2 MXF partitions; round 3 a VP8 key frame with a damaged size
(5446×8066 from 288 bytes) after which every frame was concealed at that size, about a second
each; round 4 a Motion JPEG frame claiming gigapixels (3.3 GB); round 5 MP4 sample-to-chunk runs
past the offset table, H.264/HEVC order-count widths beyond 16 bits (counts near 2^62), and a
damaged chained-Ogg first page entered again and again (a hang); round 6 a VC-1 sequence header
claiming 8192×8192 (656 MB); round 7 a CAF chunk size; round 8 (readers only) an IVF frame time
at the limit plus its duration; round 9 (readers and decoders, the final build): no finds. The
four finds of the first triage on the old baseline (TrueHD decode, MP4 init, Ogg granule times,
Matroska element walk and Info duration) were reproduced with a harness built from that baseline,
minimised, and replay cleanly now.

**Address sanitizer.** The SIMD kernel checks (every check identical, the C kernels
instrumented too), `regress/`, a decoder-mode fuzz round (14 400 mutations) and a reader-mode
round (10 200): one find, a VC-1 B-picture vector prediction that read the row above on a
slice's first line, before the vector array (the value was never used; fixed), then clean.

**Fixed in this round** (on top of the earlier reader hardening: capped 64-bit fields and
saturating times in ASF, Matroska, Ogg, FLV, AVI, TS, PS and MP4; Matroska resync; LZO and zlib
tracks; TrueHD access-unit offsets and damaged restart headers):

- MXF: partition, index, RIP and KLV lengths capped; edit and sample rates outside any real file
  refused; times saturate. Wave64 / RF64 / OpenDML 64-bit sizes capped. RealAudio seeks saturate.
- AVI: a damaged chunk header no longer ends the file; reading resumes at the next whole chunk
  and each stream's clock comes from the index there.
- Ogg: page checksums are verified; a damaged page is dropped with the packets it touches (they
  decoded to noise), a damaged page header resumes at the next page.
- VP8: a first partition too small for the frame's macroblocks (under half a bit each for a key
  frame, a hundredth for an inter frame) is damage: the frame is dropped.
- Motion JPEG: frames over 64 megapixels are skipped. CAF chunk sizes capped; raw-stream index
  end times saturate. MP4: chunk runs past the offset table. H.264/HEVC order counts: parameter
  sets with widths outside 4–16 bits ignored. Ogg: a damaged chained-link first page no longer
  loops.
- VC-1 (small guards in the video-decoder branch's area): B-picture prediction reads the row above
  only where it exists; sequence headers beyond 4096 × 4096 (no level allows them) are refused
  and an entry point's size stays within the sequence's maximum.
- WMA 1/2 and WMA Lossless: the frames still held at the end of a file play (`drain`, called by
  the player through the concealer); a frame the file cuts short is dropped.

**Concealment.** Checked on synthetic 6 s clips (GOP 25) of MPEG-2 (progressive and interlaced),
MPEG-4, MS-MPEG-4 v3, H.263, Theora, VP8, VP9, WMV2 and MJPEG, each damaged three ways (256 random
bytes at 45 %, 4 KB of zeros at 30 %, cut at 60 %) and compared picture by picture with the clean
decode: no trap or hang; every damaged clip is identical to the clean decode again from the next
keyframe; pictures in between are concealed (MPEG-1/2 from the reference with neighbour motion,
VP8 from the last picture, VP9 dropped until the next decodable frame) with no more garbage
(< 20 dB) pictures than the reference decoder shows on the same damage, and fewer on AVI and Ogg
(the reference shows 66 garbage pictures on the zeroed MS-MPEG-4 AVI, we show 3). A file cut
inside an MP4 without its index (moov at the end) still has no reader, as with the reference.

**Oracle mismatches closed in this round:**

| File | Before | After |
|---|---|---|
| `mpeg2/mpeg2_field_encoding.ts` (field pictures) | 13.8 dB | 67.6 dB mean (the IDCT level of every MPEG-2 stream); the last picture is cut by the file and concealed differently (25 dB) |
| `mpeg2/t.mpg` (field pictures with B) | 323 of 353 pictures, 15–21 dB | 353 of 353, 66.2–69.6 dB (B field skipped macroblocks predict from the same parity) |
| `mpegts/dovi-p7.ts` | 9 of 10 packets (the untimed last picture merged / repeated a time) | 10 of 10, each with its own time |
| WMA Pro (both FATE samples, seed) | −4 to 2 dB (the output was inverted) | 135–138 dB, equal within float rounding (the corpus's "exact") |
| WMA 1/2, WMA Lossless | 2048 / 8192 samples short at the end | full length, bit-exact |
| DTS in Matroska (seeds, the suite's streams wrapped) | 12 dB: the corpus compared with the reference's float decode | bit-exact against its integer decode (the decoder was already; the comparison was wrong) |

MPEG-2 is not bit-exact anywhere (the reference uses its own integer IDCT); every MPEG-2 stream
sits at 65–72 dB. DTS:X (`dtsx_7.1.4_24bit.dts`) stays different by design: the reference
outputs the embedded 7.1 downmix, we output the 7.1.4 presentation; checked: each of the
reference's L, R, Ls, Rs equals ours plus 0.7071 × its height channel to one LSB, and C, LFE, Lsr,
Rsr are identical.

**Regression check.** DTS / TrueHD bit-exact list (25 streams) and the full video list (346
files, 252 bit-exact) give the same results as the pre-merge `v1.2-wip` build, apart from the
improvements above.

## Reader parity and raw-stream readers (branch `step3-readers`, 2026-11-27)

Goal: every corpus difference between our readers and the reference prober closed, either by
matching the reference's packets and times or by a documented behaviour of ours that plays
better; readers for the raw streams that had none.

**Corpus** (`corpus.py`, the 851 files of the public sample suite). `corpus.py` now reports a
file as `intended` when its difference is one documented below (`INTENDED` in the script, the
reason in the report line); raw VC-1, RCV, H.263, MPEG-4 Part 2 and MPEG video streams go through
our own readers (the reference wrapped them in Matroska before); audio is aligned by FFT
cross-correlation over ±4096 samples (the old fixed lag list missed real offsets).

| Run | ok | intended | mismatch | unsupported | crash | hang | memory | skipped |
|---|---|---|---|---|---|---|---|---|
| Before (`v1.2-wip` at 3af000f6) | 594 | — | 30 | 11 | 0 | 0 | 0 | 216 |
| After (`step3-readers`) | 614 | 15 | 0 | 6 | 0 | 0 | 0 | 216 |

Peak memory 65 MB. The six unsupported files are encrypted (five CENC / PIFF samples, one Windows
Media DRM file): not decoded by design.

**Matched to the reference** (packets and times equal, decoded output exact or within the
codec's own tolerance):

- Raw H.264: data partition A starts a picture (`data_partitioning*.h264`: 1 → 10 packets);
  pictures are cut by first-macroblock order (slices in arbitrary order, a lost first slice);
  MVC prefix / subset-SPS / extension NAL units stay in the base view's access unit.
- Raw HEVC with more than one layer (`frame-packing-*`, `mv_nuh_layer_id.bit`): NAL units of other
  layers belong to the base layer's access unit; parameter sets, order counts and keyframes come
  from layer 0 only (10 → 5 packets, as the reference).
- MPEG-PS: a DVD still frame (one picture in the file: `dvd_still_frame.vob`,
  `dvd_single_frame.vob`) is a video track and its picture plays.
- MPEG-TS: an audio PES without a length, or a last frame waiting for what follows, still tells
  the stream's format in the probe (`pmtchange.ts`: 0 → 3 audio tracks); streams leaving at a
  programme change flush (while reading only, never after a seek). Opus in TS (`A_OPUS/TS` had no
  decoder): the OpusHead from the channel-configuration descriptor (RFC 7845 default streams and
  mapping; dual mono as family 255), access units split at their control headers, start trim as
  codec delay, end trim as padding, a first PES without a time timed back from the next
  (512/512 packets, 138–145 dB per channel against the reference).
- Elementary AC-3 / E-AC-3: dependent substreams make the stream E-AC-3 even when its independent
  frames are plain AC-3 (`the_great_wall_7.1.eac3`).
- WAV: 16-bit stereo PCM carrying IEC 61937 bursts (AC-3, E-AC-3, MPEG audio, AAC, DTS I–III)
  plays the compressed audio (`Iec61937Stream.swift`; 16 → 42 packets, 6 channels).
- MXF: a frame element holding both fields of an H.264 frame stays one picture, a cut last element
  plays short (`SonyXAVC…MXF`: 12 → 7 packets); the primer pack's dynamic tags are read, so a VOL
  in a writer's private descriptor tag configures MPEG-4 (`C0023S01.mxf`: nothing → 95/95
  pictures bit-exact); A-law sound decodes.
- MP4 / QuickTime: a single edit ending inside the media cuts it, audio with padding on its last
  frame (`sbr_edit_end.mp4`: 50 → 27 packets); `cmov` compressed movie headers are inflated
  (`VP3_kevina-*.mov` straight from the file: 147/147 and 364/364 pictures exact); QuickTime sound
  counted in PCM frames (sample size 1) is cut into the codec's packets from the version-1 sound
  description (`ms\0U` MP3: 312 853 one-byte samples → the reference's 272 packets); ALAC whose
  configuration sits bare in `wave` (`01snd09.mov`), Vorbis `msVo` with its `glbl` headers, PIFF
  `wma ` with `wfex`, VC-1 random access on entry points in Smooth Streaming files
  (`vc1-wmapro.ism`: unsupported → VC-1 exact, WMA Pro 100 dB).
- ASF: a cut file's last packet is read and the object it ends goes out short (`vc1.cmplx.wmv`:
  246 → 247 packets, all pictures exact). AVI: chunk ids with a zeroed type (`00\0\0`,
  `T263_atomic.avi`: 0 → 269 video packets, exact); frames inside byte-timed audio chunks are timed
  by their place in the chunk; a cut last frame plays (512/512 MP3 packets, times equal).
- Ogg: every stream's first page is read before the media starts (a VP8 stream needing one header
  hid the Vorbis stream after it); VP8 granules time the end of the page's last frame; a chained
  link's audio starts where the link before ended, its pre-skip cut there
  (`MediaPacket.trimBeforeNs`; `ogg-opus/chained-meta.ogg` exact).
- Matroska Opus without CodecDelay: the OpusHead pre-skip is the delay, counted from the track's
  first block (`tron.6ch.tinypkts.mka` exact; 24 samples shorter than the reference because the
  file's block times are rounded to the millisecond).
- MLP (DVD-Audio; `A_MLP` had no decoder): its major sync (rate, channel assignment) feeds the
  TrueHD decoder; both MLP samples bit-exact.
- Free-format MPEG audio (no bit rate in the header): a frame runs to the next header (layers II
  and III; a raw stream needs a longer run of frames before it is taken for one).

**New raw-stream readers** (`ElementaryVc1H263.swift`; routed in the player, the library, the media
info reader, thumbnails and the iOS document types):

- `.vc1` (VC-1 Advanced profile, SMPTE 421M Annex E start codes): a packet per frame with its
  sequence header, entry point and user data; field and slice start codes stay inside; size and
  frame rate from the sequence header; entry points are the seek points. All six FATE streams
  bit-exact (`SA00040`, `SA00050`, `SA10091`, `SA10143`, `SA20021`, `ilaced_twomv`).
- `.rcv` (VC-1 Simple / Main in RCV, versions 1 and 2): STRUCT_C as the WMV3 configuration, frame
  sizes and key flags, version 2's times and frame rate. `SMM0005` and `SMM0015` bit-exact; a
  version-1 copy of `SMM0015` (which the reference can't open) gives the same pictures.
- `.h263` / `.263`: cut at picture start codes, times from the temporal reference at the picture
  clock (29.97 Hz or an H.263+ custom clock), size from the source format or the custom picture
  format. `messenger.h263`: all 96 pictures.
- VP8 in Ogg (the reader existed but lost every stream after the VP8 one): generated VP8 + Vorbis
  files with and without alt-ref frames give every packet at the reference's time, video and
  audio exact.
- Raw H.264 PAFF: the two fields of a frame make one packet, also behind delimiters and parameter
  sets, as containers store them and the hardware decoder takes them (`CVFI1_Sony_D` 34 → 17,
  `Sharp_MP_Field_1_B` 30 → 15, `CVPA1_TOSHIBA_B` 138 → 90: the reference's frame counts). Raw
  MPEG-2 field pictures pair the same way (`sony-ct3.bs`, 7/7 exact).

**Our behaviour by design** (the corpus's `intended` lines):

- MP4 edit lists (`mov-3elist*.mov`, `mov-elist-starts-ctts-2ndsample.mov`,
  `mov-2elist-elist1-ends-bframe.mov`, `mov_editlist_reorder_delay.mp4`): edits that continue the
  media where the one before ended join it and are decoded once; the reference decodes the GOP
  around each edit boundary again as discarded packets (74 packets against our 48). Edits that
  skip or repeat media rewrite the sample table: the edit's pictures at the edit's times, the
  pictures only needed for decoding as decode-only packets (`MediaPacket.decodeOnly`, hidden by
  the player's layer and software paths and by the harness). Checked against the reference's
  decoded frames: the same pictures in the same order (48/48, 42/42, 118/118); the first edit's
  pictures keep their composition times (the reference shifts only its first edit).
- `wwwq_cut.mp4`: a cut file; we play every sample present (119 video, 153 audio packets), the
  reference stops at the first sample of a track it ignores that lies past the end (30, 39).
- `he_free.bit`: free-format MP3, which the reference misreads as G.729 and can't play; ours plays
  at 86 dB against the conformance suite's PCM.
- `pmtchange.ts`: a new programme's streams carry on the first programme's tracks (one track per
  kind across the change); the reference lists every PID of both programmes.
- `dovi-p7.ts`: the profile 7 enhancement layer's PID is not a track; its base layer plays.
- `dvbsubtest_filter.ts`: a declared audio stream without a single packet is not offered.
- `MovText_capability_tester.mp4`: empty timed-text samples (the gaps between cues) are not
  packets; each cue carries its own end.
- `ogg-vorbis/chained-meta.ogg`: a chained link's header packets are its new configuration, not
  media packets; each link plays the 1323 samples its last granule gives (the reference 1195).
- `bbc2.sample.h264`: field pairs in one packet (above).
- `flv/multitrack.flv`: every multitrack id is a track (5 video: H.264 ×2, VP9, AV1, HEVC; 5 audio:
  AAC ×2, Opus, FLAC, AC-3), each track's packets equal to a count of the file's tags by the
  enhanced-FLV layout; the reference splits them into 13 streams, most unreadable.
- `dtsx_7.1.4_24bit.dts`: the 7.1.4 presentation plays (unchanged, see Known gaps).
- Noted, not a difference in content: `mov_neg_first_pts_discard_vorbis.mp4` (now played) starts
  568 samples (13 ms) earlier than the reference, which places this test file's first packets on
  a grid of its own; the audio is equal at that offset (137 dB).

**Fuzzing** (`fuzz.py`, 19 new seeds: raw VC-1, RCV v1 / v2, H.263, PAFF H.264, data
partitioning, multi-layer HEVC, VP8 in Ogg, VP9 with two tile columns, FLV multitrack, IEC 61937
WAV, Opus in TS, MLP, edit-list MOV, `cmov` MOV, PIFF, MXF with dynamic tags, free-format MP3, a
programme change): 27 000 reader mutations, then 87 000 reader and decoder mutations plus 102 000
reader mutations over the 68 earlier seeds, then 93 000 on the final build. Two finds, both fixed
and kept in `regress/`: a `cmov` whose damaged zlib data inflated to a garbage movie claiming
millions of fixed-size samples (now the Adler-32 is checked and no table claims more samples than
the file has bytes), and **a VP9 hang that real streams hit too**: with two or more tile columns
and a width off the 64-sample grid (1366×768, for one) the partial last superblock column belonged
to no tile and reconstruction waited forever for it; such a stream now decodes bit-exact. An
address-sanitizer build (Swift and the C kernels) then ran 18 600 reader and decoder mutations
over the new seeds: no finds.

**Checks on the final build:** `regress.sh` 19/19 (plain and address-sanitizer builds),
`selfcheck` passes (it caught a programme change flushing after a seek, fixed), SIMD 81/81, the
DTS / TrueHD bit-exact list (25 streams) identical to the pre-merge build, the whole iOS plugin
type-checks against the iOS simulator SDK, the Dart tests of the extension lists pass. The final
corpus run gives the table above again (614 / 15 / 0 / 6, 0 crash / hang / memory, 66 MB peak).
MP4 audio edits now end where the edit says (`440hz-10ms.m4a` 441 samples, its stated 10 ms;
`h264refframeregression.mp4` 376 320, its 7.84 s): the reference ignores an audio edit's end.

## Engine core in Rust (branch `claude/rust-core-f98072`, from 2026-11-27)

Owner decision 2026-11-27 (ENGINE_TODO §3C): the engine's portable core (readers, decoders,
subtitles, packaging) moves from Swift to Rust, area by area, so one memory-safe core parses
untrusted files for iOS, Android and later the desktop apps. Swift keeps only what talks to Apple's
system (VideoToolbox, audio output, Metal, Network.framework, AirPlay, Share).

**Layout.** `packages/dovo_media_engine/core/` is a Cargo workspace whose crates build into one
static library, `libdovo_core` (ENGINE_TODO §3D). `base` holds what every kind of media shares: `io`
(byte sources: local files read by the core itself, any other source through the platform's
callbacks; the buffered cursor and the saturating integer helpers the readers share), `bits` (bit
readers and VLC tables), `compress` (inflate), `faults` (the fault count and catch), `threads` and
`samples` (speaker layouts and mixing matrices). `av` holds the audio and video core: `types`
(tracks, packets, attachments, chapters, the `Reader` trait), `codec` (parsing the readers
share: bit readers, H.264 / HEVC parameter sets and SPS fields, in-stream HDR signalling and Dolby
Vision records, audio frame headers and the frame splitter, AAC configs, picture order counts and
presentation order, MPEG-4 VOL headers, the first-frame codec sniffer), `containers` (one module per reader, including standalone `.wv` WavPack and `.mpc` Musepack SV7/SV8), `decoders` (portable software audio decoders including WavPack `A_WAVPACK4` and Musepack `A_MPC`/`A_MPC8`, plus software video decoders including CineForm `CFHD` / SMPTE ST 2073, Indeo 4/5 `IV41`/`IV50`, and SVQ3 `SVQ3`) and `kernels` (the bindings of its C kernels). `ffi` is the C interface and the only crate built as the library. The SIMD kernels stay C in `kernels/base/` and `kernels/av/`: the `build.rs` of `base` and `av` build them
into the same library with the `cc` crate, so the Rust decoders call them through FFI and the Swift
decoders still waiting to move link them from there. On 32-bit ARM the kernels take their plain C
path (their NEON code uses AArch64-only intrinsics, now guarded by `__aarch64__`).

**C interface.** `core/include/dovo_core.h`, kept in step with `ffi/src` by hand (a unit test checks
the layouts): open a reader over a file path or a platform source (`DovoSource`: size, read, an
optional reopen for background work, release), read its tracks (a version number changes when a
reader learns or changes tracks), attachments, duration and capabilities, seek, take packets (the
payload is handed over and released with `dovo_buffer_free`; a mid-stream format arrives with its
packet), and the extras a reader offers (`DOVO_CAP_KEYFRAME_INDEX`, `DOVO_CAP_TRACK_FILTER`,
`DOVO_CAP_MATROSKA_CUES`, `DOVO_CAP_KEYFRAME_SCAN`, `DOVO_CAP_CHAPTERS`, `DOVO_CAP_DISC_INFO`). A trap in
the core (a bad index, a broken invariant; debug, test and fuzz builds also trap on overflow, while
release builds rely on sizes validated at parse time) ends that reader instead of the app: the
interface catches it per call, keeps its description on the reader (`dovo_reader_fault`) and counts
it (`dovo_core_faults`); a decoder that traps stops until its next reset. Nothing is logged. The
harness fails on any fault.

**Swift side.** `apple/Common/CoreMediaReader.swift` wraps a core reader as a `MediaReader`; readers
with extras get a subclass that conforms to the same protocols the Swift readers did
(`CoreIndexedMediaReader: MediaKeyframeIndex`, `CoreMatroskaReader: MediaTrackFiltering`,
`CoreTsMediaReader: MediaKeyframeScanning`, `CoreDiscReader: MediaChapterProviding, MediaDiscInfo, MediaKeyframeScanning`),
so the player, probe, packager and rewrap writer don't know which language a reader is in. `MediaReaders.open` routes each moved container to the core.

**Builds.** Apple: `core/build-apple.sh` builds iOS device, iOS simulator (arm64 + x86_64) and macOS
(arm64) and makes `Frameworks/DovoCore.xcframework` (git-ignored), which `Package.swift` links;
`scripts/build_phone.sh` and the release lanes run it with `--if-stale` (only when a source is newer
than the framework) before `flutter build ios`; run it yourself after changing the core before any
other iOS build. Android: `core/build-android.sh`
(cargo-ndk, API 24) builds `arm64-v8a` and `armeabi-v7a` static libraries for the Android layer's
JNI build.

**Exactness.** Each reader must give exactly what the Swift reader it replaces gave. The harness's
`readdump` mode prints a reader's whole output: container and length, every field of every track,
attachments, chapters, every packet with every field (payload length and hash), the packets after a
few seeks, and the extras (keyframe indexes, format changes, the transport stream keyframe scan,
Matroska cue lookups, a read limited to the video track). `parity.py record` stored these dumps for
the whole test corpus (1 512 files) from the Swift engine before any reader moved
(`~/Desktop/vecvel/dovo-parity/baseline`); `parity.py compare` checks a build against them. Two runs of
the Swift engine itself differ on 8 files: its readers flush their tracks' last packets in Swift
dictionary order, which changes from run to run, and one MP4 frame length picks between tied values
the same way; parity compares those files as sets of lines (`UNORDERED`) or with the tied field
normalised (`NORMALIZE`). The Rust readers use a fixed order there.
