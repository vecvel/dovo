# Native engine: to do

Open work for the iOS native engine, written down so nothing is dropped. Tick an item only once
it is done *and* verified (tested, not just compiled). Details of what each part does live in
[NATIVE_ENGINE.md](NATIVE_ENGINE.md).

Started 2026-11-25.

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

## 4. Step 6: iOS without libmpv/FFmpeg (after the test pass)

- [ ] Routing never picks mpv on iOS, and links with headers go through `HttpByteSource`.
- [ ] Audio-only files play on the native path.
- [ ] Move the remaining media_kit uses off iOS (player controller, picture, video viewport,
      subtitle layer, selection actions, frame grabber).
- [ ] Remove `media_kit_libs_ios_video` from the iOS build only; Android, macOS and Windows
      keep their libs.
- [ ] dav1d as a standalone AV1 decoder for iPhones without hardware AV1, credited on Licences.
- [ ] Drop the mpv/FFmpeg/libass entries from the iOS Licences screen.
- [ ] Measure the app size before and after.
- [ ] Remove each codec's mpv fallback only after that codec passes the test pass.

## 5. Known gaps to keep an eye on

- [ ] Mid-stream format change on the software path: fixed on `gap-fixes-2`, still to be
      verified on device.
- [ ] AirPlay burn-in of VobSub, DVB and teletext, and casting non-Matroska files: fixed on
      `gap-fixes-2`, still to be verified on the Apple TV.
- [ ] Every new format from section 2 is compile-checked only until the test pass.
