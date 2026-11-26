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
| 3a | **Our own DTS decoder:** core, then the DTS-HD MA lossless extension. **Done, bit-exact (2026-11-24).** Core (`DtsCoreDecoder.swift`): the ETSI TS 102 114 V1.6.1 bitstream with the reference decoder's integer reconstruction (dequantization, ADPCM, joint subbands, the integer DCT and 32/64-band synthesis, LFE interpolation). DTS-HD MA (`DtsSubstream.swift`, `DtsLosslessDecoder.swift`, `DtsDecoder.swift`): extension substream and asset descriptors, XLL channel sets, residuals, prediction, decorrelation, core + residual at each set's resolution, MSB/LSB parts, hierarchical downmix reversal, first-frame recovery after a seek, 96 kHz XLL over a 48 kHz core (64-band synthesis). **Checked against reference decodes on real discs:** DTS 5.1, DTS-ES, 96/24 cores and a synthetic stream 100 % identical on every channel; DTS-HD MA 5.1 16-bit, 7.1 24-bit and 5.0 96 kHz 100 % identical on every complete frame. Tables: `gen_dts_tables.py` derives everything the standard prints (two V1.6.1 print errors corrected from V1.2.1) and computes the DCT matrices; the reference number tables it does not print come from a plain-numbers JSON and are listed on the Licences screen. Not yet: DTS-ES/XCH, XXCH, X96 and XBR extensions (their core plays), bands above 96 kHz (band 0 plays), DTS:X objects. | done |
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

### Known gaps in what we built

- **DTS:** XLL peak-bit-rate buffering (frames split across substreams) is not implemented; a core carried only inside the extension substream (no backward-compatible core) is not decoded; LFF = 1 (128× LFE) uses the floating-point D.8 filter because the reference has no integer version.
- **TrueHD:** Atmos major-sync extension blocks were fixed without a sample to confirm.
- **Readers (5a):** untested on real files. Riskiest: TS seeking on Blu-ray rips, the TrueHD/AC-3 split in M2TS, Blu-ray LPCM channel order, HEVC parameter parsing for HDR, AVI with B-frames. Approximations: HEVC in AVI uses decode order as display order; H.264/HEVC in ASF takes stored times as presentation times; AVI seeks to non-refresh keyframes may shift video by a frame or two. Not handled: HDR mastering/light-level data from inside the stream, chained Ogg, DVB and teletext subtitles. Opening a TS link can read up to 24 MB to find its formats.
- ~~**Audio-only files** never play on the native engine~~ — **closed in step 6:** audio-only files play, and an audio track the engine can't decode no longer refuses the whole file.
- **AirPlay (4):** inside split long GOPs, seeking can show artifacts until the next keyframe; E-AC-3 7.1 channel signalling and the WebVTT time mapping for fMP4 are unverified; whether iOS has AC-3/E-AC-3 encoders shows only on a device (else AAC 5.1/7.1); H.264 10-bit can likely not be decoded on iPhone, so those casts hand back to the phone; snapshot, frame stepping and PiP are off while casting; the phone keeps the last frame under the AirPlay placeholder. Needs a real Apple TV test (hand-over, permission prompt, HomePod fallback, seeking, track switching, HDR10/HLG/Dolby Vision 5 and 8.1).
- ~~Still on libmpv until step 6~~ — **closed on iOS:** there is no libmpv in the iOS app; a format no reader or decoder covers fails as unsupported instead of falling back. The format branches (`formats-*`) are what closes the remaining formats.

### Gap-closing round (2026-11-25): merged, waiting for the test pass

Every branch below is merged into `v1.2-wip` (gap-fixes-2 through `reader-fixes`, 2026-11-25);
they are compile- and harness-checked only, so the limits above stay listed until the single test
pass confirms them.

| Branch | Closes | Still open after it |
|---|---|---|
| `gap-pictures` | Own Metal deinterlacer (field rate, all chroma layouts, hardware interlaced H.264/MPEG-2 too); true 4:2:2/4:4:4 output; MPEG-2 pulldown timing, scalable streams, MPEG-1 D-pictures; Theora header changes mid-stream; seek pre-roll | Data-partitioned slices whose breakpoint holds no coefficients |
| `gap-vpx` | Vectorised VP8/VP9 paths, row-pipelined decode on every core (single-tile VP9 included), native 8-bit VP9, 4:2:2/4:4:4/12-bit/sRGB output, no exclusivity checks in release | 12-bit full range loses 2 bits; display-layer acceptance of 16-bit formats needs a device check |
| `gap-vc1` | Interlaced frame deblocking, overlap and clamping; intensity compensation per reference; X8 intra; sprites (WMVP/WVP2); legacy transform; multires; pan-scan parsing; correct timestamps | Multires upscale filter is our choice (unspecified); pan-scan not applied on screen; sprite effects not drawn |
| `gap-dts` | XLL peak-bit-rate buffering; core carried only in the extension substream; integer 128× LFE; DTS-UHD lossless chunks, chunk 0x02, smoothing buffer, loudness/DRC (off by default), TS 103 584 rendering, presentation selection, MP4 `udts` config | DTS-UHD `compute_unmasked_levels` and `num_steps_band` are undefined in every published part; the XLL chunk layout inside DTS-UHD is assumed |
| `gap-airplay` | PGS burn-in and sidecar subtitles on the TV; keyframe-aligned segments (re-encode for very long GOPs); E-AC-3 dec3 channel fix; 10-bit/4:2:2 via software decode; PiP, snapshot and frame step while casting; "Playing on TV" card | No software H.264 High 10 decoder; Dolby Vision profile 5 burn-in not offered |
| `gap-fixes-2` | **AirPlay reads every container** through `MediaReader` (Matroska, MPEG-TS, MPEG-PS, AVI, FLV, Ogg, ASF, MP4); re-encoding works for every codec the engine decodes (it was H.264/HEVC only), MPEG-1/2 in TS included (size measured on the first keyframe). **Subtitles on the TV:** SRT, teletext and plain SSA/ASS go as WebVTT renditions (EXT-X-MEDIA, X-TIMESTAMP-MAP), the video passes through untouched and switching text subtitles swaps no stream; PGS, VobSub, DVB and SSA/ASS that needs its styling (positions, alignment off the bottom row, karaoke, transforms, drawings, fades, font/border changes, effects, per-event margins; decided once per track from its styles and every event, `NativeAssClassifier`) burn in with the phone's own renderers. **Long events:** `NativeSubtitleIndex` reads every SRT/SSA/ASS event once (a filtered pass over a local file that skips other tracks' payload; the Cues clusters of a Matroska link), so the phone after a seek and every TV segment show events however early they started. **Seekable from the start:** keyframes from each reader's own index (Matroska Cues, MP4 sample table, AVI `idx1`/OpenDML, ASF Simple Index, FLV keyframe metadata) or a scan (MPEG-TS: a header-only pass, random-access flags used and spot-checked, 4 GB at 15 Mbit/s in 1.8 s on the Mac); a local scan gets 6 s, otherwise (or for a link) the playlists are VOD at once on a nominal 6 s grid, each segment starting at the first keyframe of its step, with pictures at their own times so a seek never lands wrong. **Mid-stream format changes on the TV:** each configuration is a period with its own video and audio init segments; EXT-X-DISCONTINUITY and the next EXT-X-MAP sit at the same segment in every rendition; each period passes through or re-encodes on its own, burn-in variants with an encoder per period; a change the playlists didn't know (a late scan, or a link meeting it) holds the affected segments and the cast swaps to a refined stream generation at the same moment. The TS reader now announces a programme change to MPEG-1/2 video (it didn't). **Phone:** software decoder reinit and hardware/software path switches at a format change, ordered by output epochs so a second switch always waits for the first (selfcheck: four switches in under 0.5 s, every frame in order). Harness `selfcheck` covers all of it | Compile and harness only: no device or Apple TV test yet. A Matroska link without subtitle Cues gets no event index (events seen from 12 s before a segment, as before), and links are never scanned. On the nominal grid a passed-through segment whose 6 s hold no keyframe starts inside a GOP (only with GOPs over 6 s). WebVTT renditions drop SSA/ASS colours. Audio packets of a configuration a pass didn't expect are left out until the refined stream takes over. Transport stream times more than 13.25 h after the first wrap negative in the reader (and so the scan). The MPEG-PS reader finds no video track in the two PS test files (`mpeg1_mp2.mpg`, `mpeg2_mp2.vob`), so the PS scan is untested |
| `worktree-agent-ae8b7f82329845e6c` | MPEG-4 Part 2/Xvid, H.263/Sorenson, MJPEG, MP1/MP2 audio, LATM AAC, VOB/MPG reader with cell clock stitching and IFO palettes, VobSub, WMV1/WMV2/MP43, codec sniffing in AVI/ASF | MPEG-4 RVLC and 2–3 point GMC need sources; WMV2 transform/deblock written from memory of the reference |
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
  waits up to 4 s for the pass to reach the target. Files up to 24 MB are indexed at open (exact
  length). Constant-frame audio (CBR MP3, AC-3, DTS) and PCM seek by arithmetic.
- **Audio files** (`PcmFiles.swift`): WAV, RF64 / BW64 (ds64, files past 4 GB), Wave64, AIFF /
  AIFF-C, CAF (desc, kuki, pakt with priming and remainder); MP3 / AC-3 / DTS / ADTS in WAV are
  walked as raw streams.
- **3GP / 3G2** through `Mp4Demuxer`: `samr` / `sawb` → `A_AMR/NB` / `A_AMR/WB`, `sevc` / `sqcp` /
  `ssmv` / `secb` → `A_EVRC` / `A_QCELP` / `A_SMV` / `A_EVRC/B`, `s263` → `V_H263`; timed text
  as for MP4.

**Codec ids handed out before their decoders exist** (`CodecPlaceholders.swift`; the probe leaves
such a track out until a decoder registers the id): `A_AMR/NB`, `A_AMR/WB` (the `formats-audio`
branch's decoders), `A_EVRC`, `A_EVRC/B`, `A_QCELP`, `A_SMV`, `V_JPEG2000`, `V_QUICKTIME/AVdn`
(VC-3 / DNxHD from MXF, the id MOV's `AVdn` gets), `V_DV`, `V_VC1` (MXF), `V_UNCOMPRESSED`,
`V_UNCOMPRESSED/Y4M`, `V_VVC`, `A_MLP`, `A_MS/ACM/0006` (A-law), `A_PCM/INT/S8` (AIFF 8-bit).
`A_PCM/FLOAT/IEEE/BE` now decodes (AIFF-C / CAF big-endian float).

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
and ARM's documentation. They live in `ios/Classes/Native/Simd/` as C with NEON intrinsics, with a
plain C path for x86_64, and the podspec compiles them. Swift reaches them through the pod's
umbrella header, or through `-import-objc-header Simd/dovo_simd.h` in the harness. The decoders
call a kernel while `NativeSimd.enabled` is set. The Swift code they replace stays as the
reference, and `tool/native_codecs/run.sh simd [name]` checks every kernel against it on random
and edge input, which must match exactly, then prints the speed-up. Run of 2026-11-25 on an M2:
39 checks pass, 0 fail. Run of 2026-11-26 after the merge of `v1.2-wip` (step 6): 64 checks pass,
0 fail (kernel checks plus the whole-decoder audio and video checks below).

| Kernel | Speed-up over the Swift reference |
|---|---|
| VP9 inverse DCT/ADST, 8-bit: 4x4 / 8x8 / 16x16 / 32x32 | 26–31 ns / 65–76 ns / 232–252 ns / 1.0 µs per block (see note) |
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
| X8 intra IDCT and add | x8.41 |
| MPEG-4 Part 2 IDCT | x9.35 |
| MPEG-2 IDCT | x1.67 |
| MPEG-1/2 half-sample MC 16x16: copy / horizontal / both, put and average | x5.69 / x2.31 / x1.64, x2.54 / x1.56 / x1.66 |
| VC-1 overlap smoothing, vertical / horizontal edge | x1.06 / x1.79 |
| VC-1 bicubic / half-pel / chroma MC | x1.69 / x2.96 / x2.73 |
| MPEG-4 half-pel MC | x2.95 |
| DTS half DCT 32 / 64 | x2.28 / x2.22 |
| DTS synthesis (DCT + QMF) 32 / 64 bands | x4.85 / x4.60 |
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

Whole-decoder audio checks (same run as the kernel table): DTS-ES, DTS-HD MA 7.1 and TrueHD/Atmos test streams decode to
identical PCM with and without the kernels. DTS-ES went from 50.5 to 12.8 ms and DTS-HD MA 7.1
from 233.5 to 189.8 ms. Several `.dtshd` samples decode to 0 bytes in this harness mode on both
paths, so they don't exercise the kernels.

Kept off: the VC-1 in-loop deblock kernel (x0.37; the Swift exits early on most lines) and the
VC-1 put kernel. Both pass their checks. WMA's MDCT already runs on Accelerate's vDSP DCT-IV
(float), so it gets no kernel of its own.

**Next steps:**
1. Profile VP9 on the iPhone 17 Pro with `NativeSimd.enabled` on and off.
2. Remaining kernels: 16-bit-lane transforms for 8-bit VP9 content, WMV 8x4/4x8, WMV mspel MC
   and loop filter, MPEG-4 quarter-pel/bilinear MC, X8 deblock, DTS LFE interpolation.
3. Threading (assessed 2026-11-26, not started). VP9 already runs tile columns in parallel with a
   superblock-row pipeline on every core (`VpxParallel`), and MPEG-2 decodes slices in parallel.
   VC-1/WMV and MPEG-4 Part 2 decode macroblocks on one thread. Only the VC-1 post filter runs in
   parallel. The test media on this Mac hold no HD stream of these codecs, so a threading change
   could not be measured or checked on realistic input. Plan: frame threading inside the decoder
   (picture N's reconstruction on a worker while N + 1 parses, with row-progress waits before
   motion compensation reads a reference row). `NativeVideoDecoder` already lets a decoder hold
   pictures back and hand them over at `flush`, so the pipeline needs no change. After that,
   parallel VC-1 slices (one context per slice) and parallel MPEG-4 video packets.
## Blu-ray and DVD discs (2026-11-26, branch `bluray`)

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
come through the generated-table pipeline (`gen_real_video12_tables.py`, `gen_real_video34_tables.py`,
`gen_cook_tables.py`, `gen_atrac3_tables.py`, `gen_real_speech_tables.py`; credited on the
Licences screen). Harness- and oracle-checked on the FATE samples; not yet tried on the phone.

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

## Classic, pro and game video (2026-11-26, branch `formats-video`)

Our own decoders for the video formats of old PC and QuickTime files, professional and archival
masters, and games, with their audio where it lives in the same format. All are software decoders
behind `NativeVideoDecoders` (unchanged pipeline; one fallback line routes to `ClassicVideoCodecs`).

**Routing (`ClassicVideoCodecs.swift`).** One table maps every container's name for a codec to one
decoder: AVI and Matroska's VFW mode by BITMAPINFOHEADER compression code (the readers now keep the
whole header, palette and codec data, for these FourCCs), QuickTime by sample entry type (the MP4
reader hands the whole image description to these: depth, colour table or the default Mac
palettes, codec atoms), Matroska `V_QUICKTIME` / `V_FFV1`, MXF's `V_DV` and VC-3, and the ids of our
own readers (`V_DV`, `V_BINK`, `V_SMACKER`). A decoder reconstructs into the layout its format codes
(`DecodedFrame`: planar Y'CbCr at any subsampling and 8–16 bits with optional alpha, gray, planar
RGB, packed ARGB, 15-bit RGB); `DecodedFrameOutput` converts that for the display layer: Y'CbCr to
the pool's bi-planar 4:2:0 / 4:2:2 / 4:4:4 at 8 or 10 bits (4:1:1 and 4:1:0 chroma repeated up,
deeper samples shifted to 10 bits, gray with neutral chroma), RGB to 32-bit BGRA (alpha kept),
the stream's pixel aspect and field order passed on.

**Readers.** Raw DV (`.dv`, `.dif`; `DvReader`: frames plus their audio deshuffled from the audio
DIF blocks, 16-bit or 12-bit non-linear expanded), Bink (`.bik`, `.bk2`, also inside SMUS blocks;
`BinkReader`) and Smacker (`.smk`; `SmackerReader`, which applies the palette updates and packs
the palette with each frame). AVI palette-change chunks are no longer handed out as frames.

**Tables.** `tool/native_codecs/gen_classic_video_tables.py` writes `ClassicVideoTables.swift` from a
JSON of plain numbers kept outside the repo (DV code table, quantizer shifts and weights from
IEC 61834-2 / SMPTE 314M / 370M; VC-3 profile tables from SMPTE ST 2019-1; Bink, Sorenson Video 1
and Indeo 3 codebooks and code tables). Everything else (zigzags, DV audio shuffles, Smacker's
palette levels, FFV1's state transitions, Indeo 3's requantization, the Mac palettes) is computed.

**Checked against reference decodes (frame by frame on public test samples and on streams we
encoded for every profile):**

| Format | Result |
|---|---|
| FFV1 v0, v1, v3 (range coder default/custom tables, Golomb with run mode, slices, CRC, initial states; 8–16-bit Y'CbCr 4:2:0/4:2:2/4:4:4/4:1:0, alpha, gray, RGB 8–16 bits with and without alpha) | 34 streams identical |
| HuffYUV (4:2:2, RGB24, RGBA; left/plane/median) and the extended variant (4:2:0, 4:4:4 10-bit, 4:2:2+alpha with per-frame tables, 12-bit RGB, 16-bit gray) | all identical |
| Ut Video (8-bit 4:2:0/4:2:2/4:4:4/RGB/RGBA, none/left/gradient/median, interlaced) | 38 streams identical |
| MagicYUV (8/10/12-bit, Y'CbCr, gray, RGB(A), interlaced) | all identical |
| MS RLE, MS Video-1 (8-bit, 15-bit), QuickTime Animation (1–32 bit, gray), Graphics (SMC), Video (RPZA), Cinepak (colour, palette) | identical (see limits) |
| Indeo 3 | identical (AVI and MOV samples) |
| Smacker video and audio | identical |
| Bink video revisions f, i (incl. 'dee' and the audio test files) | identical; revision b identical for 111 of 150 frames |
| Bink audio (RDFT and DCT variants) | SNR 124–138 dB |
| DV25 NTSC 4:1:1, PAL 4:2:0 and 4:1:1, DVCPRO50, DVCPRO HD 1080i50/1080i60/720p | 73–76 dB (transform rounding only) |
| VC-3 / DNxHD 8 and 10 bit, 720p/1080p/1080i, DNxHR LB/SQ/HQ/444/444 RGB | 66–89 dB |

**Notes on the reference.** RPZA's two interpolated colours use 11/32 and 21/32 weights and
Cinepak's green term divides U by two toward zero, as the installed reference decoder does (its
newer source has changed both); DNxHR HQX uses the 1235 weight set (the newer, corrected choice),
so HQX streams written by the installed encoder measure 45–51 dB.

**Robustness.** `run.sh fuzz <file> [seed]` feeds truncated and corrupted packets; every reader of
a byte or bit stops at the end of its buffer.

**Not done yet:** Indeo 4 and 5, Sorenson Video 3, Bink 2 video (no public description and the
reference decoder has none either), old HuffYUV streams without codec data (they need built-in
tables), Ut Video 10-bit and packed streams (written, no sample), palette changes inside AVI and
QuickTime files, the last block of some Bink audio packets, Bink revision b references outside the
picture (the reference reads its own padding there). Speed: DV HD and 1080 VC-3 decode at
10–25 frames per second on one Mac core; the per-bit DV block reader and the float transforms
need the SIMD pass.
