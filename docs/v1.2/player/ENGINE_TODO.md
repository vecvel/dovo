# Native engine: to do

Open work for the iOS native engine, written down so nothing is dropped. Tick an item only once
it is done *and* verified (tested, not just compiled). Details of what each part does live in
[NATIVE_ENGINE.md](NATIVE_ENGINE.md).

Started 2026-11-25.

## Status, 2026-11-25 (late)

On `v1.2-wip` and on the owner's phone: the eight gap merges; step 6 (no libmpv on iOS, native
settings, single video pipeline, dav1d, link streaming); `gap-fixes-2` and `reader-fixes`
(AirPlay text subtitles as WebVTT, cast format changes, subtitle index and link look-back,
seekable cast playlists, MPEG-PS video, TS past 13 h, GOP-sized grid); playback fixes (continuous
audio timeline, AVPlayer relink, plain-HTTP links); UI rounds 4–6. Details per item are in
NATIVE_ENGINE.md. Everything is compile- and harness-checked only until the test pass.

### Branches not merged yet

| Branch | State | Open |
|---|---|---|
| `neon-kernels` | Paused | Clean speed run and iOS typecheck; VP9 10-bit transforms; WMV 8x4/4x8, mspel MC and loop filter; MPEG-4 quarter-pel and bilinear MC; MPEG-2 MC; X8 deblock; DTS LFE; TrueHD multichannel kernel measurement; frame, tile and row threading |
| `robustness` | Paused mid-concealment; fixes not compiled | Gates; corpus after-numbers; fuzz finds in TrueHD decode, MP4 init, Ogg seek/next packet, MKV element walk; real fuzz budgets and ASan; concealment; oracle mismatches (DTS in MKV, VC-1, MPEG-2 fields, WMA Pro, MS-MPEG-4 v3, VP9 4:4:0/12-bit, MJPEG fields); one frame short at the end of `dovi-p7.ts` |
| `formats-audio` | Paused, not compiled | TTA and DSD written; AMR, APE, WavPack, Musepack, AC-4, MPEG-H to do |
| `formats-real` | Paused, not compiled | Reader written; RealVideo 1–4, Cook, ATRAC3, Sipro, RealAudio decoders to do |
| `formats-video` | Paused, not compiled | Cinepak, MS Video-1/RLE, Apple classics written; DV, Indeo, SVQ1/3, DNxHD, FFV1, HuffYUV, Ut Video, Bink, Smacker to do |
| `formats-containers` | Paused, not compiled | Sidecar subtitles, WebVTT/TTML/tx3g, file types written; MXF, WTV/DVR-MS, raw streams, 3GP checks to do |

### Blu-ray and DVD discs (branch `bluray`, 2026-11-26, not merged)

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
- [ ] Secondary subtitles; stats overlay replacing raw mpv properties on iOS.
- [ ] Dolby Vision on the single pipeline (verify on the phone first).
- [ ] Automated simulator tests; battery and frame-timing traces of the single pipeline.
- [ ] Apple TV test of every AirPlay change.
- [ ] WebVTT renditions keep SSA/ASS colours (WebVTT CSS classes).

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

1. [ ] `robustness`: parser fixes first, so every later reader inherits the checks.
2. [ ] `gap-fixes-2`: pipeline and AirPlay changes before the new decoders register.
3. [ ] `neon-kernels`: inner loops of the existing decoders.
4. [ ] `formats-containers`: new readers and codec IDs that the codec branches route to.
5. [ ] `formats-audio`, then `formats-video`, then `formats-real`.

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
- [ ] Run the robustness corpus and fuzzer again over the merged result, so the new readers and
      decoders get the same treatment as the old ones.
- [ ] Push `v1.2-wip`. Merge into `main` only after the test pass (section 3).

### Paused format branches (2026-11-25)

Paused to free the Mac. Each is pushed as a work-in-progress commit and has **not been compiled
yet**. Resume each one by building the harness first, then continuing the list below.

- [ ] `formats-audio`: the standalone audio reader (tags, cover art, seeking), TTA, and DSD
      (DSF/DFF with DST and our own DSD-to-PCM filter) are written. AMR, APE, WavPack,
      Musepack, AC-4 and MPEG-H are stubs. Next steps are in
      `docs/v1.2/player/formats-audio-STATUS.md` on that branch.
- [ ] `formats-real`: the RealMedia reader and headers are written, plus the RealVideo 1/2 tables
      and table generators. The decoders (RV10–RV40, Cook, ATRAC3, Sipro, RealAudio 14.4/28.8)
      are stubs.
- [ ] `formats-video`: Cinepak, MS Video-1/RLE, the Apple classic codecs (RLE, SMC, RPZA) and a
      shared decoded-frame output are written. DV, Indeo 3/4/5, SVQ1/3, DNxHD/HR, FFV1,
      HuffYUV, Ut Video, Bink and Smacker are not started.
- [ ] `formats-containers`: sidecar subtitles (SRT, VTT, ASS, MicroDVD, SubViewer, SAMI, TTML,
      LRC, SBV, MPL2, TMPlayer), WebVTT/TTML/tx3g in MP4 and MKV, the file types in Info.plist,
      and the Dart routing and library classification are written. MXF, WTV/DVR-MS, the raw
      elementary-stream readers and 3GP checks are not started.

## 3. Test pass (one pass, after the merge)

- [ ] DTS core, DTS-HD MA and TrueHD bit-exact regressions.
- [ ] Every decoder against the oracle on the test media in
      `~/Desktop/vecvel/dovo-test-media` (bit-exact where integer-defined, PSNR/SNR otherwise).
- [ ] Every reader against ffprobe: track detection, packet counts and timestamps.
- [ ] Robustness corpus: no crash, hang or memory blow-up; the fuzz budget finds nothing new.
- [ ] Speed against mpv on the iPhone with the same files: CPU, dropped frames and battery, for
      a 4K high-bitrate VP9 file, a 1080i VC-1 file and a high-bitrate MPEG-4 ASP file. Wherever
      mpv is still faster, tune the kernels or threading and measure again.
- [ ] Simulator check (iPhone 17 Pro only), then install on the phone with `devicectl`.
- [ ] AirPlay on the owner's Apple TV: every container and every subtitle kind, burned in.
- [ ] Play the owner's own library and log every file that fails.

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
- [ ] Secondary subtitles and raw mpv properties have no native equivalent (they did nothing
      useful on iOS before either); decide whether the UI hides them on iOS.
- [x] App size: 85.6 MB before, about 64 MB after (release build).
- [ ] Device test: every container, links with headers, audio-only files, each setting, AV1 on an
      older iPhone (dav1d) and on the 17 (hardware).

## 5. Known gaps to keep an eye on

- [ ] Mid-stream format change on the software path: fixed on `gap-fixes-2`, still to be
      verified on device.
- [ ] AirPlay burn-in of VobSub, DVB and teletext, and casting non-Matroska files: fixed on
      `gap-fixes-2`, still to be verified on the Apple TV.
- [ ] Every new format from section 2 is compile-checked only until the test pass.
