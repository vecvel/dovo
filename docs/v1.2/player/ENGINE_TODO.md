# Native engine: to do

Open work for the iOS native engine, written down so nothing is dropped. Tick an item only once
it is done *and* verified (tested, not just compiled). Details of what each part does live in
[NATIVE_ENGINE.md](NATIVE_ENGINE.md).

Started 2026-11-25. Section 7 (app size and speed outside the player) added 2026-11-26.

## Status, 2026-11-26

On `v1.2-wip` and on the owner's phone (clean build, 63.6 MB): everything from the 2026-11-25
status, plus step 6 extras (secondary subtitles, Stats for Nerds), `formats-containers`,
`formats-real`, Blu-ray/DVD discs, both NEON rounds (`neon-kernels`, `neon-final`: every planned
kernel, MPEG-4 and VC-1 frame threading) and WMV3 in MKV/AVI. Verified 2026-11-26 against the
reference decoder: every DTS core and extension stream of the test suite and the TrueHD Atmos bed
decode bit-exact (details in NATIVE_ENGINE.md, "Known gaps").

### Branches not merged yet (paused; the owner picks which resumes)

| Branch | Done | Open |
|---|---|---|
| `formats-video` | Ported to Rust `dovo_core` (2026-11-29–12-01) and verified against oracles: Cinepak, MS Video-1/RLE, Apple classics (RLE, SMC, RPZA), DV (DV25/DV50/DVCPRO HD), Indeo 3, Indeo 4 (`IV41`, 100/100 exact), Indeo 5 (`IV50`, 133/133 exact), SVQ1, SVQ3 (`SVQ3`, 1308/1308 exact + odd-height + watermarked streams with mathematically accurate 2-px diagonal B-frame chroma averaging), DNxHD/HR (VC-3), CineForm (`CFHD`, SMPTE ST 2073: 28 synthetic clips bit-exact with the format owner's decoder across YUV 4:2:2 10-bit, RGB/RGBA 12-bit, Bayer, interlaced, two-frame groups; 6A), FFV1, HuffYUV/FFVHUFF, Ut Video, MagicYUV, Bink video & audio (portable FFT/DCT-III), Smacker video & audio, plus DV/Bink/Smacker readers; 0 warnings, wired into Swift routing | — |
| `robustness` (now `step3-robustness`, ready to merge 2026-11-26) | Done: v1.2-wip merged in; concealment finished and checked on damaged clips of every software video decoder (recovery at the next keyframe, no more garbage than the reference); the four triage finds (TrueHD decode, MP4 init, Ogg granule times, Matroska element walk) reproduced on the old baseline and kept as regressions; every later find fixed and kept in `tool/native_codecs/regress/` (MXF, Wave64, RealAudio seek, VP8 and VC-1 damaged sizes, MJPEG gigapixel frames, MP4 chunk runs, H.264/HEVC order-count widths, a chained-Ogg loop, CAF chunk sizes, IVF index times); damaged AVI and Ogg play on past the damage; corpus 851 files, 0 crash / hang / memory, 67 MB peak; nine fuzz rounds of up to 348 000 mutations (the last, on the final build, found nothing); ASan pass (one VC-1 read before an array, fixed); MPEG-2 field pictures, WMA Pro, WMA end frames, `dovi-p7.ts` last frame fixed; DTS in Matroska bit-exact | ~~Reader parity left in the corpus~~ (closed on `step3-readers`: 0 mismatches, 15 documented by design). VC-1, MS-MPEG-4 v3, VP9 4:4:0/12-bit and MJPEG fields belong to the video-decoder branch |
| `formats-audio` | Ported to Rust `dovo_core` (2026-11-29/30) and verified against oracles: AMR-NB & AMR-WB (3GPP fixed-point) + `.amr`/`.awb` reader, Monkey's Audio v3.80–3.99 (19/19 exact) + `.ape` reader, TTA1 (2/2 exact) + `.tta` reader, WavPack v4/v5 (32/32 exact across lossless/hybrid/float/5.1/7.1/MKV/DSD64) + `.wv` reader, Musepack SV7 & SV8 (10/10 verified at 73–88 dB SNR, gapless + `ST` seek table) + `.mpc` reader, DSD (DSF/DSDIFF/DST with portable two-stage Kaiser FIR decimation); 0 warnings, wired into Swift routing | AC-4, MPEG-H (section 1) |

### Blu-ray and DVD discs (branch `bluray`, merged 2026-11-26)

Unencrypted `.iso` images (UDF 2.50/2.60 with metadata partitions, UDF 1.02), BDMV folders, disc
roots, `index.bdmv`, DVD `VIDEO_TS`: main-title choice (duplicates, obfuscation), one seamless
reader over the playlist's clips with EP-map seeking, chapters to the Dart player, STN languages,
encrypted-disc refusal; harness `bdinfo` / `bdmake` and disc self-checks. Details in
NATIVE_ENGINE.md, "Blu-ray and DVD discs".

- [ ] Read a real Blu-ray backup and a real DVD image (folder and `.iso`) on the phone: title
      choice, continuity at clip joins, seeking, chapters, languages, the encrypted-disc message.
- [ ] "Other titles" in the player (the list is `BluRayDisc.titles`; `BluRayPlaylistReader(disc:playlist:)` opens one).
- [ ] Other angles (listed, not playable yet).
- [ ] TextST subtitles and sub-path streams (secondary audio, PiP, out-of-mux subtitles).
- [ ] DVD: chapters from the PGC programs, title choice from the title table, multi-angle cells.
- [ ] iOS folder picker (security-scoped bookmark) for disc folders outside the app's own folder.

### On v1.2-wip, still to do or verify

- [ ] Owner's device check: MKV audio, MOV after MKV, MKV links, picture adjustments on an MP4,
      the Photos month capsule, Licences.
- [x] Secondary subtitles; stats overlay replacing raw mpv properties on iOS (`step6-extras`,
      `stats-fix`, merged 2026-11-26).
- [ ] Dolby Vision on the single pipeline (verify on the phone first).
- [ ] Automated simulator tests; battery and frame-timing traces of the single pipeline.
- [ ] Apple TV test of every AirPlay change.
- [ ] WebVTT renditions keep SSA/ASS colours (WebVTT CSS classes).

### Step 2: decoder and output fixes (branch `step2-fixes`, 2026-11-26)

Each checked against the reference decoder; details and numbers in NATIVE_ENGINE.md, "Known gaps".

- [x] MPEG-4 Part 2 GMC with two and three warping points: the exact integer warp (bit-exact on
      12 synthetic warp streams; real encoder GMC streams at the IDCT level).
- [x] MPEG-4 RVLC (data-partitioned, reversible codes) decodes instead of being refused (forward
      reading; identical pictures to the plain-code twins).
- [x] MPEG-2 data partitioning: base partition verified at breakpoints 64+; breakpoints 1–3
      concealed instead of left undecoded.
- [x] WMV2 bit-exact on 15 of 16 samples (J-frames, ABT, mspel, edges, loop filter fixed).
- [x] Mono TrueHD bit-exact (a substream that codes no channels still carries its presentation).
- [x] Dolby Vision profile 5 subtitle burn-in on AirPlay: code and selfcheck.
- [ ] Apple TV check of the profile 5 burn-in (re-encoded `dvh1` with the source RPUs).
- [ ] `avi_wmv2_mp3_212577.AVI`: 4 of 120 pictures differ slightly (82.7 dB worst).
- [x] MPEG-4 Part 2 B-pictures differ from the reference (26–43 dB) on every B-picture stream
      tried, GMC or not; found during step 2, older than it. (Fixed in step 3.)
- [x] MPEG-4 Part 2 IDCT: the reference picks a transform per encoder, ours one IEEE 1180
      transform for all, hence the 61–71 dB drift over long GOPs. (Fixed in step 3.)

### Step 3: software video decoders against the reference (branch `step3-video`, 2026-11-26)

Checked over 466 video files with the harness (`videoyuv`, and `videoraw` for native layouts);
details and numbers in NATIVE_ENGINE.md, "Known gaps". 278 files bit-exact before, 377 after.

- [x] One MPEG-family IDCT (the reference's arm64 transform) for MPEG-1/2, MPEG-4 Part 2, H.263,
      Sorenson, MS-MPEG-4, WMV 7, RealVideo 1/2; the encoder's own IDCT for the family that has one.
- [x] MPEG-4 Part 2 B-pictures bit-exact (resync length, modb, direct mode, field predictors, MPEG
      quantisation, encoder quirks from user data / FourCC).
- [x] MS-MPEG-4 v1 and v2 decoders; v3 scans; every MS-MPEG-4 FourCC.
- [x] Packed B-frames: the reference's 15 pictures exactly (plus the last packed B it drops).
- [x] MJPEG field order (AVI `MJPG` bottom first) and Avid height.
- [x] VP9 profiles 1–3 (4:2:2, 4:4:0, 4:4:4, 10/12-bit) and Theora 4:2:2/4:4:4: verified
      bit-exact in the output layout, no change needed.
- [x] MPEG-4 VOL from AVI/ASF extra data (MP4S, M4S2, FMP4, MP4V).
- [x] MPEG-4 interlaced B-pictures: bit-exact (the 39.5 dB was the reference's frame threading;
      checked single threaded since). (`step3-video-2`)
- [x] DivX 5/6 quarter-sample streams: every picture matches (277 and 279 of 280; the rest is the
      reference's own order at the ends). (`step3-video-2`)
- [x] MPEG-4 "resize" streams: 150/150 each (four-vector blocks held inside the display picture).
- [x] VC-1 / WMV3 / WVC1 / WMVA: every sample bit-exact (nokia_n90 and rtvc1: the reference's
      own guard and range mapping, see NATIVE_ENGINE.md); `V_VC1` in TS/MP4/MXF decodes.
- [x] VP3.1 in AVI / QuickTime: bit-exact on all five samples. VP3.0 (`VP30`) has no decoder (no
      description of its frames; the reference misreads them too).
- [x] H.263+ (PLUSPTYPE modes D, F, I, J, K, S, T, custom formats) and Intel H.263 (`I263`):
      bit-exact on every sample and 16 synthetic streams.
- [x] Found on the way and fixed: MPEG-4 fixed-length escape dequantisation (smov0004/000012),
      the 5.00 build 413 encoder's GMC (01.avi).
- [x] Reader lane (`step3-readers`): the ASF reader reads the cut last packet of `vc1.cmplx.wmv`
      (247/247), `T263_atomic.avi`'s zero-typed chunks give its 269 video packets, MOV `cmov`
      headers are inflated, MXF takes the VOL from the descriptor's private tag (`C0023S01.mxf`
      95/95 exact).
- [x] Raw `.vc1` / `.rcv` (v1 and v2) / `.h263` readers and VP8 in Ogg (`step3-readers`): the six
      FATE `.vc1` streams and both `.rcv` bit-exact, `messenger.h263` 96/96, VP8 + Vorbis Ogg exact.

### Step 3: reader parity and raw-stream readers (branch `step3-readers`, 2026-11-27)

Details and numbers in NATIVE_ENGINE.md, "Reader parity and raw-stream readers".

- [x] Corpus reader parity: 30 mismatches → 0 (614 ok, 15 documented by design, 6 encrypted /
      DRM, 0 crash / hang / memory); `corpus.py` marks the documented ones `intended`.
- [x] MP4 edit lists (cut, skip, repeat; decode-only packets in the player), raw H.264 / HEVC access
      units (data partitioning, MVC, other layers, PAFF pairs), raw MPEG-2 field pairs, FLV
      multitrack, IEC 61937 in WAV, E-AC-3 with an AC-3 core, DVD still frames, TS short audio and
      programme changes, chained Ogg links, MXF field pairs and dynamic tags, AVI and ASF cut ends,
      QuickTime `cmov`, sample-size-1 sound, ALAC in `wave`, `msVo`, PIFF audio, MLP decoding,
      free-format MPEG audio.
- [x] New readers: raw `.vc1`, `.rcv` (v1 / v2), `.h263`; VP8 in Ogg fixed; routed in the app.
- [x] Fuzzing of the new readers (18 seeds) and an address-sanitizer round; regress, selfcheck,
      SIMD, DTS / TrueHD bit-exact list unchanged.

### Step 3: our own Opus decoder (branch `step3-opus`, 2026-11-26)

Details and numbers in NATIVE_ENGINE.md, "Known gaps".

- [x] Range decoder, SILK (bit-exact, resampler included), CELT and hybrid (reference float output
      within rounding), redundant frames, mode-switch cross-fades, concealment, packet framing.
- [x] Every mapping family (0, 1, 255, 2, 3) through `OpusMultistreamDecoder` over our decoder;
      AudioToolbox's Opus path removed.
- [x] RFC 8251 test vectors: all 12 pass in stereo and mono, final ranges equal, 136–163 dB or
      identical against the reference decoder; 41 Opus files identical or 136–178 dB.
- [x] Corpus compares Opus with the reference decoder's float output (`corpus.py`, exact list).
- [x] Fuzzing (96 000 mutations, 16 Opus seeds) and an address-sanitizer round: no finds.
- [x] Readers (`step3-readers`): Opus in MPEG-TS (channel configuration descriptor, access-unit
      control headers; 512/512 packets, 138–145 dB), Matroska Opus without CodecDelay (pre-skip
      from the first block), chained Ogg links after the first (their pre-skip cut at the link).

## 1. AC-4 and MPEG-H 3D Audio: close every gap

Both standards are very large. The `formats-audio` branch builds what the published specs define
and lists the parts it could not cover. When it reports:

- [ ] Copy its list of missing AC-4 and MPEG-H parts into this section, one line per item.
- [ ] Resolve each item properly: find the defining spec text (ETSI TS 103 190 for AC-4,
      ISO/IEC 23008-3 for MPEG-H), implement it, and add a test stream for it.
- [ ] Cover every AC-4 presentation type we meet: channel-based, object-based (A-JOC) and
      immersive, rendered to the device's speaker layout and to stereo/headphones.
- [ ] Cover MPEG-H channel, object and HOA content, including the user interaction data
      (dialogue level, presets), rendered to the device's layout.
- [ ] Test against conformance streams wherever they are freely available; otherwise use real
      broadcast recordings (TS) and compare levels, channel mapping and sync with a reference
      player.
- [ ] Never ship a silent track. Anything still unsupported must say so in the track list
      instead of playing nothing.

## 2. Integration round: merge the seven branches

Seven branches are being written at the same time, all from `v1.2-wip`. They all touch the
shared lists (the container enum in `MediaReader`, the `NativeVideoDecoders` registry,
`VfwVideoDecoders`, the codec routing in `NativeFormats`, the subtitle kinds, the Dart extension
lists, `run.sh`, the podspec and the Licences screen), so they get merged in one careful round,
not one at a time as they land.

| Branch | Work |
|---|---|
| `gap-fixes-2` | AirPlay subtitle burn-in for every subtitle kind and container; software-path reinit on a mid-stream format change |
| `robustness` | Corpus runner, fuzzer, and fixes for broken, truncated and odd files |
| `neon-kernels` | Own NEON kernels and frame/tile/row threading for VP9, VC-1, MPEG-2/4, H.263 and the audio filter banks |
| `formats-real` | RealMedia: RV10–RV40, Cook, RealAudio 14.4/28.8, Sipro, ATRAC3 |
| `formats-audio` | AMR-NB/WB, APE, WavPack, TTA, Musepack, DSD, AC-4, MPEG-H |
| `formats-video` | DV, Cinepak, Indeo 3/4/5, MS Video-1/RLE, QuickTime RLE/SMC/RPZA, SVQ1/3, DNxHD/HR, FFV1, HuffYUV, Ut Video, Bink, Smacker |
| `formats-containers` | 3GP, MXF, WTV/DVR-MS, raw streams, all subtitle formats and sidecars, plus the app's pickers, library scan and "Open in" |

Merge order. Each step builds on the one before:

1. [ ] `robustness`: parser fixes first, so every later reader inherits the checks (finished on
   `step3-robustness`, v1.2-wip already merged in; waiting for the coordinator's merge).
2. [x] `gap-fixes-2`: pipeline and AirPlay changes (merged 2026-11-25).
3. [x] `neon-kernels`: inner loops of the existing decoders (merged 2026-11-26, with `neon-final`).
4. [x] `formats-containers`: new readers and codec IDs (merged 2026-11-26).
5. [ ] `formats-audio` (paused), then `formats-video` (paused); [x] `formats-real` (merged
   2026-11-26).

Rules for every conflict:

- [ ] Shared lists are unions: keep every entry from both sides, exactly once. A duplicate key in
      a Swift dictionary literal crashes at runtime, so check the registry and routing tables
      after each merge.
- [ ] Reconnect placeholders. For example, the AMR codec IDs registered by `formats-containers`
      must point at the real decoders from `formats-audio`.
- [ ] One Licences entry for the reference tables. Extend its wording; never add a second line.
- [ ] After each merge: the harness builds, the whole-plugin iOS typecheck passes, analyze is
      clean, the affected Dart tests pass, the DTS/TrueHD bit-exact checks still match, and the
      third-party-name grep finds nothing.
- [x] Run the robustness corpus and fuzzer again over the merged result, so the new readers and
      decoders get the same treatment as the old ones (2026-11-26, `step3-robustness` with
      v1.2-wip merged in: every find in the newer readers and decoders fixed). Rerun after
      `formats-audio` and `formats-video`.
- [ ] Push `v1.2-wip`. Merge into `main` only after the test pass (section 3).

### Paused format branches (2026-11-25)

Paused to free the Mac. Each is pushed as a work-in-progress commit and has **not been compiled
yet**. Resume each one by building the harness first, then continuing the list below.

- [ ] `formats-audio`: AMR-NB/WB, Monkey's Audio, TTA1, DSD (DSF/DFF with DST and two-stage Kaiser
      FIR decimation), WavPack v4/v5 (`.wv` + MKV + DSD64) and Musepack SV7/SV8 (`.mpc`) are built
      and verified in Rust `dovo_core` (2026-11-30); AC-4 and MPEG-H remain open (section 1).
- [x] `formats-real`: RealMedia reader and every decoder (RV10–RV40, Cook, ATRAC3, Sipro,
      RealAudio 14.4/28.8), RealAudio in Matroska; merged 2026-11-26.
- [x] `formats-video`: Cinepak, MS Video-1/RLE, the Apple classics, DV, Indeo 3, Indeo 4/5 (`IV41`/`IV50`),
      SVQ1, SVQ3, DNxHD/HR, CineForm (`CFHD`, SMPTE ST 2073), FFV1, HuffYUV, Ut Video, MagicYUV, Bink
      and Smacker are built and verified in Rust `dovo_core` (2026-11-30/12-01), closing all
      `formats-video` decoders.
- [x] `formats-containers`: everything in the brief written and harness-checked against
      the reference prober (see NATIVE_ENGINE.md, "Containers, raw streams and subtitle files"). DVR-MS has
      no sample yet; the device pass is still to do.

## 3. Test pass (one pass, after the merge)

- [x] DTS core, DTS-HD MA and TrueHD bit-exact regressions (2026-11-26 on `step3-robustness`:
      identical to the pre-merge build; DTS:X differs by design, `xll_51_24_48_none` has no core
      for the raw `dtspcm` path and is bit-exact through Matroska in the corpus).
- [ ] Every decoder against the oracle on the test media in
      `~/Desktop/vecvel/dovo-test-media` (bit-exact where integer-defined, PSNR/SNR otherwise).
- [x] Every reader against ffprobe: track detection, packet counts and timestamps (2026-11-27 on
      `step3-readers`: the 851-file corpus has no mismatch left; 15 differences are ours by design,
      each documented in NATIVE_ENGINE.md and marked `intended` by `corpus.py`).
- [x] Robustness corpus: no crash, hang or memory blow-up (2026-11-26: 851 files, 67 MB peak);
      the fuzz budget finds nothing new (the ninth round, 348 000 mutations over readers and
      decoders on the final build, found nothing); rerun after every merged reader or decoder
      branch.
- [ ] Speed against mpv on the iPhone with the same files: CPU, dropped frames and battery, for
      a 4K high-bitrate VP9 file, a 1080i VC-1 file and a high-bitrate MPEG-4 ASP file. Wherever
      mpv is still faster, tune the kernels or threading and measure again.
- [x] Real-time speed and memory of every reader and decoder on the iPhone (2026-12-03,
      `scripts/engine_bench/run.sh`, iPhone 17 Pro, iOS 27.2.1): 208 files, two per video codec,
      audio codec and container; 131 through the engine's own decoders. Every file decodes at
      least 1.5x faster than real time (slowest: DNxHD 1080 4.2x, VC-1 1080i 5.8x, VP8 1080p
      6.4x, DVCPRO HD 8.2x after the parallel DV rewrite, which was 1.5x); the engine adds 1-7 MB
      to the app's ~230 MB; heat stays nominal. Rerun after every decoder change.
- [x] Lossless audio is bit-exact through the player's float path (2026-12-03,
      `decoders/audio/float_exact.rs`): 84 files of TrueHD/MLP, DTS-HD MA, WavPack (to 32-bit), APE,
      TTA and WMA Lossless give float output equal to their integer output. Neutral settings skip
      the audio processor; the player asks iOS for the file's own sample rate. Not bit-exact by
      nature: the built-in speaker and the Lightning/USB-C adapter (fixed 48 kHz), spatial audio,
      EQ/boost/levelling/delay and volume under 100 %.
- [ ] Simulator check (iPhone 17 Pro only), then install on the phone with `devicectl`.
- [ ] AirPlay on the owner's Apple TV: every container and every subtitle kind, burned in.
- [ ] Play the owner's own library and log every file that fails.

## 3B. Links, Share on Wi-Fi and downloads for every media kind (owner 2026-11-27)

What already works for video reaches photos and documents too, and audio when its slice (S10) is
built.

- [x] **Open any link**: a link to an image, a video or a document (PDF, Office, text, e-book,
      archive) opens in Dovo's own viewer for that kind, from Open link, the share sheet, the
      clipboard and `dovo://` links; the format is told by the content (not only the extension),
      and each viewer streams or downloads the file as it needs. One resolver
      (`dovo_features/links.dart`): stream schemes and HLS/DASH manifests are video unprobed; an
      http(s) link is asked for its first 4 KB (Range, redirects followed) and the Content-Type
      decides, then the magic bytes, then the served name's extension. Videos and streams keep the
      player path; photos and documents are fetched into the link cache (progress, Cancel) and open
      in the photo viewer or the document viewer with Save to Dovo; web pages, unknown types and
      errors say why. The iOS Share Extension opens a shared web link through
      `dovo://open?url=…`. Open (Android lane): a link shared as text (`ACTION_SEND` with
      `EXTRA_TEXT`) is still saved as a text file; route a single http(s) URL to the link path.
- [x] **Share on Wi-Fi** serves photos (single and albums, with full-size and preview images) and
      documents (PDF and the formats the browser can show; the rest offered as a download) next to
      videos, from the same viewers' Share on Wi-Fi. (SHR-09: the photo viewer's ⋯ menu, the
      document viewer's file menu; previews from ImageIO, AVFoundation and CoreGraphics; HEIC, RAW
      and TIFF also as a large JPEG for browsers.)
- [x] **Share a selection**: Share on Wi-Fi from the Home's multi-select bar shares everything
      selected at once (videos, photos and documents mixed, from any tab or folder): one link and
      one Nearby entry for the whole set, the browser page and the other Dovo show it as a list or
      grid to open one by one or play in order, and **Download all** saves the set (one file at a
      time with resume, or a single archive in the browser). (The archive: a stored zip with zip64
      records, streamed with byte ranges; CRC-32 in `kernels/base/dovo_crc32.c`.)
- [x] **Nearby on Wi-Fi** lists and opens shared photos and documents from another Dovo on the
      network, in their viewers.
- [x] **Download while sharing**: the other device (a Dovo or a browser) can save the shared
      video, photo or document, with progress, resume after a drop, and the original file and name.
      (Dovo: `RangeDownloader` in dovo_downloads, Range with If-Range on the server's ETag, into the
      library as an import from "Nearby on Wi-Fi"; browsers resume with the same validators.)
- [ ] **Audio (with S10)**: audio links open in the audio player; Share on Wi-Fi, Nearby on Wi-Fi
      and downloads cover audio the same way.

## 3C. One engine for every platform (owner 2026-11-27)

The engine is its own package, `packages/dovo_engine` (Swift package and module
`DovoEngine`), with no Flutter in it. Flutter reaches it through one package, `dovo_playback`: one player for audio
and video (owner 2026-11-27), with thin platform folders. The target, reached step by step:

```
packages/dovo_engine/
  core/      portable Rust: containers, codecs, subtitles, packaging (memory-safe parsing of
             untrusted files), with a C interface every platform calls; parts base, av, image,
             ffi (section 3D)
  kernels/   C with NEON/SSE intrinsics: the hottest SIMD loops, called from the Rust core
             (cargo for every target; an xcframework for Apple, cargo-ndk for Android)
  apple/     Swift: VideoToolbox, audio output, Metal views, Network.framework, AirPlay
  android/   Kotlin + JNI: MediaCodec, AAudio, Surface views, NSD
  windows/   C++: Media Foundation, D3D11            (later)
  linux/     C++: VA-API, PipeWire                     (later)
  tool/      one harness running the same checks on the core everywhere
packages/dovo_playback/        Dovo's player, audio and video (Flutter)
  lib/       the PlaybackEngine API, routing, the engines; lib/src/platform: Pigeon, views
  pigeons/   the one message contract every platform implements
  ios/       thin Swift bridge to apple/
  android/   thin Kotlin bridge to android/   (Android lane)
packages/dovo_features/      the screens: video player, audio player, mini player
```

Audio (S10) lands in `dovo_playback` too: a queue, gapless playback, background playback and the
lock-screen controls, on the same engine and the same audio session as video.

- [x] The engine leaves the plugin: `dovo_engine` with `kernels/` (the C SIMD kernels) and
      `apple/` (the Swift engine, by domain), its own Swift package.
- [x] The player lives in the engine (`apple/Player`: `NativePlayer`, the AirPlay cast, and plain
      values for open, state, tracks, media info, chapters and can-play, a video-surface protocol);
      the iOS bridge only converts its Pigeon messages to them, so the engine builds with no Flutter.
- [x] One Flutter player package, `dovo_playback` (was `dovo_engine`, then `dovo_playback` plus the
      separate iOS plugin): the Dart API and engines, the Pigeon contract and the iOS bridge.
- [x] **Core in Rust (owner 2026-11-27)**: set up the crate (`core/`, a C interface, an Apple
      xcframework and an Android build, the harness calling it), then move the Swift core one
      area at a time, each bit-exact against the Swift it replaces (harness, corpus, fuzz):
      container readers first, then the audio decoders, then the video decoders (their hot loops
      stay the C kernels); Apple then calls the same Rust core. About two weeks of agent work.
      - [x] Crate `core/` (`dovo_core`, C interface `core/include/dovo_core.h`), kernels built in with
            `cc`; `core/build-apple.sh` → `Frameworks/DovoCore.xcframework` (iOS, simulator, macOS),
            linked by `Package.swift` (built by `scripts/build_phone.sh` and the release lanes with
            `--if-stale`); `core/build-android.sh` (arm64-v8a, armeabi-v7a).
      - [x] Harness on the core: `readdump` + `parity.py` (Swift baseline of 1 512 files in
            `~/Desktop/vecvel/dovo-parity/baseline`), regress, fuzz and selfcheck through the core.
      - [x] FLV reader in Rust, exact on 8/8 files; `FlvDemuxer.swift` removed.
      - [x] Matroska, Ogg, RealMedia readers in Rust (exact on 337/337 Matroska, 57/57 Ogg, 17/17
            RealMedia; 87 000 fuzz mutations over Lane A + FLV seeds: 0 finds); `MkvDemuxer.swift`,
            `OggDemuxer.swift`, `RealMediaDemuxer.swift` removed.
      - [x] MPEG-TS, MPEG-PS, Blu-ray / DVD & UDF disc readers in Rust (29/32 TS/PS parity
            identical, 3 TS EOF dictionary flush-order only; Blu-ray/DVD/UDF `selfcheck` exact;
            27 000 fuzz mutations over 9 TS/PS seeds: 0 finds); `MpegTsDemuxer.swift`,
            `MpegPsDemuxer.swift`, `LatmFraming.swift`, `TeletextSubtitleDecoder.swift`,
            `Containers/Disc/*` removed.
      - [x] AVI, ASF and WTV readers in Rust (216/216 AVI/ASF/WTV parity identical; 30 000 fuzz
            mutations over 10 AVI/ASF/WMA/WMV/WTV seeds: 0 finds after ASF payload-slice fix);
            `AviDemuxer.swift`, `AsfDemuxer.swift`, `WtvDemuxer.swift`, `DirectShowFormats.swift`
            removed.
      - [x] MP4, elementary streams, MXF readers in Rust (`Mp4Demuxer.swift`, `MxfDemuxer.swift`,
            `ElementaryStreamReader.swift` removed).
      - [x] Audio decoders (PCM/G.711, MPEG L1/L2, RealAudio Cook/ATRAC3/14.4/28.8/Sipro, Vorbis,
            WMA 7/8/Pro/Lossless/Voice, Opus, TrueHD/MLP, DTS Core/XCH/XXCH/XBR/X96/XLL/UHD) and
            software video decoders (MPEG-1/2, Theora/VP3, MPEG-4 Part 2/H.263/FLV1, MJPEG,
            RealVideo 1.0–4.0, VP8, VP9 profiles 0–3, WMV 7/8 & MS-MPEG-4 v1–v3, VC-1/WMV3/X8) in
            Rust with C FFI (`DovoVideoDecoder`) and `CoreVideoDecoder.swift`; all 12 replaced Swift
            decoder folders removed. Verified 2026-11-29: `cargo clippy -- -D warnings` 0 warnings,
            46/46 unit tests, `selfcheck` passed, `regress.sh` 19/19 passed, full 1 512-file
            `corpus.py` sweep 0 crashes / 0 hangs / 60 MB peak (226/226 VP9, 28/28 VP8, 8/8 VC-1,
            15/15 WMV2, 3/3 TrueHD, 35/35 Opus, 21/21 Vorbis, 2/2 VP3, plus SA10143, ilaced_twomv,
            480i30 WVC1, glitch-ffvc1, and vc1.cmplx bit-exact).
      - [x] Additional audio & video decoders in Rust `dovo_core` (2026-11-29–12-01): AMR-NB/WB,
            Monkey's Audio v3.80–3.99, TTA1, DSD/DST, WavPack v4/v5 (`.wv` + MKV + DSD64, 32/32
            bit-exact), Musepack SV7/SV8 (`.mpc`, 10/10 at 73–88 dB SNR), Cinepak, MS Video-1/RLE,
            Apple RLE/SMC/RPZA, DV, Indeo 3, Indeo 4/5 (`IV41` 100/100 & `IV50` 133/133 exact),
            SVQ1, SVQ3 (`SVQ3` 1308/1308 exact + odd-height/watermark), DNxHD/HR (VC-3), CineForm
            (`CFHD`, 28 clips bit-exact with the owner's decoder), FFV1, HuffYUV/FFVHUFF, Ut Video,
            MagicYUV, Bink, Smacker; 163/163 workspace tests passing, 0 warnings in new decoders, rebuilt into
            `DovoCore.xcframework` and wired into Swift. Remaining open decoders: AC-4, MPEG-H.
- [ ] `dovo_engine/android/` (Kotlin + JNI) over the core and `dovo_playback/android/`, the
      Kotlin side of the same Pigeon contract; the Android libmpv fallback leaves format by format
      (Android lane).
- [ ] Windows and Linux layers when those apps are planned.
- [ ] **Direct editing of every format the engine plays (owner 2026-11-27), after the Rust core, in
      one piece (no interim windowed conversion)**: the editor's preview, timeline and export read
      through the engine (its readers and decoders, frame-accurate seeks in long files, its own
      writer for export) instead of AVFoundation. Every container and codec the engine reads and
      decodes edits directly, not only the popular ones: MKV, WebM, AVI, MPEG-TS/M2TS, FLV, Ogg,
      ASF/WMV, MP4/MOV, MXF, RealMedia, WTV, disc titles and elementary streams, with H.264, HEVC,
      VP8/VP9, AV1, MPEG-1/2/4, VC-1/WMV, Theora, RealVideo, MJPEG, ProRes and the rest, including
      editing-app and broadcast exports (ProRes MOV, XDCAM/XAVC/AVC-Intra MXF). The engine's
      decoders for the editing exports it lacks (DNxHD/DNxHR, CineForm) join §8, so Avid, Resolve
      and Premiere exports edit directly too. Cut-only exports copy the picture; edits re-encode as today. Anything the
      engine can't decode keeps the MP4 conversion (lossless for H.264/HEVC, re-encoded otherwise).
      Until then the editor converts MKV/WebM/AVI/TS/FLV to MP4 first, as it does now.

## 3D. Core layout and the image engine (owner 2026-12-03)

The whole package is the media engine, so its parts are named by the kind of media they handle,
not "media". Audio and video stay together because they share containers (one MKV holds video,
audio and subtitles under one clock); still pictures get their own part. What both use lives in
`base`. The parts are separate crates of one workspace that build into **one** library, so the
xcframework, the Android `.so` and the app size don't change, and a change in one part doesn't
rebuild the others.

Every operation is named by what it does, never by a tool or screen. The photo tools, the photo
editor (S8) and the video editor's looks are Flutter code that chains these operations; Flutter
calls the library directly through `dart:ffi` (one binding for iOS and Android, no Swift or Kotlin
hop). Rust does everything portable; the OS does only what it does better: HEIC (hardware
encode/decode), finding the subject for background removal (Vision on iOS, ML Kit on Android,
no model in the app), text shaping, and GPU work only where a measured block can't keep up.

**Rule for the photo editor (owner 2026-12-06).** Every pixel operation the photo editor (S8)
adds goes into `core/image` as a recipe step, written once in Rust, never in `dovo_photo` or in
Swift/Kotlin: tone, white balance, HSL, curves, grain, vignette, sharpen and other filters,
masks (brush, gradient, luminance, subject), layers, text and stickers. `dovo_photo` only builds
`ImageChain`s and draws the panels. The quick tools, the photo editor's preview and export,
Android, and the video editor's looks (`dovo_video`) then share each operation and its tests. A
GPU path is added only for a step measured too slow for live preview, and must match the Rust
step's output.

```
packages/dovo_engine/
├── kernels/                         C + NEON/SSE, built into the one library
│   ├── base/                        dovo_simd.h, dovo_crc32.c/.h                  (moved)
│   ├── av/                          idct, mpeg2_mc, m4v_mc, vc1_*, wmv, vp9_*,
│   │                                audio_dts, audio_truehd                       (moved)
│   ├── image/                       dovo_simd_jpeg: JPEG DCTs, quantise, colour
│   │                                convert, upsampling; dovo_simd_jpeg_reduced:
│   │                                the half-size inverse DCT. Measured, and
│   │                                no kernel because Rust already wins: PNG
│   │                                filters, resize, warps, colour transforms
│   ├── draw/                        dovo_simd_compose: source-over (built 2026-12-05,
│   │                                moved from image/ 2026-12-06); dovo_simd_canvas:
│   │                                the canvas's solid fills and 8-bit conversion
│   └── swiftpm/module.modulemap
│
├── core/                            Rust workspace: members base, av, draw, image, ffi
│   ├── include/dovo_core.h          the one C interface
│   ├── build-apple.sh               → Frameworks/DovoCore.xcframework   (unchanged)
│   ├── build-android.sh             → target/android/<abi>/libdovo_core.a (unchanged)
│   │
│   ├── base/                        shared by av and image; depends on nothing
│   │   └── src/
│   │       ├── io.rs                file + link sources                ← src/io.rs
│   │       ├── bits.rs              MSB/LSB readers, VLC tables        ← decoders/audio/bits.rs
│   │       │                        bit writers                        NEW (encoders)
│   │       ├── compress/            inflate.rs                         ← codec/inflate.rs
│   │       │                        deflate                            NEW (PNG, zip)
│   │       │                        (CRC-32 is C: kernels/base/dovo_crc32.c)
│   │       ├── faults.rs            catches and counts faults, for the ffi guard
│   │       │                        and av's background scans          ← src/ffi.rs
│   │       ├── threads.rs           cores, parallel jobs               ← vpx/parallel.rs
│   │       ├── pixels/              one picture type: planes, layouts, YUV↔RGB,
│   │       │                        depths, alpha, tiles               ← classic/frame.rs + NEW (part 1)
│   │       └── samples/             speakers.rs: channel layouts       ← audio/speakers.rs
│   │                                PCM buffers                        NEW (audio/pcm.rs is a decoder
│   │                                                                   and stays in av)
│   │
│   ├── av/                          audio + video + subtitles (time-based media)
│   │   └── src/
│   │       ├── types.rs             Track, Packet, Reader, Container   ← src/media.rs
│   │       ├── kernels.rs           calls into ../kernels/av           ← src/kernels.rs
│   │       ├── containers/          matroska, mp4, mpeg_ts, mpeg_ps, avi, asf, flv, ogg,
│   │       │                        real_media, mxf, wtv, dv, bink, smacker, musepack,
│   │       │                        wavpack, disc/, elementary/                   (moved)
│   │       ├── codec/               bitstream helpers: nal, aac, latm, truehd, m4v,
│   │       │                        riff, directshow, sniff, lzo, …               (moved)
│   │       ├── decoders/
│   │       │   ├── audio/           amr, ape, dts, musepack, opus, real, vorbis, wavpack,
│   │       │   │                    wma, truehd, tta, dsd, mpeg, mdct, …          (moved)
│   │       │   └── video/           vpx, vc1, wmv, mpeg2, mpeg4, theora, real, svq3,
│   │       │                        indeo45, intrax8, cineform, classic, mjpeg    (moved)
│   │       │                        av1/   NEW later (replaces dav1d; AVIF uses it)
│   │       ├── subtitles/           NEW (from Swift): text/ (srt, ass, ttml, webvtt),
│   │       │                        picture/ (pgs, dvb, vobsub), teletext ← codec/teletext.rs
│   │       └── packaging/           NEW (from Swift): fmp4 writer, hls, rewrap
│   │
│   ├── image/                       still pictures; depends on base (+ av for VP8/AV1)
│   │   └── src/                     (as built in part 1, 2026-12-05)
│   │       ├── raster.rs            packed planes, rows on all cores, the 8-bit RGBA view
│   │       ├── kernels.rs           safe calls into ../kernels/image
│   │       ├── formats/             mod.rs: Decoded, Band, Flow, read() by format
│   │       │   ├── jpeg/            parse, huffman, arith, decode (progressive; 1/2, 1/4,
│   │       │   │                    1/8 size), idct (+ reduced), colour, fdct, trellis,
│   │       │   │                    tables, write (Encoder: rows in, recorded symbols)
│   │       │   ├── png/             read (APNG), write (Encoder, AnimationWriter), filter
│   │       │   ├── webp/            lossy (VP8 from av), lossless, alpha, animation
│   │       │   ├── gif/             read (frames), write (Writer, quantised frames)
│   │       │   ├── tiff/            decode, lzw, write (Encoder: strips on all cores)
│   │       │   ├── bmp.rs ico.rs    (read and write; icons at several sizes)
│   │       │   ├── fax.rs           CCITT T.4/T.6 for TIFF and OS/2 BMP
│   │       │   ├── avif/ jxl/ tga psd svg                                 later
│   │       │   └── detect.rs        the format from its bytes
│   │       ├── metadata/            exif, xmp, icc, orientation, keep/strip
│   │       ├── color/               spaces, profile (ICC), transform, transfer, lut
│   │       │                        (.cube), quantize (palettes, dithering);
│   │       │                        tone, curves, hsl, white balance: part 2
│   │       ├── geometry/            resize (Resizer, windows), orient (turns, flips,
│   │       │                        crop), warp (perspective, any angle, regions), split
│   │       ├── filters/             blur, sharpen, convolve, noise, grain, edges: part 2
│   │       ├── raster.rs (masks)    shape masks and the draw conformance tests; shapes,
│   │       │                        blend modes and shadows are draw's (below)
│   │       └── pipeline/            mod (Op, Pipeline, Sink, previews), store (tiles in
│   │                                memory or a scratch file)
│   │                                (no animation/: frames are read and written by
│   │                                their formats)
│   │
│   ├── ffi/                         the only crate built as the library
│   │   └── src/
│   │       ├── lib.rs               guard: a trap ends one job, not the app ← src/ffi.rs
│   │       ├── av.rs                readers, decoders, subtitles, packaging ← src/ffi.rs
│   │       └── image.rs             dovo_img_*: sources (open, describe), jobs (limits,
│   │                                    scratch, progress, cancel), preview, frames, run a
│   │                                    recipe into a file or memory, the platform table
│   │
│   ├── draw/                        the one 2D vector engine (2026-12-06): path, stroke
│   │                                (caps, joins, dashes, hairlines), raster (exact-area
│   │                                coverage in bands), canvas (clips, soft masks,
│   │                                groups), paint (solid, gradients, image, Shader),
│   │                                blend (16 modes), blur, picture (the photo
│   │                                engine's compositing and shadows); depends on base
│   │
│   ├── image/src/recipe/            the recipe: one binary description of a whole job
│   │                                (mod.rs the format and reader, run.rs the runner)
│   │
│   └── fuzz/fuzz_targets/           av_*.rs (today's), image_*.rs (every format, ops,
│                                    pipeline, icc, animation, recipe), compress_*.rs,
│                                    draw_path.rs, draw_canvas.rs, kernel_jpeg.rs,
│                                    kernel_compose.rs, kernel_canvas.rs
│
├── apple/Image/ImagePlatform.swift  the platform table on iOS: HEIC read and write through
│                                    ImageIO, Vision subject mattes, Core Text outlines,
│                                    the CGImage bridge
├── apple/Bench/ImageBench.swift     the image benchmark (scripts/engine_bench/run.sh --image)
└── android/Image/                   the same on Android (Android lane)

packages/dovo_render/lib/
├── image.dart                       the pure API: ImageChain (recipes), ImageEngine,
│                                    ImageTask (progress, cancel), ImageFileInfo
├── src/bridge/image/                FfiImageEngine: dart:ffi on the core, work on a
│                                    background isolate
└── src/fake/fake_image_engine.dart  for widget tests
```

Dependencies only point one way: `base ← av ← image ← ffi ← Swift / Kotlin / Dart`.

How the image engine works:

- Pictures are processed in tiles, so a 48 MP photo (about 200 MB as RGBA) never sits in memory
  whole.
- Live preview runs on a screen-size copy (about 2 MP), fast enough on the CPU for slider drags;
  export runs the same chain on the full picture, so preview and result match exactly.
- Saving: HEIC through the OS; JPEG, PNG, WebP (lossy and lossless), GIF, BMP, TIFF and ICO in our
  own code (smaller files than the system's, identical on both platforms; iOS can't write WebP or
  AVIF at all); AVIF last, on our own AV1 encoder.
- Opening adds what the OS lacks on one platform or both: AVIF, JPEG XL, HEIC on older Android,
  PSD, TGA, RAW previews.

Steps, in order (each verified before the next starts):

- [x] **Split** today's `dovo_core` into `base`, `av` and `ffi`, moving files only: the C
      interface, library name and output stay the same; `cargo test`, clippy, the reader parity,
      `regress.sh`, the fuzz targets and the iPhone benchmark (`scripts/engine_bench/run.sh`)
      give the same results as before. Kernels move into `base/`, `av/`. Done 2026-12-04: same
      113 exported `dovo_*` symbols on every Apple and Android target, 236 tests (13 ignored),
      clippy clean, parity identical on 2724 files, `regress.sh` 19/19, 90 fuzz targets clean.
      The library now really gets fat LTO (the old `rlib` crate type had turned it off): Runner.app
      0.39 MB smaller, the Mac run of the benchmark within noise; the iPhone run is still to do
      (the phone was locked). `kernels.rs` went to `av` (it binds only av kernels); the fault
      catch went to `base/faults.rs`, since av's background scans use it; `pixels` and PCM buffers
      come with part 1.
- [x] **Image engine, part 1** (done 2026-12-05, branch `claude/image-engine`): `base/pixels`
      shared with the video decoders, `base/compress` deflate, `image/formats` (detect, JPEG,
      PNG, GIF, BMP, TIFF, ICO read and write; WebP read), `geometry`, `color` (spaces, profiles, quantize and dither), `compose`, `animation`,
      `pipeline`, `ffi/image.rs`, the Dart binding, `apple/Image` (HEIC, subject masks). Each
      format checked against reference decoders and the format's test images, round-trips exact
      where lossless, fuzzed; speed and memory measured on the iPhone like the engine benchmark.
      Progress, 2026-12-04 (piece 2a of 2a-2d, branch `claude/image-engine`, not merged yet):
      `base/pixels` (the picture type, now also the video decoders' plane storage), `base/compress`
      deflate (levels 0-12, streaming; within about 1 % of the reference zlib's sizes, smaller on
      most files, as fast or faster) and inflate in pieces, and the `image` crate: detect (every
      format in the list), JPEG read (baseline, extended 12-bit, progressive, restarts, every
      subsampling, CMYK/YCCK; arithmetic coding not yet) bit-exact with the reference decoder's
      default output, JPEG write (optimised tables, progressive, a perceptual tuning about 6 %
      smaller at equal SSIM), PNG and APNG read bit-exact on the PNG test suite, PNG write (on
      the Kodak set 0.7 % smaller than the reference at zlib level 6, 4.5 % at best effort
      against level 9), GIF read (every frame, disposal, delay), and metadata (EXIF, XMP, ICC
      kept or stripped; stripping removes GPS and maker notes). `kernels/image/dovo_simd_jpeg`
      holds the JPEG transforms, quantising, colour conversion and upsampling (NEON, plain C
      elsewhere, each held to its Rust twin); a NEON PNG unfilter measured slower than the scalar
      Rust, so PNG has none. Readers check sizes against
      `Limits` before allocating and hand rows out in bands (baseline JPEG streams one MCU row;
      progressive JPEG keeps its coefficients, as the format needs). Speed on the Mac matches or
      beats the reference tools for decoding (48 MP JPEG in 168 ms, the reference 170 ms). Fuzz
      targets `image_png`, `image_gif`, `image_jpeg`, `image_metadata`, `compress_inflate`,
      `compress_deflate`, `kernel_jpeg`: clean. Not linked into `ffi` yet: the same 113 exports,
      Runner.app 46.8 MB as before. Left for 2b-2d: BMP, TIFF, ICO read and write, WebP read, `geometry`,
      `color`, `compose`, `animation`, `pipeline` with tiles, GIF write with quantising,
      `ffi/image.rs`, the Dart binding, `apple/Image`, and the iPhone measurement.
      Progress, 2026-12-05 (pieces 2b and 2c, same branch, not merged yet): BMP/DIB, ICO/CUR
      (also several sizes from one picture), TIFF (classic and BigTIFF, every compression but
      old-style JPEG and LogLuv; CCITT fax in `formats/fax.rs`) read and write; WebP read
      (lossy through av's VP8 decoder, lossless, alpha, animation); arithmetic-coded JPEG;
      JPEG decoding at 1/2, 1/4 and 1/8 size; `geometry` (resizing with six filters in bands
      and windows, turns, mirrors, crops, warps, splits), `color` (spaces, ICC profiles read
      and written, conversions, `.cube` looks with domains, palettes and dithering), `compose`
      (the 16 blend modes and the Porter-Duff operators, paths, masks, blurs, shadows), GIF and
      APNG writing, and `pipeline`: chains of crops, resizes, turns, warps, colour transforms,
      looks, shapes and overlays run a band of rows at a time from a file or picture into a
      band-fed writer, out-of-order steps through 256-pixel tiles (in memory or a scratch file),
      progress and cancel, damaged files passed through, previews that match the export
      (defined and measured in `pipeline/conformance.rs`). Against the references: BMP suite
      67 exact, 3 within one step (one after conversion by its profile), 21 bad files read
      without a crash; ICO 64/64; TIFF 211 identical, 146 the reference refuses handled, 2
      proven reference differences; fax
      106 files and 160 damaged copies identical; WebP 235 stills and 22 animations identical;
      arithmetic JPEG 89 identical; scaled JPEG 1595 identical + 22 identical to the reference's
      plain C path; resize within 1/65535 of both references; warps within 1/65535 where
      nothing shrinks; colour conversion within 1.8e-4 (8-bit within 1, 3 through tables);
      quantising 0.6-4 dB closer than the reference quantiser; every separable blend mode and
      operator within one 16-bit step. Speed on the Mac: 48 MP JPEG decode 169 ms (reference
      167), at half size 139 ms (146); 48 MP resize to 2 MP 37-77 ms (reference 122-348);
      12 MP warps 3-4 times faster; 12 MP colour transform 48 ms (70); 12 MP source-over 6.8 ms
      (27.7). A 48 MP JPEG export peaks at 44-55 MB of heap through the pipeline against
      279-436 MB with whole pictures, in about the same time; 2 MP previews 0.2-0.5 s.
      NEON: `dovo_simd_jpeg_reduced` (half-size decoding 157 → 139 ms, 238 → 184 ms on 4:4:4)
      and `dovo_simd_compose` (source-over, one core 7.5 → 2.5 ns a pixel); resize, warps and
      colour transforms already beat the references in Rust, so no kernels. Fuzz: new
      structured targets `image_ops`, `image_pipeline`, `image_icc`, `image_animation` and
      `kernel_compose` (plus the reduced IDCT in `kernel_jpeg`), 90 s each under ASan/UBSan
      clean, the image kernels also on their plain C paths; all 106 targets clean in a sweep.
      They found, now fixed: profiles whose conversions overflow to NaN, band-fed resizes
      dropping rows a later output row still reads, GIF frames that only clear being merged
      away, undrawn pixels spreading dithering error, and TIFF band reading of a 1 KB file
      claiming millions of rows (seconds per file; the page size is now checked first).
      `regress.sh` 19/19; the reader dumps of all 1512 parity files (11 570 dumps) are byte for
      byte those of the 2a commit. Not supported, by design or for later: TIFF old-style JPEG
      and LogLuv,
      lossless and hierarchical JPEG, lossy WebP over 64 MP (the VP8 decoder's budget), black
      point compensation, Lab pictures; progressive and perceptual JPEG, PNG reductions and
      interlacing need the whole picture (the band writers refuse them). Still 113 exports and
      no image symbols; Runner.app (release, obfuscated) 44.55 MB against 44.54 MB on the
      2a commit, the 16 KB being the faster VP8 frames.
      Left for 2d: `ffi/image.rs` (open, info, run a chain into a file, preview, cancel and
      progress, `catch_unwind` at every entry), with `core/image` added to the sources
      `build-apple.sh --if-stale` watches; the Dart binding; `apple/Image` (HEIC through
      ImageIO, Vision subject masks, text layout to paths, the CGImage bridge); the iPhone
      speed and memory measurement; and one Licences entry, extended, for the image engine's
      reference-derived tables: the JPEG DCT constants (full and reduced, also in
      `dovo_simd_jpeg*.c`), the CCITT T.4/T.6 code tables, the WebP lossless distance map and
      its Y'CbCr-to-RGB constants, and the Bradford adaptation matrix.
      Progress, 2026-12-05 (piece 2d, same branch, not merged yet): the engine is in the app.
      `ffi/image.rs` gives the C interface `dovo_img_*` (sources opened from a path or memory and
      described as JSON without decoding; jobs with limits, a scratch folder, progress and
      cancel; previews, animation frames, and a recipe run into a file, written beside it and
      moved into place, or into memory), every entry behind the fault guard and kept through
      dead-stripping by a table the header is checked against (33 `dovo_img_*` in the
      xcframework). A recipe (`image/src/recipe/`) is one bounded binary description of a whole
      job, chosen over JSON for exact numbers, no text parser in the core and a fuzzable reader;
      Dart writes it and a fixture written by Dart is read back by the core's tests. The system's
      part is one table of C functions the platform registers (`apple/Image/ImagePlatform.swift`
      on iOS: HEIC/HEIF read and HEIC write through ImageIO with the metadata carried over,
      subject mattes from Vision (foreground instances from iOS 17, people on 15-16; a Vision
      failure fails the step instead of cutting everything away), text outlines from Core Text,
      the CGImage bridge), so there is one binding. Dart (`dovo_render`): `image.dart` (pure:
      `ImageChain`, `ImageEngine`, `ImageTask`, `ImageFileInfo`), `FfiImageEngine` (work on a
      background isolate, progress polled, cancel through the job), `FakeImageEngine`, unit tests,
      a Mac test through the real core, an iOS integration test
      (`integration_test/v12/image_engine/`, simulator: 5/5), and `imageEngineProvider` for the
      photo tools. Android: `build-android.sh` links `libdovo_core.so` exporting only `dovo_*`.
      iPhone 17 (release, `scripts/engine_bench/run.sh --image`; first / median, memory growth):
      48 MP JPEG full 289/264 ms (+472 MB for the 194 MB result), as a 2 MP preview 156/142 ms
      (+13 MB); 12 MP JPEG 76 ms, as a preview 82 ms; 12 MP PNG 106 ms, LZW TIFF 111 ms; 24 MP
      lossy WebP 446 ms, 4 MP lossless 110 ms; 1.4 MP GIF 8 ms; HEIC 12 MP 54 ms, 48 MP as a
      preview 154 ms; 48 MP open, upright, resize to 12 MP and save as JPEG 310 ms (+11 MB), the
      48 MP saved again as JPEG 379 ms (+36 MB: the band pipeline); 12 MP JPEG encode 111 ms,
      PNG 626 ms, HEIC 184 ms; subject of a 0.4 MP photo 154 ms the first time (Vision loading
      its model), then 25 ms. Previews now hand their pixels over instead of copying them (the
      full-size 48 MP preview went from +660 to +472 MB). The NEON PNG unfilter lost to the scalar
      filters on the iPhone too (0.16-0.58x) and is gone. Licences: one entry for the image
      formats' reference tables. Checks: workspace and fuzz crate `cargo test` and clippy clean;
      `regress.sh` 19/19; the reader dumps of all 11 570 parity files identical to the 6afabecb
      build; `image_recipe` 90 s clean (it found a border of negative size panicking, fixed, now
      a seed), all 107 targets 10 s clean. Runner.app (release, obfuscated, `build_phone.sh`
      flags) 45.91 MB against 44.55 MB before 2d (+1.36 MB: the image crate, its C interface
      and the iOS platform layer), well inside the 85 MB budget; all 21 `dovo_img_*` functions of
      the header are exported by the release Runner, and the benchmark isn't in it.
      Android lane follow-ups: package `libdovo_core.so` into the app's jniLibs (arm64-v8a,
      armeabi-v7a, and add x86_64 for the emulator) and load it from `FfiImageEngine`; register
      an Android platform table from Kotlin (`android/Image/`): HEIC through the platform's
      decoder and `HeifWriter`, ML Kit subject segmentation for subject mattes, text outlines
      from the platform's text layout (glyph paths), and the Bitmap bridge; then the integration
      test on the emulator and a device.
- [ ] **Photo tools** (Editor → Photo, built on part 1; the owner's list, 2026-12-03): Convert
      photo, Compress, Resize, Border and frame, Device frame (phone, laptop, browser, window),
      Combine photos, Contact sheet, Split into tiles, Compare two photos, Remove background
      (solid, white, green screen, signature → Saved signatures), Colours in photo, Make GIF,
      GIF to photos, Wallpaper maker; Rotate photo and Photos to PDF stay as they are. Under
      Documents: PDF to photos. Left to the photo editor (S8) because it covers them: crop,
      effects and filters, text, watermark, blur and redact, removing location and details.
      Photo info is already in Media info. Every tool takes one photo or many.
  - [x] **Shared parts** (2026-12-05, branch `claude/photo-tools`): flag `DOVO_PHOTO_TOOLS`
        (`PhotoFlags.tools`, in `scripts/release_defines.txt`); the catalog and the Edit hub's Photo
        section (tools in catalog order as one list, no group labels (owner 2026-12-05), PDF to
        photos under Document); the tool kit in `packages/dovo_photo/lib/src/tools/kit/`
        (screen, live preview, runner, output panel, save targets, result sheet); "Photo tools"
        in the photo viewer's ⋯ menu and the library's selection bar; the reference tool
        **Convert photo** (`tools/convert/convert_photo.dart`); the test harness
        `packages/dovo_photo/test/tools/quick_tool_harness.dart`.
  - **Adding a tool** (one lane per tool; touch only your own lines):
    1. Write `packages/dovo_photo/lib/src/tools/<tool>/<tool>.dart` like Convert: a `const`
       `QuickToolDefinition` (its `QuickToolId` already gives the place; title, one
       line, icon from the `// Photo tools.` group of `DovoIcons`, search keywords, `inputs`
       (`single`, `many`, `pair`, `several`), `accepts`, `needs` for an engine feature such as
       `subject`, `platforms`) whose `builder` returns `QuickToolScreen` with your
       `QuickToolSpec<S>`. The spec gives the settings (an immutable value, or `QuickNoSettings`),
       the starting output (`initialOutput`; `outputPanel` null when the tool decides the format),
       `options` (Dovo kit widgets only: `QuickSliderRow`, `DovoExportOptionRow` with
       `DovoExportChoices`, `DovoSwitchRow`, `DovoSegmentedControl`), `preview` (a
       `QuickPreviewRequest`: the chain on the photo on screen; `saveAs` shows the saved look and
       gives a size estimate) and `jobs` (one `QuickToolJob` per file made: its inputs, its name
       without the extension from `quickToolOutputName`, its chain, usually
       `output.chainFor(info, ops: [...])`, which adds upright first and what the format needs).
    2. Replace your `null` arm in `quickToolOf` (`tools/kit/quick_tool_catalog.dart`) with the
       definition and export the file from `lib/tools.dart`. Nothing else: the hub, the viewer
       menu, the selection bar and the chooser list it once the flag is on and the engine runs.
    3. The screen does the rest: photos in (picker, Add, Remove, Change), the debounced preview
       on a screen-size copy (newest only, never a full-size decode while editing), one
       full-size job at a time with progress and Cancel, per-file failures, the output panel
       (format, quality, details), Save to Dovo next to the original, Photos, Files or Downloads,
       or Share, file names without clashes, the result sheet with sizes, and temporary files
       removed. Originals are never written; nothing logs a name or a path.
    4. Tests in `packages/dovo_photo/test/tools/<tool>_test.dart` with `QuickToolHarness`
       (`photo()`, `pump()`, `tap()`, `saveTo()`, `run()`; the fake engine's `saved` chains and
       `calls`, `librarySaves`, `fileOut.saves`), as `convert_photo_test.dart` does: the options
       change the chain, a run per target, names, a failing file, and the surface matrix with
       `expectOwnerUiRules`. Then `flutter analyze`, `flutter test -j 2` in `packages/dovo_photo`,
       and `test/architecture`; one check on the iPhone 17 Pro simulator that a real file comes
       out right (open the result again).
  - [x] **Remove background, Make GIF, GIF to photos, Wallpaper maker, PDF to photos** (2026-12-05,
        branch `claude/photo-tools-c`). Kit hooks they added, for any tool: `QuickToolJob.built`
        and `QuickPreviewRequest.built` (a chain made with the engine first: a matte, a measured
        crop, frames fitted one by one), `outputPanelFor` (the panel per setting), `afterRun` (keeps
        a result elsewhere and adds a line to the result sheet), animated previews, one file per
        frame (`ImageFrames.each`), `previewView` with `QuickPreviewView.withOverlay` (drag and
        pinch on the preview), `preferredTarget` (where it saves first), `inspect` and `QuickPdfPages` (tools taking PDFs,
        offered where the app draws PDF pages). Signature mode adds to the sign tool's Saved
        signatures; a PDF's file menu has "Save pages as photos". A sparse frame list (every Nth
        frame, a range, several animations in turn) now comes from one pass per run of increasing
        frames in `chain_frames` (2026-12-05, branch `claude/gif-single-pass`): every other frame of
        300 at 480 × 270 in 0.49 s instead of 5.2 s on the Mac.
  - [x] **Cut-outs keep text and fit the edge** (2026-12-06, branch `bg-keep-text-edges`):
        `image/src/subject.rs` refines every platform matte in the core. Near the edge it samples
        the subject's and background's colours from the pixels the matte is sure about; an unsure
        pixel's alpha is where its colour lies between the two. That is trusted only where the
        colours are apart, little textured, and the pixel sits on the line between them; elsewhere
        the matte is kept. Strands of hair and fur come through, white on white is left alone,
        and it takes about 40 ms at 2 MP on the Mac. With Keep text (`ImageSubject.keepText`,
        recipe flags byte bit 1; `dovo_img_subject_instances` flags bit 0) the platform's text
        lines (`text_regions`: Vision's recognised-text quads on iOS) are cut to their ink
        (difference from the paper around each line, Otsu threshold, minimum contrast). Blocks
        near the subject join it, and every block is a thing a magic-cutout tap can keep. Things
        also come from the pieces of the subject's matte where the platform has no instances
        (iOS 15/16).
  - [x] **Cut-outs on plain backdrops** (2026-12-06, branch `bg-plain-backdrop`): Vision takes
        flat objects in product shots and adverts for graphics (a card held up to a phone came
        back as a black blob). When most of the picture's edge ring has one colour, the core
        floods the backdrop from the edge (following smooth shading, so shadows, glow and floor
        reflections count as backdrop), and every piece that stands out from it and that the
        platform's matte covers at least a tenth of is taken in whole. Near the backdrop the fill
        fades by colour distance. The fill only adds to the platform's matte, never cuts it, and
        with Keep text off it leaves out text lying on the backdrop. Things that come to share
        a piece merge into one. Text lines now join into a block only at similar
        sizes (a headline no longer pulls in the logo beside it), and "near the subject" is
        measured to the subject's pixels, not its box.
  - [x] **Outlined text and small holes in cut-outs** (2026-12-06, branch `bg-outlined-holes`):
        outlined letters whose fill has the paper's colour (white letters with a black edge on
        white) showed only their outlines. When most letters of a line hold paper inside them,
        the paper each outline encloses directly becomes ink, and what lies a level deeper (the
        inside of an outlined "o") stays clear; plain text is untouched. Small holes the
        platform leaves inside a subject (under 1/400 of the picture, enclosed, and the colour
        of the subject around them, like a highlight on a veil) are filled before the edge is
        refined; gaps that show another colour stay, and within one thing only the subject's
        own holes fill, so another thing in front isn't painted over.
        On a plain backdrop, gaps the platform cut inside the subject that show the backdrop
        (the space through a handle) now stay open instead of being filled with the subject.
  - [x] **Cut-out bench** (2026-12-06, branch `cutout-bench`): `scripts/cutout_bench/run.sh` scores
        background removal on the Mac against 27 photos with true mattes (in the test media,
        `image/matting`), each also laid on a plain backdrop, with a headline and an outlined
        caption (keep text on and off): 108 cases. It saves the platform's subject matte and text
        lines as the app gets them on iOS, runs the engine's cut-out on them (`imagetool cutout`)
        and prints SAD, MSE, the error at the edge, gradient error, the share of the subject
        missed or added, and the colour error on a new backdrop. Baseline, mean over all cases,
        platform matte -> cut-out: SAD 47.0 -> 35.7, edge MSE 73.4 -> 45.1, missed 1.5% -> 0.7%,
        added 3.1% -> 2.5%, colour error 32.2 -> 26.8 (with keep text: SAD 62.8 -> 31.3). About
        85% of what is left lies within 8 px of the subject's soft edge (fine hair, twigs, see-
        through cloth), not in whole parts missed or added; with the true matte, keeping the
        photo's colours alone would still leave a colour error of 6-12 at those edges.
  - [x] **Look closer and move the photo** (2026-12-05, branch `claude/photo-placement`): every
        tool's preview pinches to zoom (`QuickZoomView`; a tool's layer zooms with the picture, so
        its taps land on the same spot), and Device frame, Combine photos and Wallpaper maker move
        and zoom the photo inside the slot that crops it (`QuickFraming`, `QuickFramingStage`),
        stored per photo and used by the saved file's chain. A gesture on a slot moves its photo;
        anywhere else it zooms the view; zoomed in, a double tap goes back to fit.
- [ ] **Image engine, part 2**: WebP write (lossy on our VP8 code, lossless), better JPEG
      encoding, `filters`, the rest of `color` (tone, curves, HSL, white balance, LUTs) for the
      photo editor (S8) and the video editor's looks. Masks (brush, gradient, luminance) as recipe steps too;
      see the photo editor rule at the top of this section.
- [ ] **Subtitles and packaging into `av/`** from Swift (about 8 600 lines: PGS, DVB, VobSub,
      SRT, ASS, TTML; HLS packager, fMP4 writer, rewrap), each bit-exact against the Swift it
      replaces, then the Swift removed; Android uses them from the start.
- [ ] **Later**: AV1 decoder in `av/` (removes dav1d), AVIF read and write, JPEG XL read.

## 3E. Documents engine: PDF tools and the PDF editor (owner 2026-12-06)

The next goal after the photo tools: every PDF tool, and later a PDF editor, on our own engine.
Later Word, sheets, HTML and Markdown follow on the same parts. Documents go into `dovo_engine`'s
Rust workspace and its one library (§7.2), next to `av` and `image`, never a separate engine.

### Rules

1. **Rust or native.** Rust does everything that reads or writes a format (PDF, fonts, later
   DOCX/XLSX/PPTX, HTML, Markdown), lays out and draws, encrypts, and compares, so it is written
   once and gives the same result on every device. Swift and Kotlin do only what the OS does
   better:
   - text recognition on scanned pages (Vision, ML Kit);
   - signing with a certificate from the device keychain;
   - printing, file pickers, sharing, Quick Look;
   - the GPU, only for a step measured too slow.
   All UI is Flutter (`dovo_documents`); Dart reaches the engine through `dovo_render`
   (`document.dart`, beside `image.dart`).
2. **Save on top of the original.** A save appends only the changed objects and a new
   cross-reference section to the file (an incremental update), so every untouched page, font,
   image and byte stays as it was; a test checks that the original bytes are an unchanged prefix
   of the output. A full rewrite happens only where the old content must not survive:
   - Redact, Remove metadata and Protect/Unlock (an incremental save would keep the removed text
     or the old encryption recoverable in the earlier revision);
   - Compress and page tools that build a new document (Merge, Split, N-up, Booklet), which write
     only the objects the result uses.
3. **Fonts: one store, nothing bundled.**
   - A catalog (data shipped in the app, not fonts) maps a font name to its download URL,
     checksum, licence class and metrics. It covers open fonts (Google Fonts and other open
     families) and metric-compatible substitutes for common commercial fonts.
   - Downloads ask first and are stored once, keyed by checksum. The PDF editor, later Word and
     sheets, the photo text tool and captions share each file.
   - A PDF's font is matched by its name without the subset prefix (`ABCDEF+Roboto-Bold` →
     `Roboto-Bold`), then by its metrics.
   - Text that keeps its letters is re-encoded with the embedded subset. New letters need the
     full font: an open font gives an exact match; a commercial font gets the metric-compatible
     substitute, and only the edited line can differ.
4. **One edit model.** Like the image recipe: a document is its source file plus a list of
   operations. Undo drops operations, and the preview renders them. Each quick tool is one
   operation with a preset, so a tool and the editor share one implementation (Watermark, Page
   numbers, Header & footer, Date and Bates numbering are one stamp operation).
5. **Replace, then delete.** Today's PDF features run on PDFKit (Apple) and PdfRenderer plus a
   PdfBox port (Android) in `dovo_documents`. Each moves to Rust once its Rust version passes the
   same tests on both platforms; then the Swift, the Kotlin and finally the PdfBox dependency are
   deleted in that change (cleanup rule).
6. **Correctness.** Written from ISO 32000-2 (PDF 2.0, which also covers 1.x) and the font
   specifications (OpenType, CFF, Type 1). References, in order: the specification's examples,
   conformance suites and public test corpora; then the platform engines as oracles.
   - Readers: sizes and ranges validated once at parse time, bounded allocations, no panics.
     A damaged file falls back to rebuilding its cross-reference table by scanning for objects.
   - Every parser gets a fuzz target.
   - The renderer is compared against PDFKit page by page (≥ 40 dB PSNR at 150 dpi on the corpus,
     text positions to 0.5 pt).
   - Speed and memory measured on the iPhone for a 500-page file.

### Parts

```
packages/dovo_engine/core/
├─ draw/    the 2D vector engine every renderer draws through (done 2026-12-06, see Progress)
├─ font/    read TrueType, OpenType, CFF, Type 1; cmap, metrics, glyph outlines; shaping; subset
│           and embed; the catalog and the matcher (P1 read, P3 subset/embed, P6 shaping)
├─ layout/  lines and paragraphs from positioned glyphs (reading order), and line breaking and
│           bidi for new text (P1 reading order, P6 breaking)
├─ pdf/     objects, cross-reference (tables, streams, repair), filters (Flate, LZW, ASCII85,
│           RunLength; DCT, JPX, JBIG2, CCITT through `image`), encryption (RC4, AES-128/256),
│           content interpreter, text extraction, annotations, forms, writer (incremental and
│           full), renderer
└─ office/ sheet/ markup/   later
ffi: dovo_pdf_* (open, describe, text, render, run operations into a file); dovo_render
`document.dart`; UI in `dovo_documents`.
```

The renderer draws through `draw` (paths, strokes, clips, paint, blend modes, soft masks and
groups), `image`'s colour (ICC, CMYK) and its decoders. The fax reader (`formats/fax.rs`) already decodes CCITT.

### Tools by phase

The 54 tools on the owner's list merge into 37: formats of one export are one tool, and presets of
one operation are one tool. Photos to PDF (ours already) is listed too, and Crop appears twice
(manual in P2, automatic in P5). "Now" says where it runs today.

| Phase | Tool | Engine parts | Now |
|---|---|---|---|
| **P1 Reader** | PDF to Text | pdf read, font read (ToUnicode), layout reading order | native, inside search |
| | PDF to HTML (text layer as simple HTML) | P1 + headings and lists from font sizes | — |
| | Word counter (words, characters, reading time, per page) | P1 | — |
| | Structure inspector (version, encryption, tagging, fast web view, pages, sizes and paper names, rotation and boxes, colour spaces, annotation types) | pdf read | — |
| | Font inspector (used, embedded, subset, substituted) | pdf read, font read | — |
| | Size analyser (bytes by images, fonts, pages, other) | pdf read | — |
| | Extract images | pdf read, image formats | — |
| | Extract attachments | pdf read | — |
| | Metadata view | pdf read (Info, XMP via `image/metadata`) | — |
| **P2 Writer** | Merge (any order; front and back scans interleaved) | pdf write | native |
| | Split (ranges, every page, every N, odd or even, extract pages) | pdf write | native (ranges) |
| | Delete pages (pick or ranges) | pdf write, incremental | native |
| | Reorder (drag, reverse, duplicate) | pdf write, incremental | native |
| | Rotate (some or all pages) | pdf write, incremental | native |
| | Page organizer (the visual grid over the five above) | UI over P2 | native |
| | Security (protect AES-256, unlock, change password, restrict permissions) | pdf encryption, full rewrite | — |
| | Metadata edit and Remove metadata | pdf write (remove: full rewrite) | — |
| | Compress | pdf write, image re-encode | native |
| | Resize pages (A4, Letter, A3, A5, Legal) | pdf write (page boxes, transform) | — |
| | Add margins | pdf write | — |
| | Crop (manual; automatic white-space after P5) | pdf write (crop box) | — |
| | N-up (2, 4, 6, 9, 16 per sheet) | pdf write (pages as form objects) | — |
| | Booklet | pdf write (imposition) | — |
| | Photos to PDF | pdf write, image formats | native |
| **P3 Stamps** | Stamp: watermark, page numbers, header and footer, date, Bates numbering | font subset/embed, content writing | — |
| | Flatten form | pdf forms, content writing | — |
| **P4 Annotations** | Annotator (highlight, underline, strike-out, draw, shapes, comments, links) | pdf annotations, appearance streams | native |
| | Sign (draw, type or image; place, resize, rotate) | annotations or stamped content | native |
| **P5 Renderer** | Viewer (zoom, search, outline, thumbnails) | renderer, P1 text | native |
| | Presentation mode | renderer | — |
| | PDF to images (PNG, JPEG, WebP, any dpi) | renderer, image formats | native (PDF to photos) |
| | Screenshot of a region | renderer | — |
| | Compare (side by side, overlay, blink, difference, per-page change scores) | renderer, P1 text diff | — |
| | Crop with automatic white-space detection | renderer | — |
| **P6 Editor** | Add text and insert images | font shaping, layout breaking, content writing | — |
| | Move, resize and replace images and objects | content interpreter and writer | — |
| | Edit existing text | layout (lines and paragraphs back from glyphs), font matching, re-encoding | — |
| | Redact (search or draw, removes the text and image data, full rewrite) | P6 content rewriting | — |
| | PDF Studio (one workspace: organize, annotate, sign, stamp, edit) | all of the above | — |

After P1–P6: text recognition for scanned pages (native, P6+), then `markup` (HTML, Markdown),
`office` (DOCX, PPTX, XLSX; zip and XML through `base`) and `sheet` (cells and formulas), on the
same font, layout and operation model.

### Order and proof per phase

Each phase lands on its own and ships tools:
1. P1 Reader: `font` and `pdf` read, the inspectors and text tools.
2. P2 Writer: incremental save first, then the page tools. Today's native page tools are replaced
   on both platforms, and PdfBox's page code is removed.
3. P3 Stamps.
4. P4 Annotations (replaces native annotate and sign).
5. P5 Renderer (replaces PDFKit and PdfRenderer for viewing, then removes the last native PDF code).
6. P6 Editor.

Per phase:
- conformance and corpus tests, and fuzz targets for every new parser;
- the incremental-save prefix check;
- for P5, the PDFKit comparison;
- an iOS check on the simulator with real gestures, and Android once its lane resumes;
- the app size line against the 85 MB budget (§7.5).

### Progress

- [x] **Foundations: draw** (2026-12-06, branch `besaoct/draw-crate-73cee0`): `core/draw`
      (`dovo_draw`), the app's one 2D vector engine, from ISO 32000-2 §8 and §11. Paths and
      transforms; strokes with
      butt, round and square caps, miter (with limit), round and bevel joins, dashes measured
      along curves with ends square to them, hairlines one device pixel wide; clips (nonzero,
      even-odd, nested); paint: solid, linear and radial gradients, an image sampler and an open
      `Shader` trait; opacity, the 16 blend modes, soft masks, isolated and knockout groups.
      Coverage is exact area (premultiplied RGBA, in bands of rows that equal the whole page
      bit for bit); glyph outlines arrive through `dovo_base::outline::OutlineSink`. The photo
      engine's shapes, masks, blend modes, shadows and the source-over kernel moved here from
      `image` (old copies deleted). Proof: unit tests; `tool/draw/oracle.py` against
      CoreGraphics and an exact reference (`exact.py`) on 40 scenes; fuzz targets `draw_path`
      and `draw_canvas`; the photo tools' outputs within 50 dB PSNR of before. Measured on the
      Mac: curves within 1/255 of exact at 0.001 px flattening (the default 0.05 px stays within
      13/255); a busy A4 page at 150 dpi (4 000 fills, 3 000 strokes, 200 clips) 37 ms whole,
      43 ms in 64-row bands (CoreGraphics 23 ms: follow-up); photo-tool fills on a 12 MP photo
      0.5–1.2 ms (were 3.5–12.6 ms).
      Speed round (2026-12-06, branch `draw-speed`): fills hand rows over as runs of equal
      coverage (no dense coverage buffer); solid paint goes straight to NEON kernels
      (`dovo_simd_canvas`, bit-identical to the Rust twins, fuzz target `kernel_canvas`); the
      band keeps rows in 8-pixel chunks that are pixels or one colour, so clears and covered
      chunks cost one value; only drawn pixels are cleared and converted; the strip sweep keeps
      its order between strips (insertion sort) and reuses edge positions; `render_rgba8` draws
      a page in bands on all cores (same bytes for any band height and thread count). Fixed on
      the way: a band's coverage could differ from the whole page's in the last bits (spans
      were worked out relative to the fill's window, which a band's dash culling moves); spans
      are now in page columns. Same 40/40 oracle results; scene renders unchanged. Busy page
      (Mac, other sessions loading it; CoreGraphics measured alongside): 34.9 ms whole, 14.0 ms
      in 64-row bands on 4 threads, CoreGraphics 27.5 ms; iOS simulator 46.6 / 14.8 ms,
      CoreGraphics 36.1 ms. The 40 small oracle scenes together: 2.5× CoreGraphics (was 4.0×),
      2 of them faster. Follow-up: the per-row cost of exact area (thin strokes and hairlines
      4–5×, other strokes ~3× on 100 px scenes) and the f32 band's memory traffic; on the
      iPhone itself, unmeasured (no installs this round).
- [x] **Foundations: font** (2026-12-06, branch `font-crate`): `core/font` (`dovo_font`, no FFI
      yet). Reads TrueType and OpenType (glyf, CFF, CFF2, collections), WOFF and WOFF 2.0 (Brotli
      and SHA-256 now in `base`), bare CFF (FontFile3) and Type 1 (PFA, PFB, eexec, seac); every
      cmap format, head, hhea, hmtx, vhea/vmtx, OS/2, post, name, kern, maxp; variable fonts
      (fvar, avar, gvar, HVAR, MVAR, CFF2 blends). Outlines go to `base::outline::OutlineSink`.
      Standard 14 metrics from the core AFMs (`tool/font`). Shaping: GSUB, GPOS and kern with
      script, language and feature selection; Latin, Greek and Cyrillic; Arabic and Indic shapers
      have their place in the plan but are not written. Subsets (TrueType, CFF; variable fonts
      instanced), PDF width arrays and ToUnicode. Matching: subset prefix stripped, normalized
      family, weight, width and italic, then metrics; catalog text format with a SHA-256
      content-addressed store; `tool/font/gen_catalog.py` writes the Google Fonts catalog
      (`font/data/google_fonts.catalog`, 51 faces: the standard 14 match Arimo, Tinos, Cousine).
      Proof: CoreText oracle (`tool/font/coretext_oracle.swift` + `fontcheck`) over about 430
      system, Google and Adobe fonts: advances and cmaps exact, outlines exact (variable
      instances within 1/128 unit) except New York Italic (99 composites with a sheared component,
      1 unit) and one SF Italic glyph (1 unit); subsets read back with the same outlines; shaping
      1652 of 1830 oracle runs exact. Six fuzz targets (`font_*`). Source Han Sans JP (4.5 MB,
      17 944 glyphs) parses in 0.22 ms, all outlines in 52 ms, 6.9 MB resident on the Mac.
- [x] **Foundations: font, shaping round** (2026-12-06, branch `font-shaping-2`): every script
      model and Apple's tables, checked run by run against the reference shaper and CoreText.
      - Models: Arabic and the other joining scripts (joining forms, mark reordering, `stch`),
        Hebrew, Thai and Lao, Indic for the nine scripts (syllables, dotted circles, reph and
        base, initial and final reordering, per-syllable features, vowel constraints; tables
        from UCD 17 by `tool/font/gen_indic_data.py`), fallback mark positioning
        (`tool/font/gen_mark_data.py`). Normalization composes pair by pair as the reference
        does; unsupported variation selectors stay as ignorable glyphs.
      - Apple tables: `morx` (all five subtable types), `kerx` 0/1/2/4/6, `kern` (both headers,
        formats 0 to 3), `trak`; the old OpenType `kern` reader is gone (one path).
      - Outlines: composites in variable fonts round each transform product on its own, halves
        up, which made New York Italic and SF Italic exact; all 391 fonts equal to CoreText.
      - Proof: 20 519 runs over Latin, Arabic, Hebrew, Devanagari, Bengali, Tamil, Thai, CJK and
        emoji, 62 fonts (OpenType and Apple): glyph ids and positions **100 % equal to the
        reference shaper** on every script. Against CoreText (ids / positions): Latin 98.5 / 97.0,
        Arabic 93.9 / 81.4, Hebrew 96.2 / 72.0, Devanagari 100 / 100, Bengali 100 / 100,
        Tamil 100 / 99.8, Thai 94.6 / 80.6, CJK 100 / 100, emoji 100 / 100. Every CoreText
        difference is one where CoreText and the reference disagree: CoreText fills runs from
        other fonts (up to 257 runs a font), doesn't place marks by fallback, and positions Silom,
        Ayuthaya and the Thai UI face its own way. Fuzz: `font_shape` (one script choice per
        model) and the new `font_aat`, clean.
      - Speed on the Mac (bench text per script, plan warm, ms; ours / reference / CoreText):
        outlines load faster than both on every font (CJK: Hiragino Sans 18.9 / 37.3 / 55.8).
        Shaping is under CoreText on 58 of 61 rows (SF 2.39 / 1.70 / 33.8, Inter 3.80 / 2.68 /
        8.88, Noto Nastaliq 20.2 / 13.8 / 34.4, Noto Sans Devanagari 10.4 / 6.54 / 18.1); above it
        on Times Roman (Apple tables, 4.96 / 0.72 / 4.18), Thonburi (Apple tables, 28.8 / 9.03 /
        18.6) and Arial Hebrew (9.73 / 1.59 / 8.04), and above the reference on most rows. Both
        gaps are the work of `SHAPING_PLAN.md`, starting with its stage table (S0).
- [x] **Shaping speed S0: the stage table** (2026-12-06, branch `font-speed`). `dovo_font`'s
      `stage-times` feature (off in every shipped build) times each stage on the CPU counter;
      `fontcheck shape-batch --time --stages` adds the time per stage, allocations per run and the
      memory plans hold, and every tool reports `first_ms` (font file opened to first line
      shaped, so plan building counts). The bench runs ours, the reference and CoreText in turn,
      five rounds, medians (`compare.py bench`). Baseline, sum over each script's fonts, ms:

      | Script | Fonts | Ours | Reference | CoreText | Ours / ref | Where our time goes |
      |---|---|---|---|---|---|---|
      | Latin | 14 | 32.1 | 17.5 | 102.6 | 1.83 | chars 41 %, pair kerning 16 %, `morx` 12 %, ligatures 9 % |
      | Arabic | 12 | 81.8 | 50.7 | 185.3 | 1.62 | chained 22 %, context 19 %, `morx` 16 %, chars 12 % |
      | Hebrew | 6 | 21.3 | 6.2 | 69.1 | 3.42 | `morx` 38 %, `kerx` 26 %, chars 20 % |
      | Devanagari | 7 | 73.1 | 36.1 | 117.9 | 2.02 | `morx` 36 %, Indic model 24 %, chars 12 %, ligatures 11 % |
      | Bengali | 5 | 32.1 | 15.3 | 52.8 | 2.11 | `morx` 39 %, Indic model 20 %, chained 14 % |
      | Tamil | 4 | 23.0 | 10.9 | 42.7 | 2.10 | Indic model 44 %, chars 22 %, ligatures 10 % |
      | Thai | 6 | 39.7 | 15.1 | 53.7 | 2.63 | `morx` 77 %, chars 13 % |
      | CJK | 6 | 3.3 | 2.2 | 39.8 | 1.53 | chars 73 %, finish 12 % |
      | Emoji | 2 | 2.3 | 0.8 | 3.7 | 3.07 | `morx` 60 %, ligatures 19 % |

      Above CoreText: Times Roman, Arial Hebrew and Thonburi, all three in Apple's tables (`morx`
      29.6 ms on Thonburi, `kerx` 5.7 ms on Arial Hebrew). Above the reference: every row.
      Allocations per warm run 7 to 23 (Indic 80 to 109). Plan memory 7 KB to 1.3 MB (Noto Sans SC
      over the 1 MB budget: coverage bit sets of high glyph ids). First line: at or near the
      reference on every font. Not in `SHAPING_PLAN.md`: `morx`/`kerx` (the largest gap on every
      script that has Apple-table fonts) and the Indic model's own time; both join the compiled
      plan (S1: state tables, class lookups and kerning compiled to native arrays) and S4 (the
      Indic syllable machine as a table-driven automaton without allocations).
- [x] **Foundations: PDF object layer** (2026-12-06, branch `pdf-objects`): `core/pdf`
      (`dovo_pdf`, no FFI yet), from ISO 32000-2. Lexer and parser; cross-reference tables and
      streams, hybrid files, `/Prev` chains, object streams; repair by scan (at open, or late
      and once when a table proves wrong; rows that still hold stay, so nothing already read
      changes). Filters: Flate and LZW with predictors, ASCII85, ASCIIHex, RunLength (DCT, JPX,
      JBIG2 and CCITT data go to `image`). Standard security handler R2–R6 for reading (RC4,
      AES-128, AES-256; a damaged key length falls back to every other), AES-256 R6 for
      writing; RC4, AES, MD5 and SHA-384/512 are new in `base`. Document model with an edit
      overlay; page tree with inheritance, damaged trees (loops, a page listed twice, pages
      written whole in `/Kids`, missing types) and page operations (insert, remove, move,
      duplicate, rotate, boxes; a page object listed twice is split before a change to one
      place); name and number trees; info, XMP, outline, embedded files; page import that
      keeps shared resources shared. Writers: incremental (the original's bytes kept as a
      prefix) and deterministic full saves (object and cross-reference streams, compression,
      AES-256), both writing a damaged page tree out corrected. Proof: 73 unit tests;
      `examples/pdfcheck` and `tool/pdf/oracle.py` against PDFKit and a reference PDF library;
      five fuzz targets (`pdf_parser`, `pdf_xref`, `pdf_filters`, `pdf_crypt`, `pdf_write`, 600 s
      and 300 s rounds clean on the final code; every finding fixed with a test). Corpus of
      2851 files: we open 2744, PDFKit 2593, the reference 2682. The 8 PDFKit opens and we don't
      are copies of three files: two whose password check fails (PDFKit counts their pages while
      locked) and one with a destroyed `/Encrypt`; the 5 the reference opens are copies of a
      page tree that is its own kid and of fuzz junk. Damaged corpus (814 copies of good files cut,
      shifted, without tables or `endobj`, with wrong lengths or flipped bytes, in
      `dovo-test-media/pdf/made-damaged`): we open 758, PDFKit 507, the reference 681 (3 of
      them we don't: a page flipped to null, and a destroyed `/Encrypt` twice). Written
      files (incremental with page 1 turned, full, full AES-256) of every file we open: PDFKit
      shows the same pages for 8232 and 2311, other pages for 15 and 9 (PDFKit cutting pages at
      a wrong `/Count`, an empty crop box, PDFKit's own reading of the originals' bytes an
      incremental save keeps), and opens none of 222 and 110 (no pages, or incremental saves of
      unrepaired damage). Mac, one process a run (inner time / peak memory): the 5364-page
      manual opens with page 1 in 15 ms / 14 MB (PDFKit 63 ms / 28 MB), all page boxes 92 ms /
      39 MB (PDFKit 698 ms / 212 MB; the reference counts the pages in 70 ms / 29 MB: follow-up),
      every object 503 ms / 80 MB (PDFKit 1.9 s / 657 MB), a full save 731 ms / 142 MB (the
      reference 1.34 s / 467 MB). The 1310-page reference: page 1 in 38 ms / 21 MB (PDFKit
      71 ms / 28 MB), every object 576 ms / 60 MB (PDFKit 1.12 s / 507 MB), a full save
      721 ms / 134 MB (the reference 1.81 s / 476 MB). Small files take under 4 ms for every
      stage. An R6 file with a 127-character password opens in 16 ms (the reference 31 ms).

## 4. Step 6: iOS without libmpv/FFmpeg (branch `step6`, code done 2026-11-25, compile-checked)

- [x] The hybrid player's fallback on iOS is the native engine (`AvPlayerEngine.forceNative`):
      every file AVPlayer can't play, links with HTTP headers, and every setting AVPlayer can't
      apply go there. Routing never reaches libmpv on iOS.
- [x] Audio-only files play natively; a file with one undecodable audio track plays the others.
- [x] mpv-only settings rebuilt natively: audio and subtitle delay, a picked subtitle file,
      volume up to 300 % with a limiter, 10-band EQ, night mode, loudness levelling, downmix,
      subtitle style, forced deinterlacing, picture adjustments. They persist across files.
- [x] MKV and other thumbnails come from the native engine (`grabFrame`), not libmpv.
- [x] `media_kit_libs_video` replaced by the Android/macOS/Windows/Linux libs: no libmpv or
      FFmpeg in the iOS app; media_kit_video builds its iOS stub.
- [x] dav1d 1.5.1 (official VideoLAN source, `tool/build_dav1d_xcframework.sh`, SHA-256 pinned)
      for AV1 where the device has no AV1 hardware; AV1 hardware path added for A17 Pro and later.
- [x] iOS Licences drop mpv, FFmpeg (player), libass and the other libmpv libraries; dav1d stays.
- [x] Link streaming rebuilt: small first request plus the file's tail in parallel, read-ahead
      sized from consumption (about 45 s, up to 96 MB), up to 4 parallel range requests nearest
      first, adaptive chunk size, seek-aware cancelling, retries, shared keep-alive session,
      progressive download for servers without ranges.
- [x] Picture adjustments on the hardware-decoded path: the single video pipeline (merged)
      sends hardware formats through VideoToolbox into the picture pipeline (Dolby Vision excepted).
- [x] Forced deinterlacing on the hardware-decoded path: same pipeline.
- [x] Secondary subtitles run on the native engine; Stats for Nerds replaces the raw mpv
      properties on iOS (merged 2026-11-26).
- [x] App size: 85.6 MB before, about 64 MB after (release build).
- [ ] Device test: every container, links with headers, audio-only files, each setting, AV1 on an
      older iPhone (dav1d) and on the 17 (hardware).

## 5. NEON kernels and threading (merged 2026-11-26)

- [x] Every planned kernel, bit-identical to the Swift reference (81 checks): VP9 (8/10/12-bit
      transforms, 16-bit lanes for 8x8 under a proven limit, loop filter, MC), VC-1 (transforms,
      overlap, MC, deblock with its early exit), WMV 7/8 (8x8, 8x4/4x8, mspel, loop filter), X8
      (IDCT, deblock), MPEG-4 (IDCT, half/quarter-pel, GMC), MPEG-1/2 (IDCT, MC), DTS (DCT,
      synthesis, LFE), TrueHD (filters, channels side by side).
- [x] MPEG-4 Part 2 and VC-1 B-pictures on worker threads from about SD up; identical pictures
      with threads on and off on every test stream; 1080p MPEG-4 ASP x4.4.
- [ ] Profile on the iPhone 17 Pro (kernels on/off; threads on/off).
- [ ] Row-progress waits so anchors overlap; VC-1 slices and MPEG-4 video packets in parallel.

## 6. Known gaps to keep an eye on

- [ ] Mid-stream format change on the software path: fixed on `gap-fixes-2`, still to be
      verified on device.
- [ ] AirPlay burn-in of VobSub, DVB and teletext, and casting non-Matroska files: fixed on
      `gap-fixes-2`, still to be verified on the Apple TV.
- [ ] Every new format from section 2 is compile-checked only until the test pass.

## 6A. Rust core audit follow-ups (owner 2026-12-02)

What the Rust core audit and fuzz round left open, against the correctness standard in AGENTS.md.

Mac lane (branch `fix/core-mac-gaps`):

- [x] C kernels under the address and undefined-behaviour sanitizers (2026-12-03): the fuzz
      runs build the kernels with Homebrew's LLVM 23 (nightly Rust's major version) and
      `-fsanitize=address,undefined`, so every fuzz target now runs sanitized C; `run-all.sh -p`
      builds the plain C paths the other CPUs run. Seven `kernel_*` targets (transforms, edge
      filters, motion compensation, VP9 transforms, VP9 filters, DTS/TrueHD, CRC-32) compare each
      kernel with a plain Rust twin written from the specifications, on buffers exactly as large as
      the kernel may touch. Fixed: 4-wide VC-1 chroma read 8 + 1 samples per row instead of 5, and
      the WMV vertical-edge loop filter read and rewrote p-2 ... p+5 where it owns p-2 ... p+1
      (both arm64; regression inputs in `fuzz/seeds/kernel_*`). Clean: 11 minutes per target on the
      arm64 paths (1.2-2.9 million inputs each, coverage flat over the last 40-80 % of every
      run), 5 minutes per target on the plain C paths, 4 minutes per decoder target that calls
      the kernels (VC-1, WMV, MPEG-4, MPEG-2, VP9, RealVideo 1/2, DTS, TrueHD) with sanitized C;
      that pass found a VC-1 skipped picture repeating an anchor of the size before a new entry
      point (fixed: it waits for the next intra picture,
      `skipped_picture_after_a_size_change_repeats_nothing`).
- [x] CineForm (2026-12-03): there were no CFHD samples in the test media behind the earlier
      "23/23 frames exact". 28 clips encoded from our own synthetic pictures with
      the format owner's open SDK (v10.1.1, its encoder and decoder built as a tool in
      `dovo-test-media/tools/cineform-build`, clips in `dovo-test-media/cineform`): YUV 4:2:2
      10-bit at every quality, interlaced, two-frame groups (also interlaced), flat frames; RGB and
      RGBA 12-bit; Bayer; odd heights and odd lowpass widths. All bit-exact against the SDK's
      decoder (`cineform_reference_clips`; YUV against its 16-bit YUV output, RGB/RGBA against its
      13-bit output, Bayer against its raw mosaic; demosaicing is display post-processing) after
      13 root-cause fixes (lowpass DC correction and storage forms, prescale, optional tags,
      chunk skipping, interlace and group defaults, difference coding, raw bands, two-frame group
      border and temporal rounding, Bayer mosaic on 16 bits). Nine seeds in
      `fuzz/seeds/video_cineform`; 11-minute run clean. Open: uncompressed samples are refused; the
      lossless band coding is untested (the public encoder never writes it); two-frame groups exist
      only for 4:2:2; iPhone speed and memory not measured. The SDK's decoder rejects its own
      encodes unless the width is a multiple of 16 (4:2:2) or 8 (RGB), so odd widths are untested.
- [x] ATRAC3 (2026-12-03): 16 clips encoded from synthetic signals with an open encoder (tool
      only; `dovo-test-media/atrac3`, scripts in `dovo-test-media/tools`): RIFF, RealMedia and OMA;
      mono 52/66, stereo 105/132/146 and joint stereo 66/94 kbps. ATRAC3 in RIFF (format 0x0270)
      had no decoder and its frames were wrongly descrambled (the old conformance-sample test
      decoded nothing), and OMA/AA3 had no reader: both fixed (`oma.rs`). All clips match the
      comparison decoder at about 134 dB (bar 70 dB) with equal length, layout and seek timing
      (`atrac3_encoder_clips_match_reference`, `atrac3_matches_reference`); ATRAC3 references need
      a comparison decoder from release 8.1 on (older ones drop the last coded subband when it
      starts on a band edge; `bitexact.py refs --decoder`). Real seeds replace the generated one;
      new `reader_oma` target; runs of 10 and 5 minutes clean. The app opens `.at3` / `.oma` /
      `.aa3` since `code/great-bell-0902cd` (merged into v1.2-wip, 2026-12-03).
- [ ] ATRAC3 "mono" files written by the open encoder (stereo frames declared mono) are not
      handled. Open, waits for a real file (owner 2026-12-03): Sony-made files (MiniDisc, PSP,
      SonicStage, RealMedia) decode correctly, and handling one tool's quirk without a real file
      would be guesswork; when one turns up, handle it at the reader boundary.
- [x] DTS-UHD (2026-12-03): ETSI's deliverable folders for TS 103 491 (V1.1.1, 2017-04, and
      V1.2.1, 2019-05) hold only the PDF, with no attachment archive and no files embedded in the
      PDF, so there are no conformance streams to add. `fate-suite/dts/dtsx_7.1.4_24bit.dts` is a
      DTS core + DTS-HD stream, not DTS-UHD. DTS-UHD keeps its generated seeds and waits for a
      real file.
- [x] Found on the way, failing before this work too (media-gated audio reference tests), settled
      2026-12-03: Cook restarts its noise signs from each frame, so a seek reproduces the decode
      from the start; its coded spectrum matches a noise-free reference at 135 dB and the noise
      fill's power the stored decode's (the whole decode stays 33 dB from it: that decoder's one
      generator through the stream can't survive a seek). `luckynight-partial.wma` decodes every
      sample its data holds, bit-exact (the ASF packet cut by the end of the file keeps its
      payload). WMA Voice is held at its measured distance to the original decoder's two captures.
      `britannica.wmv` lands after a seek to the sample; its WMA 2 noise-filled bands still follow
      one generator through the stream, so the samples there differ after a seek.
- [ ] WMA 1/2 noise fill: restart its noise position per frame (as Cook does) so a seek
      reproduces `britannica.wmv` sample for sample, then flip its seek case to exact.

Later, on the Windows machine (needs the original decoders, which run only there):

- [ ] WMV2: a small tool that decodes through Windows Media Foundation (Microsoft's own WMV8
      decoder) and saves every picture. Then find the root cause of the 1–2 step drift in frame
      42 of `avi_wmv2_mp3_212577.AVI` (see step 2 above) and settle whether an all-skip picture
      flips the rounding mode.
- [ ] SVQ3: decode the same streams with Apple's original decoder (QuickTime 7 for Windows, from
      Apple, used only to decode our test files) and prove the B-picture chroma in the one
      2-pixel block shape. Today we keep our averaging on judgement against another decoder,
      bounded at 50 dB on those blocks and exact everywhere else.
- [ ] ATRAC3 against Sony's own decoder, if a copy can be found from an official source.

## 7. App size and speed outside the player (owner 2026-11-26)

Recommended after measuring the 2026-11-26 phone build (61 MB): Dart code 17 MB, editor fonts
8.3 MB (kept), Flutter engine 10 MB, `dovo_avplayer` 8.6 MB, editor engine 5.0 MB, whisper
3.6 MB, bundled SQLite 1.1 MB, other assets about 4 MB. Order: 7.1 first (a day, about 4–5 MB),
then 7.3 (the biggest felt speed-ups), then 7.4.

### 7.1 Quick wins: smaller, no rewrite

- [x] **Strip debug symbols from the Dart code** (done 2026-12-04): `scripts/build_phone.sh` and
      the fastlane release lanes build with `--obfuscate --split-debug-info=<dir>` and save the
      obfuscation map. Each build's Dart symbols, map, the app's dSYMs and a `build.txt` go to
      `~/Desktop/vecvel/dovo-symbols/ios-<date>-<commit>/` (`DOVO_SYMBOLS_DIR`), outside the repo;
      `flutter symbolize -d <dir>/app.ios-arm64.symbols -i <stack>` decodes a crash. Measured:
      app 63.8 → 60.4 MB (−3.4), `App.framework/App` 18.4 → 15.0 MB. Obfuscation is safe here:
      no type or class name (`runtimeType`, `Type.toString()`, enum `toString()`) feeds persisted
      data, keys, analytics or logic, only diagnostic text; the map decodes those names.
- [x] **No web player script in the iOS app** (done 2026-12-04): `media_kit` comes from the same
      upstream commit as `media_kit_video`, where hls.js is a web-only asset (−0.4 MB:
      60.4 → 60.0 MB). The iOS app links only media_kit_video's small stub plugin (no libmpv, no
      FFmpeg); its Dart code is tree-shaken from the iOS build. The libmpv player's iOS fallbacks
      (software output, hwdec copy, colour and audio-dynamics switches) were removed.
- [x] **Use the iPhone's own SQLite** instead of the bundled copy (done: `sqlite3_flutter_libs`
      removed, replaced by pure-Dart `dovo_sqlite` opening iOS system `libsqlite3`, with
      `dovo_sqlite_android` for Android).
- [x] **Remove the 1.1 Home and `DOVO_FILES_HOME`** (owner decision 2026-11-26; done on branch
      `remove-home-1-1`): the 1.1 Home
      path in `dovo_home_screen.dart`, every `filesHomeEnabled` check (about 40), the flag-off
      branches in `lib/wiring`, the flag in `dovo_features` and `dovo_editor` (now `dovo_video`), and the 1.1
      preservation and flag-off golden tests. Other flags stay. Update the AGENTS.md `main` rule.
- [x] **Tune the native engine build** (done 2026-12-04): measured 60.0 → 52.9 MB, Runner
      binary 21.9 → 15.2 MB (code 12.17 → 11.98 MB, link-edit data with the symbol table 7.1 → 0.6 MB).
      - The release `flutter build ios` (the phone build) left the Runner binary unstripped:
        6.6 MB of symbol table; only App Store archives stripped it. Release now sets
        `DEPLOYMENT_POSTPROCESSING = YES` with `STRIP_STYLE = non-global`: local symbols go, the
        exported ones stay. The default `all` also empties the export table, which drops the
        speech library's `dv_*` entry points that Dart looks up in the process image (auto captions
        would not load), for 0.1 MB more; archives now use `non-global` too. Native crash stacks
        decode with the dSYMs the phone build keeps. The App Store download was already stripped,
        so there this item saves about 0.2 MB (the flags below), not 7.
      - The engine core stays `opt-level = 3`, fat LTO, one codegen unit, `panic = "unwind"` (the C
        interface's guard needs it); the C kernels stay `-O3`. Measured on the Mac harness
        (`tool/native_codecs/run.sh bench`, 28 files, min of 5): core at `opt-level = "s"` saves
        0.9 MB of code but decodes 16 % slower in total (DNxHD 2.4×, DTS +33 %, VP8 +18 %), so it
        was rejected.
      - The engine's Swift module stays `-O` (per-frame and per-sample work runs there; `-Osize`
        saved about 0.3 MB but measured slower on audio paths) and now skips the runtime
        exclusivity checks in release as the podspec and the harness already did (the Swift
        Package build had them on). Glue and UI Swift (`dovo_library`, `dovo_documents`,
        `dovo_playback`, `dovo_platform`) builds with `-Osize`. Dead-stripping was already on.
      - The hot decode code (Rust core, C kernels) is unchanged, so decode speed is unchanged.
      - Left for after the editor engine moves into `dovo_engine`: `-Osize` for its cold
        Swift (1.8 MB of code today).

### 7.2 Structure

- [x] **Rename the engine to `dovo_engine` (owner 2026-12-06, done 2026-12-06)**:
      `packages/dovo_media_engine` → `packages/dovo_engine`, the iOS module `DovoMediaEngine` →
      `DovoEngine` (and its kernels module → `DovoEngineKernels`, the Gradle module →
      `:dovo_engine`), in one change right before the first document crate (`font`, `layout`, `pdf`)
      lands. PDF, Office, sheets and markup go into the same Rust workspace and the one library
      (`dovo_pdf_*`, `dovo_doc_*` next to `dovo_av_*`, `dovo_img_*`), never a separate document
      engine: a second Rust library would carry its own standard library and copies of `base` and
      `image`, and its symbols would clash with the first. The Rust crate names, `dovo_core.h`,
      `DovoCore.xcframework` and the `dovo_*` C symbols keep their names.
- [x] **Move the Edit hub into `dovo_features`** (done on branch `edit-hub-move`):
      `lib/edit_hub/edit_hub_screen.dart` and the UI in `lib/wiring/edit_hub_wiring.dart` →
      `dovo_features/lib/src/edit_hub/`, public through `package:dovo_features/edit_hub.dart`.
      `lib/` keeps only the wiring, and the hub no longer imports `dovo_features`' private `src/`
      files. The PDF engine's tools and saved signatures reach it through
      `editHubPdfSupportProvider`, the document actions through `editHubActionsProvider`, the
      editor's projects through the screen's callbacks.
- [ ] **One package per part of the app (owner 2026-12-03)**: 29 packages split by layer (core,
      API, UI, native) become about 14 split by what they are for: one package per media type on
      top of shared layers. Each merge only moves files: imports and path references updated (the
      rewrite kept as a script that can be re-run), the analyzer clean, every test passing, the app
      built and installed on the phone, and the old package's pubspec, podspec, lock files and
      `pubspec.yaml` entries removed in the same change. Inside a merged package the old boundaries
      stay as folder rules in `test/architecture/dependency_rules_test.dart` (`mergedPackages`; for
      example, the AI providers folder still imports no Flutter and no other Dovo code).

      Layers, top to bottom. A package imports only packages in the layers below it:

      | Layer | Packages | Holds |
      |---|---|---|
      | App shell | `dovo_features` (slimmed) | tabs, Home shell, More, settings, the Editor hub; the only place that knows several media packages and wires the ports between them |
      | Media | `dovo_video`, `dovo_photo`, `dovo_music` (later), `dovo_documents` | each media type's viewer or player screens, tools and editor; media packages never import each other |
      | Shared | `dovo_library`, `dovo_ai`, `dovo_data`, `dovo_ui_kit`, `dovo_platform` | what two or more media packages use |
      | Engine APIs | `dovo_playback` (play), `dovo_render` (produce) | the two Dart doors into the engine, named by job; each is a pure-Dart contract plus a thin native bridge |
      | Engine | `dovo_engine` | the one engine for all media: the Rust core (`base`, `av`, `image`, `ffi`, §3D) and the native layers (Swift/Metal on iOS, Kotlin on Android) that decode, play, render and encode |

      Naming (owner 2026-12-04): every package is about media, so names say the layer and the job,
      not "media"; the engine is `dovo_engine`, the one engine for all media and documents.
      No package or engine name contains "editor" once step 7 is done.

      `dovo_render` is the contract every media type uses to turn a description into pixels and
      sound: the render plan types (layers, effects, masks, transitions, text, audio mix; JSON,
      validator, diff, export and encode settings), the image recipe (crop, perspective, tone,
      colour, masks, filters, overlays, Ken Burns) and its lowering to plan layers, colour spaces,
      the face-retouch types, the fonts and text-sprite render prep, the `Engine` interface
      (preview, seek, frame, export, record, capabilities, failures), the fake engine and the
      reference renderer that the native engine is checked against pixel by pixel. It has no
      screens and no media model: the video timeline and its lowering to a plan stay in
      `dovo_video`; pages, annotations and forms stay in `dovo_documents`. Anything that turns a
      description into pixels or sound goes through it: the video and photo editors, photo
      viewing, document scan clean-up, signature clean-up, page and PDF image export, slideshows,
      and the music mix.

      Steps, in order:

      | Step | Package | Merges or moves | Status |
      |---|---|---|---|
      | 1 | `dovo_ai` | ai, ai_providers, ai_studio, transcription, whisper, face_tracking | [x] 2026-12-03 |
      | 2 | `dovo_data` | data, domain, sqlite, sqlite_android | [x] 2026-12-03 |
      | 2 | `dovo_library` | library, library_native, downloads, search | [x] 2026-12-03 |
      | 2 | `dovo_documents` | documents, pdf | [x] 2026-12-03 |
      | 3 | `dovo_playback` | rename of `dovo_player`: audio and video playback API, Picture in Picture, AirPlay, Share on Wi-Fi (no screens) | [x] 2026-12-04 |
      | 4 | shared homes | undo/redo history and editor chrome move down from the video editor (below) | [x] 2026-12-04 |
      | 5 | `dovo_photo` | new: the photo tools (§3D), the photo viewer (from `dovo_features` library/photo_viewer), the photo editor (from `dovo_editor` editor/photo and `dovo_editor_core` photo/) | [x] 2026-12-04 |
      | 6 | `dovo_render` | the engine API package renamed, plus from `dovo_editor_core`: the plan types (`render_plan`, plan JSON, validator, diff, ranges, export, encode and bitrate settings, sprite requests), `color` with the LUT formats, the photo recipe (`photo`) with its lowering (`lowering_photo_clip`, `lowering_beauty`), `beauty`, the generic values (`time`, `ids`, canvas and geometry math, the text layout spec, the media ports), and `dovo_editor_fonts` | [x] 2026-12-04 |
      | 6 | `dovo_video` | `dovo_editor`, the rest of `dovo_editor_core` (model, ops, session, eval, validate, store, formats, codec, and the timeline-to-plan lowering: compiler, `plan_memo`, `lowering_visual`, `lowering_text`, `lowering_transitions`, `lowering_audio`), and the video player screens from `dovo_features` player/. The generic file helpers `dovo_photo` used from the core's `store` are already in `dovo_data` (files barrel). `dovo_editor_core` goes away. Player screens deferred (below) | [x] 2026-12-04 |
      | 7 | `dovo_engine` | the editor engine plugin folds in: its native rendering (iOS Swift/Metal ≈ 30k lines, Android Kotlin ≈ 68k lines) moves under the engine's `apple/Render/` and `android/` layers (Kotlin package `com.vecvel.dovo.engine.render`); its thin Pigeon bridge and Dart glue (`MobileRenderEngine`, `lib/bridge.dart`) move into `dovo_render`, which becomes a plugin built like `dovo_playback` (`DovoRenderPlugin`, `com.vecvel.dovo.render`). `origin/v1.2-android` had no unmerged work for it; moved in one commit | [x] 2026-12-04 |
      | later | `dovo_music` | music player screens and the audio editor; its mix renders through `dovo_render` | [ ] |
      | stay apart | secure_keys, diarization, player_mpv | below | |

      - `dovo_platform` merges nothing; it stays the home of OS services.
      - Step 5 kept the photo recipe (model, codec, lowering) in `dovo_editor_core` beside the render
        plan; `dovo_photo` holds the `.dvphoto` document, its history and store, the screens and the
        tools. Step 6 moves the recipe and the plan down to `dovo_render` together, never into
        `dovo_video`.
      - Step 6 (`dovo_render`, done): the dependency is inverted, so the core depends on
        `dovo_render` through its pure barrels (`plan.dart`, `photo.dart`, `beauty.dart`), and
        `dovo_render` never imports the core, an editor, a media package or the app shell (rules 3
        and 25). Everything that reads the video model stays with the core for `dovo_video`: the
        compiler and its lowering stages, `plan_memo`, transients, z-order, the asset resolver, the
        export compile and plan sync (now in `dovo_video`). Video-model types (`VisualProps`,
        `Transform2D`, `TextStyleSpec`, `ProjectSettings`, `MediaAsset`, `MediaPool`) stay too;
        their generic parts (canvas values, `TextAlignH`, `Opt`, the media ports) went down.
        `dovo_photo` and `dovo_render` no longer depend on the core.
      - Step 6 (`dovo_video`, done): `dovo_editor` became `dovo_video` (`lib/editor.dart`), and
        `dovo_editor_core` became its core folder: `lib/src/core/` with the barrels in `lib/core/`,
        tests in `test/core/`, tools and the benchmark in `tool/core/`, the schemas in `schema/`.
        The core folder stays pure Dart (rule 2, checked as an area of `dovo_video` by the
        architecture test and by `test/core/purity_test.dart`). Before the merge, the timeline half
        of Auto captions (pipeline, segmentation, the timeline view, the job service and its
        testing barrel) moved from `dovo_ai` to `dovo_video` (`lib/captions.dart`), so `dovo_ai`
        no longer depends on the core; `dovo_ai` keeps the speech runtime, the models and their
        contracts. The engine example's preset test now takes `dovo_video` for the core.
      - Deferred: the video player screens stay in `dovo_features` player/ (open item below).
      - Media packages below the app shell (done 2026-12-04): `dovo_video` no longer depends on
        `dovo_features`. The page chrome went to `dovo_ui_kit` (`dovo_page_chrome.dart`: top bar,
        section header, grouped rows, inline empty state, the frame scope, top-inset sliver and
        scroll view, the status-bar fade; `LeadingSpaceTrim`); `DovoLibraryFrame` went to
        `dovo_platform` beside `DovoTitleBar`, which it draws on desktop windows.
        `DovoRefreshOnReturn` (it watches the tab shell) stays in the app shell. The storage
        contributor contract went to `dovo_data` (`StorageContributor` and its value types;
        `dovo_data` has no Riverpod, so `storageContributorsProvider` stays with the Storage
        screen and `dovo_video` lists its rows in `editorStorageContributorsProvider`, joined by
        the app root's `lib/wiring/storage_wiring.dart`). `formatDataSize` went from
        `dovo_library` down to `dovo_data`'s domain folder (rule 29 keeps `dovo_video` off
        `dovo_library`). The MP4 rewrap port went to `dovo_data`'s files folder (pure Dart with
        `dart:io`; the editor reaches neither `dovo_library` nor the `dovo_playback` plugin);
        the library and the editor each read it from their own provider, which
        `lib/wiring/media_rewrap_wiring.dart` fills with the same port. The `chrome.dart`,
        `storage.dart` and `media_rewrap.dart` entry points are gone. Rule S
        (`test/architecture/dependency_rules_test.dart`): only the app root uses `dovo_features`;
        no media package (video, photo, documents, music) and no other package depends on or
        imports it.
      - [ ] **The shared player screen moves when `dovo_music` arrives.** The player screen
        (`dovo_features` `lib/src/player/`, `DovoPlayerScreen`, about 7.7k lines) plays audio and
        video and is wired to app-shell parts: `PlayerController`, the queue, the diagnostics
        overlay, Share on Wi-Fi, resume frames and link save; about 15 app-shell files import it.
        It stays in the app shell for now. When `dovo_music` arrives, first the player controller,
        the queue and the shared player chrome go down to the shared layer, then the video
        screens go to `dovo_video` and the audio screens to `dovo_music`, with the app shell
        reaching them through routes.
      - Step 7 (`dovo_engine`, done): the render layer's code lives in the engine
        (`apple/Render/`: audio, composition, compositor with the Core Image kernels, export,
        media jobs, plan, platform services, preview, recording, render preview;
        `android/src/{main,test,androidTest}/kotlin/com/vecvel/dovo/engine/render/` with the
        shaders, the JNI shim and the resources) and builds there: on iOS in the `DovoEngine`
        target (same -O and release flags as the rest of the engine; the prebuilt kernels and the
        privacy reasons ship in the engine's resource bundle), on Android in the engine's own
        Gradle module `:dovo_engine`. [x] 2026-12-04: engine-owned value types
        (`EngineValues.swift`, `core/EngineValues.kt`) replace the Pigeon messages, and Flutter's
        textures, event sink, views and errors sit behind engine protocols the plugin implements;
        `dovo_render` keeps only `Classes/Glue/` and the Kotlin `glue/` and `pigeon/`, which convert
        at the channel (the Android module's first compile and test run is the Windows lane's).
        The plugin's example host (`dovo_render/example`) runs the native test
        suites of both; the render API's fixtures and the engine's media fixtures are one tree
        (`dovo_render/test_fixtures`).
      - Engine end state: two Dart doors (`dovo_playback`, `dovo_render`) over one engine
        (`dovo_engine`). Rendering needs decoding and playback needs rendering (subtitles, HDR
        tone mapping), and both use the Rust core's containers, codecs and NEON kernels, so a
        separate render engine package would copy that or depend on it. As the compositing and
        export work moves into the Rust core, the Swift and Kotlin render layers thin out.
      - The Home's photo and video tabs stay in `dovo_library` (browsing covers every media type);
        opening an item goes to the media package through a route.
      - `dovo_secure_keys` stays its own package: only the app root may import the key store and
        the editor never may (AI rules 11 and 12); inside `dovo_platform`, which the editor uses, the
        editor could reach it.
      - `dovo_diarization` joins `dovo_ai` when S6 wires it into the app: it brings sherpa-onnx
        (about +26 MB on iOS), which no app code reaches today, and merging it now would link it in.
      - `dovo_player_mpv` is deleted when Android plays through the Rust engine.

- [ ] **No exceptions between media packages (owner 2026-12-03)**. What one media type needs from
      another goes down a layer or through a port; no media package imports another.
      - A photo shown in a video: the image recipe (crop, adjustments, masks, filters) is the image
        engine's input, as the render plan is the video engine's, so its types live with the image
        engine's Dart API. `dovo_photo` builds recipes (and keeps the document, history, storage,
        screens and tools); `dovo_video` reads the recipe on an image clip and has the engine render
        it. VED-14 and VED-15 (`photo_bridge_commands`, `lowering_photo_clip`) are written this way.
      - Actions across media ("Add to video project", "Edit in photo editor", "Use as soundtrack"):
        each media package declares what it needs as a small port or callback, and the app shell
        wires them (the D-28 pattern).
      - A mixed-media product (slideshow, montage) composes through the engine's types inside the
        package that owns it, or gets its own media-level package; it never imports another media
        package.
      - Architecture rule: a media package imports only shared and engine packages; only the app
        shell imports media packages.

- [ ] **Nothing written twice (owner 2026-12-03)**. Every shared kind of thing has one home, and
      the tests make a second copy fail:

      | Kind | Home |
      |---|---|
      | Visual components without logic (buttons, sheets, sliders, picker looks, progress, empty states) | `dovo_ui_kit` |
      | Editor chrome every editor uses (tool tray, adjustment panel, before/after compare, crop overlay, export sheet layout) | `dovo_ui_kit`, editor folder |
      | Undo/redo and the command pattern | `dovo_data`, history folder (pure Dart) |
      | Files and flows over files (file and photo pickers, import, save to library, recents) | `dovo_library` |
      | OS services (system share sheet, open in, sleep, orientation) | `dovo_platform` |
      | Encoding, decoding, image operations, thumbnails | `dovo_engine` |
      | Consent sheets and AI calls | `dovo_ai` |

      - Shared code takes descriptions, never media checks: the export sheet gets its formats,
        options and preview from the media package; no "if photo / if video" in shared code, so a new
        media type plugs in without editing it.
      - Single owners in the architecture test, as rules 14 and 28 already do: only
        `dovo_platform` calls the OS share and open-in APIs, only `dovo_library` opens file and photo
        pickers, only the engine encodes and decodes, and media packages define no sheet or picker
        base widgets of their own.
      - Promote, never copy: when a second package needs something that lives in one package, it
        moves down to the shared layer in that change and the original goes.
      - Duplicate check (`test/architecture/duplicate_code_test.dart`, our own tool): Dart
        declarations are normalised (comments, whitespace, names of locals) and hashed; the same
        block of 15 or more lines in two places fails the test. The 53 copies it found when it
        arrived were all moved to one home on 2026-12-03; there is no allow-list.

### 7.3 Dart code to move to native (faster, less battery)

- [ ] **File hashing (SHA-256)** with the system's hardware SHA instead of the Dart `crypto`
      package, through one shared native call that streams the file: imported files
      (`dovo_library` `import_copier.dart`), the media scanner (`dovo_data` `media_identity.dart`),
      speech-model downloads (`dovo_transcription` `model_file_checks.dart`), editor media
      fingerprints (`dovo_video` core `fingerprint.dart`, `media_asset.dart`), fonts
      (`font_library_store.dart`), link save and resume frames (`dovo_features`). About 10×
      faster on large files. Small in-memory hashes (AI request payloads, schema ids) can stay in
      Dart.
- [ ] **Timeline waveforms** (`dovo_video` `waveform_cache.dart`): NEON min/max per pixel column
      over the decoded audio, done where the audio is decoded. Long audio opens noticeably faster.
- [ ] **zlib for editor sprite files** (`dovo_render` `zlib_stream.dart`, a pure-Dart
      inflate/deflate): the system zlib on device, keeping the pure-Dart one only where `dart:io`
      isn't available (the contract package's tests). About 5–10× faster render prep.

### 7.4 Later

- [ ] **Speaker labels (diarization)** (`dovo_diarization` `diarization_core.dart`): the vector
      maths (cosine similarity, clustering) in C with NEON. Several times faster on long recordings.
- [ ] **Imported signature clean-up** (`dovo_documents` `signature_image.dart`): pixel loops on the
      system image library or NEON. Instant even on large photos.
- [ ] Not worth moving (run once, or wait on disk or network): LUT and subtitle parsing, media and
      document inspection, speed-test byte handling.

### 7.5 Size budget: at most 85 MB through 1.3 (owner 2026-11-26, clarified 2026-12-04)

Today 44.9 MB (phone release build, 2026-12-04, after the 7.1 quick wins and the text fonts
moving to downloads; it was 63.8 MB that morning). Remaining planned work through 1.3 would reach about 82–92 MB without
mitigations: remaining engine work +3–5, S6 +27–28 (the stock sherpa-onnx runtime alone +26),
S7 +1–2, S8 +3–5, S9 +1–3, S10 +1–2, 1.3 camera/scan/OCR/QR +2–4. The owner's budget is a ceiling:
**at most 85 MB**, and smaller is always better (staying near today's size, or going below it, is
the aim; there is no lower bound to fill). How we stay under it:

- [ ] **Speaker labels on Core ML instead of the bundled sherpa-onnx runtime on iOS** (saves about
      25 MB, the biggest lever). A spike at the start of resuming S6: convert the pyannote
      segmentation 3.0 and TitaNet-small models to Core ML (`coremltools`, an owner-approved build
      tool download), run them with the system's Core ML, and compare segments and speaker
      clusters with the sherpa-onnx output on the synthetic set (same speakers, boundaries within
      a tolerance). Go: AIS-45 uses Core ML on iOS and the `sherpa_onnx` package leaves the iOS
      build; Android keeps its own path (its feature-module plan). No-go: report the size and
      what failed before S6 goes on. The models still download after consent, never bundled.
- [x] **The quick wins in 7.1** (done 2026-12-04): Dart symbols stripped and obfuscated (−3.4 MB),
      the web player script out (−0.4 MB), the Runner binary stripped and the native flags tuned
      (−7.1 MB): 63.8 → 52.9 MB. System SQLite on iOS was already done.
- [x] **Text fonts download on demand** (owner 2026-12-04, done 2026-12-04): only Figtree (the
      default content font, Regular and Bold, 115 KB) ships; the nine other content fonts and the
      13 Noto script fonts download the first time they are shown, picked or needed, from their
      upstream repositories at pinned commits with size and SHA-256 checked (dovo_render's font
      catalog, `ContentFontStore` in dovo_video over dovo_data's shared downloader), into
      Application Support. Export makes the project's fonts ready first and fails with a clear
      message rather than substituting. Script text falls back to the system fonts until its Noto
      family is downloaded. Measured (clean release build, same defines): Runner.app 63.8 → 55.6 MB
      (63,846,352 → 55,557,666 B, −8.29 MB; zipped 26,065,754 → 22,139,499 B, −3.93 MB);
      `flutter_assets/packages/dovo_render` 8,476 → 208 KB.
- [ ] **Models stay downloads after consent** (speech, speakers, beauty): never in the bundle.
- [ ] **Cleanup every round** (AGENTS.md): replaced code, assets and dependencies leave in the
      same change.
- [ ] **A size line in every slice's release candidate (S<n>-R)**: record the app size of the
      clean release build next to the previous candidate's; growth beyond the slice's estimate
      above, or a total over 85 MB, is a defect to fix before the gate closes.

## 8. Best in class: their whole product as our features (owner 2026-11-26)

The leading open-source players and media libraries carry 20+ years of fixes for damaged files,
encoder quirks, streaming and subtitles. Under the standing study approval (AGENTS.md) we read how
they handle each case, then write our own code in our own design: one shared layer where they
scatter per-codec code, native SIMD from the start, built for the iPhone. Never copied, no
third-party names in source or commits.

Every area keeps a **scorecard against the reference on the owner's iPhone 17 Pro**, so "better"
is measured: files bit-exact, damaged files played as far as the reference plays them, time to
first picture and stalls, subtitle frames matching the reference renderer, battery and memory on
the same file side by side. Each area ends with its scorecard in `NATIVE_ENGINE.md`.

Order: 8.1 → 8.2 → 8.3 → 8.4, after the agents running now (readers, Opus, VP3.0). The owner picks
which lanes start.

### 8.1 Recovery layer: damaged and strange files

- [ ] **One shared recovery layer** for every reader and decoder: resync on the next valid packet
      or start code, skip bad packets, rebuild missing or broken indexes (AVI, MP4, MKV, ASF), keep
      timestamps continuous across gaps.
- [ ] **Error concealment in the video decoders**: damaged blocks filled from the previous picture
      and neighbouring motion, as the reference does; play on wherever the reference plays on and
      show what it shows (today we match only up to the first damage, e.g. ttm1.avi, the .k3g
      sample, rtvc1, nokia_n90).
- [ ] **Audio concealment**: a lost or broken frame becomes a faded repeat or silence, never a
      stop or a click.
- [ ] **Truncated and still-growing files**: play what is there (an interrupted download, a
      recording in progress), with seeking inside the part that exists.
- [ ] **Encoder quirk table**: every quirk the reference detects (by encoder build string, FourCC,
      header pattern) recorded once and applied by our decoders.
- [ ] **Fuzzing on every build**: the harness `fuzz` mode over the whole corpus, no crash, no hang,
      bounded memory.
- [ ] Scorecard: damaged-file corpus (public damaged samples plus our own truncated and bit-flipped
      copies), frames shown versus the reference.

### 8.2 Subtitles

- [ ] **Full styled subtitles (ASS/SSA)**: every override tag, karaoke, positioning, rotation,
      clipping, drawings, embedded fonts, collision handling; our own renderer replaces the library
      one step by step (Step 6 plan).
- [ ] **Text shaping for every script**: right-to-left, Arabic joining, Indic, Thai, CJK vertical,
      emoji, font fallback.
- [ ] **Bitmap subtitles**: Blu-ray PGS, DVD VobSub, DVB subtitles and teletext, with correct
      palettes, cropping and timing.
- [ ] **Closed captions**: CEA-608/708 from the video stream, WebVTT and TTML styling.
- [ ] **Drawn on the GPU with the video**: sharp at any size and zoom, HDR-aware brightness, no
      extra copy per frame.
- [ ] **One subtitle model shared with the editor**, so any subtitle the player shows can be
      edited and exported.
- [ ] Scorecard: rendered frames against the reference renderer on a styled-subtitle corpus; CPU and
      GPU time per frame.

### 8.3 Streaming and network

- [ ] **HLS and DASH**: live and on demand, quality switching on measured bandwidth, low-latency
      modes, encrypted streams where the format allows (never DRM circumvention).
- [ ] **RTSP/RTP, RTMP, SRT and plain HTTP**: reconnect and resume after a drop, range requests,
      redirects.
- [ ] **Network shares**: SMB, NFS, WebDAV, UPnP/DLNA browsing and playback, alongside Share on
      Wi-Fi.
- [ ] **Network cache**: read-ahead sized to the network, seek without re-downloading what is
      cached, start from the cache on a flaky connection.
- [ ] **Built on the system networking**: the iPhone's network path handling (Wi-Fi to cellular
      hand-off, low-data mode), no bundled network stack.
- [ ] Scorecard: time to first picture, stalls per hour and quality switches on a throttled
      network profile set, against the reference.

### 8.4 Formats: everything they play

- [ ] **Their full codec and container list** compared with ours; every missing one gets a line
      here with its sample set (the step 4 formats-video and formats-audio work starts from it).
- [ ] **Native SIMD and threading from the start** for each new decoder, and fast seeking built into
      every reader.
- [ ] **VP3.0** stays open until a description or a working decoder to learn from turns up (the
      research agent's result decides).
- [ ] Scorecard: files bit-exact against the reference over the full corpus, decode speed per file.
