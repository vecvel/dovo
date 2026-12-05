# Hybrid player (iOS) — build plan

Owner decision 2026-11-23: the player becomes a hybrid on iOS for speed, battery, heat and native
features. **AVPlayer** plays everything iOS plays itself (MP4, MOV, M4V, M4A, MP3, AAC, WAV, CAF,
HLS `.m3u8` and http(s) streams of those). It brings Picture in Picture, AirPlay of the video,
HDR / Dolby Vision and hardware decoding. **libmpv** (media_kit, unchanged) plays everything else:
MKV, AVI, WebM, FLV, WMV, RTSP, RTMP and files with codecs AVFoundation refuses. iOS only for now:
other platforms keep `MpvPlaybackEngine` alone. Versions stay `1.0.0+1`. No new third-party
dependencies: AVFoundation, AVKit and MediaPlayer only.

## Contract (fixed, already generated)

- Package `packages/dovo_playback` (Dovo's player for audio and video; its iOS side is a plugin,
  `pluginClass: DovoPlaybackPlugin`, over the `DovoMediaEngine` Swift package).
- Pigeon surface: `pigeons/avplayer_api.dart` → `lib/src/platform/pigeon/avplayer_api.g.dart` and
  `ios/Classes/Glue/AvPlayerApi.g.swift`. Read the conventions at the top of the Pigeon file.
  Change the contract only together with both sides, and regenerate with
  `dart run pigeon --input pigeons/avplayer_api.dart`.
- Platform views: `dovo/avplayer_surface` (creation params `{playerId: int, gravity: String}`),
  `dovo/airplay_button` (creation params `{tint: int}`).
- Dart widgets exported by `package:dovo_playback/dovo_playback.dart`:
  `AvPlayerSurface({required int playerId, String gravity = 'aspect'})` (a `UiKitView`) and
  `AirPlayButton({Color tint})` (a `UiKitView`, 44×44).
- Engine types in `dovo_playback` (HYB-02):
  - `enum PlaybackEngineKind { mpv, avPlayer }`.
  - `final class AvVideoHandle { final int playerId; }`. `PlaybackEngine.videoController`
    returns it while AVPlayer plays, and media_kit's `VideoController` while libmpv plays.
  - `PlayerSnapshot` (dovo_domain) gains `engineKind`, `pipPossible`, `pipActive`,
    `airPlayActive`, `airPlayRouteName`. All have defaults (`mpv`, false, false, false, null),
    so every existing constructor call keeps compiling.
  - `PlaybackEngine` gains `startPictureInPicture()`, `stopPictureInPicture()` and
    `setAutoPictureInPicture(bool)`. These are no-ops in `MpvPlaybackEngine` and
    `FakePlaybackEngine`; the fake records them.

## Tickets

### HYB-01 · Native AVPlayer plugin (iOS lane)

`packages/dovo_playback/**` (generated files excepted). The package needs:

- **Packaging:** Swift package (`ios/dovo_playback/Package.swift`) at iOS 15.0; frameworks
  AVFoundation, AVKit and MediaPlayer; its own privacy manifest.
- **Plugin class:** `DovoPlaybackPlugin` registers the host API, the flutter API and both
  platform-view factories.
- **`AvPlayerSession`**, one per id. It owns:
  - an `AVPlayer` with `automaticallyWaitsToMinimizeStalling`;
  - a `preventsDisplaySleepDuringVideoPlayback` policy;
  - KVO on status, `timeControlStatus`, rate, presentation size, loaded ranges and
    `isExternalPlaybackActive`;
  - a 250 ms periodic time observer while playing;
  - an end-of-item notification and failure / stall notifications.

  It pushes `AvStateMsg` through `AvPlayerFlutterApi`, maps errors to `errorCode` (`unsupported`
  when the asset isn't playable or its tracks fail to decode), and reads tracks from the asset's
  media-selection groups (audible, legible) and selects them through the same groups. It also
  handles:
  - `stepFrames` via `AVPlayerItem.step(byCount:)`;
  - `snapshot` via `AVPlayerItemVideoOutput` → PNG;
  - `setGravity` on the layer;
  - `setControlsInset`: while the player's controls cover the bottom of the screen, the native
    engine's subtitles move up by as much as the controls cover of the picture, over the
    controls' fade, and drop back when they hide (the picture in portrait ends above them, so
    nothing moves there);
  - captions: an `AVPlayerItemLegibleOutput` with `suppressesPlayerRendering` takes them over from
    iOS while the picture shows in the app, and `AvCaptionRenderer` draws its attributed strings
    (styled as AVPlayerLayer would, the user's caption style included) into the surface's
    subtitle layer, so they lift with the controls like the native engine's. The output follows
    the item's media selection (the chosen track, Off, forced subtitles). In Picture in Picture
    and on AirPlay or a cable the output is removed and iOS draws them, since the PiP window and
    the external screen show the player's own rendering;
  - `allowsExternalPlayback` set to true by default.
- **`canPlay`:** `AVURLAsset` loads `isPlayable`, `hasProtectedContent` and its tracks with
  `loadValuesAsynchronously`. It is playable only if playable, not protected, and with at least
  one track. A 4 s timeout counts as not playable.
- **Surface view:** a UIView whose layer is an `AVPlayerLayer` bound to the session's player,
  black background. When attached, the session creates an `AVPictureInPictureController` for it
  (`isPictureInPictureSupported`). The session handles:
  - `canStartPictureInPictureAutomaticallyFromInline` follows `setAutoPip`;
  - the delegate updates `pipActive` and `pipPossible`;
  - restoring the UI from PiP is a no-op that completes `true`;
  - detaching a surface keeps the player alive (PiP keeps playing).
- **AirPlay button:** an `AVRoutePickerView` with `activeTintColor` = the theme red,
  `tintColor` = the tint param, and `prioritizesVideoDevices = true`.
- **Audio session:** on play, category `.playback` with mode `.moviePlayback`, set active (PiP
  and background need it). Don't deactivate it on pause. The app's existing Now Playing channel
  (`ios/Runner/AppDelegate.swift`) keeps owning the lock-screen card; the plugin doesn't touch
  `MPNowPlayingInfoCenter`.
- **Threads:** every UIKit and AVFoundation call on the main thread; replies on the main thread.
- **Logging:** nothing with a URL, a path or a title (rule 30).
- **Wiring:**
  - Add the package to the app's `pubspec.yaml`.
  - Register it in `test/architecture/dependency_rules_test.dart` like `dovo_secure_keys`, with
    one rule: it depends on no `dovo_*` package, and only `dovo_playback` and the app root import
    it.
  - Add `test/pigeon_regeneration_test.dart` like dovo_secure_keys'.
- **Done:** `flutter build ios --simulator --debug` with `--dart-define=DOVO_EDITOR=true
  --dart-define=DOVO_FILES_HOME=true` passes, and the package analyzes clean.

### HYB-02 · Hybrid engine (Dart lane)

Owns these `packages/dovo_playback` files: `av_player_engine.dart`, `hybrid_playback_engine.dart`,
`engine_route.dart`, the exports, the tests, plus the `PlayerSnapshot` and `PlaybackEngine`
additions above (with `FakePlaybackEngine` and `MpvPlaybackEngine` updated). Add `dovo_playback`
as a path dependency of dovo_playback.

- **`AvPlayerEngine implements PlaybackEngine`** over an injectable `AvPlayerHost` interface
  (the real one wraps `AvPlayerHostApi` plus `AvPlayerFlutterApi.setUp`; tests use a fake). It:
  - maps `AvStateMsg` to `PlayerSnapshot` and errors to `PlayerError`;
  - maps volume 0–300 % to 0–1;
  - implements the A-B loop in Dart (seek back to A when the position passes B);
  - plays a local file as a `file://` URL;
  - throws nothing for unsupported features, which go to the hybrid's handoff instead.
- **`HybridPlaybackEngine implements PlaybackEngine`** (iOS):
  - **Routing (`engine_route.dart`, pure and tested):** AVPlayer when the extension or URL is in
    the allowlist above *and* `canPlay` says playable. Otherwise libmpv. Streams by URL path
    extension; HLS (`.m3u8`) goes to AVPlayer; RTSP, RTMP and unknown schemes go to libmpv.
  - **Delegation:** every call goes to the active engine; `snapshots` and `errors` merge into one
    stream that always reflects the active engine; `videoController` returns the active
    engine's handle.
  - **Handoff to libmpv at the current position** (and play state, speed, volume, tracks where
    the ids map), when:
    - AVPlayer reports `unsupported` or `decode` while loading;
    - AVPlayer plays at a rate other than the one asked for (the item caps it: fallback `rate`),
      or the speed is outside AVPlayer's 0.25x–4x;
    - or the user asks for a libmpv-only feature: `setVideoAdjust` other than neutral,
      `setDeinterlace(true)`, `setAudioFilters` other than none, a non-zero audio or subtitle
      delay, `addSubtitleFile`, a secondary subtitle track, software decoding
      (`setHwdec(HwdecMode.no)`; the automatic modes stay on AVPlayer, which decodes in hardware),
      a volume over 100 %, a subtitle style other than the default while a subtitle shows, or
      `setProperty` / `command` (raw mpv).
    - A seek made while AVPlayer still loads is held and sent once the item is ready; a handoff
      in between starts libmpv there.
  - **Live settings (PLS-02):** every snapshot carries the settings as asked for (speed, volume,
    mute, colors, audio filter, delays, view transform, subtitle style), so the Settings and ⋯
    sheets show a change at once, on either engine and during a handoff.
  - **Viewport (PLS-02):** Settings' aspect ratio and zoom are drawn by the viewport for both
    engines (a ratio boxes the surface; AVPlayer's gravity is `fill` inside the box). libmpv's
    software output on iOS has no video equalizer and the bundled libavfilter has no `eq`/`hue`,
    so the viewport draws the color adjustments over libmpv's picture there (a color matrix;
    gamma is a straight-line fit). The equalizer is a chain of libavfilter `equalizer` filters
    (the only audio filter the iOS/macOS builds carry); night mode and loudness normalization need
    `dynaudnorm`/`loudnorm`, which those builds lack, so Settings offers them only elsewhere.
  - **Leaving the player** stops Picture in Picture and pauses.
  - **Back to AVPlayer:** only on the next `open`.
  - **Picture in Picture:** goes to AVPlayer, and is a no-op on libmpv.
- **Tests:** the route table, the handoff triggers and the position carry-over, snapshot
  mapping, A-B loop, and dispose of both engines.

### HYB-03 · Player UI and app wiring (Dart lane, after HYB-02)

- **`DovoVideoViewport`:** shows `AvPlayerSurface(playerId, gravity)` for an `AvVideoHandle`
  (gravity from the aspect override: fill → `fill`, cover → `cover`, else `aspect`). It keeps
  the same Transform and RotatedBox wrappers so view zoom and rotation still work, and
  `mkv.Video` for media_kit.
- **Controls:**
  - **Picture in Picture button:** in the top bar on iOS when `snapshot.pipPossible`; it toggles
    start / stop.
  - **AirPlay button (`AirPlayButton`):** in the top bar on iOS whenever the engine is AVPlayer.
  - **"Playing on {route}" state:** shown over the viewport when `airPlayActive`, with the route
    name and the AirPlay icon.
  - **Player sheet:** a switch "Picture in Picture automatically" (default on), kept in the
    player's existing preferences. Icons come from DovoIcons; add `pip` and `airplay` to
    `dovo_ui_kit` if missing, in its icon style, with the icon sheet golden and SVG export
    updated.
- **App:** `lib/main.dart` builds `HybridPlaybackEngine` on iOS and `MpvPlaybackEngine`
  elsewhere.
- **Tests:** viewport choosing the surface; buttons shown only when allowed; the external
  playback overlay; wiring.

### HYB-GATE · Checks and iOS build (iOS lane, after review and fixes)

- Analyze the app and every package with `flutter analyze --fatal-infos`, which catches
  deprecations, and fix them.
- Run `scripts/ci/v12/home_preservation.sh` and the player, engine and wiring tests.
- `flutter build ios --release --no-codesign` with the S1–S5 defines.
- Simulator smoke on the owner's iPhone 17 Pro simulator only:
  - an MP4 generated locally with ffmpeg plays on AVPlayer;
  - Picture in Picture starts and stops;
  - an MKV plays on libmpv;
  - a libmpv-only feature hands an MP4 over at the same position.
- Record everything in this file under "Gate". Real-device checks (AirPlay, heat, battery) are
  the owner's, with the lead.

## Gate

Run 2026-11-23 on the Mac (Flutter 3.50.0, Xcode 27.2, iOS SDK 27.2), branch `v1.2-wip`.

### Analyze (`flutter analyze --fatal-infos`; `dart analyze --fatal-infos` for pure Dart packages)

- Every package analyzed from its own folder: clean, except `dovo_diarization` (the known
  half-built AIS-45 error in `speaker_timeline.dart` plus one info; left alone).
- Hybrid files (`dovo_playback`, `dovo_playback`, the player in `dovo_features`, `lib/wiring`,
  the app tests): clean. Fixed in this gate: two `prefer_const_*` infos in
  `packages/dovo_playback/test/engine_route_test.dart` and `hybrid_playback_engine_test.dart`
  that only the app-root analysis (which applies the root lints to the packages) reports.
- App-root analysis still reports pre-existing issues outside the hybrid: `spikes/**`
  (ais-42-genkit, ais-44-diarization, ios_engine latency spike; about 450), `dovo_ui_kit`
  (color picker, logo, text field consts; `svg_path.dart` constant names; a test's private
  type), `dovo_features` library / tools consts and keys, `dovo_data` (two consts),
  `dovo_diarization` (above).
- Swift: the `dovo_playback` sources compile with no warnings in the release build.

### Tests

| Suite | Result |
| --- | --- |
| `scripts/ci/v12/home_preservation.sh` | 403 passed |
| `packages/dovo_playback` | 87 passed |
| `packages/dovo_playback` (widgets, Pigeon regeneration) | 10 passed |
| `test/player_screen_test.dart`, `test/hybrid_player_ui_test.dart`, `test/player_gestures_test.dart`, `test/v12/wiring/`, `test/architecture/dependency_rules_test.dart` | 293 passed |

### iOS build

`flutter build ios --release --no-codesign --dart-define=DOVO_EDITOR=true
--dart-define=DOVO_FILES_HOME=true --dart-define=DOVO_AUTO_CAPTIONS=true`: passed,
`Runner.app` 75.7 MB. (A first attempt failed on another lane's half-saved `dovo_ui_kit` edit,
an import of `DovoSpacing`; it passed once that edit was complete.)

### Simulator smoke (iPhone 17 Pro, iOS 26.5 runtime, debug build with the same defines)

A temporary integration test (since deleted) drove the real `HybridPlaybackEngine` with the
native `AvPlayerSurface` and media_kit's `Video` mounted, on an ffmpeg-made MP4 (H.264 High +
AAC, 30 s) and MKV (H.264 + AAC, 20 s) in a temp folder:

| Check | Result |
| --- | --- |
| MP4 routes to AVPlayer (`engineKind avPlayer`, `AvVideoHandle`), plays, video shows in the surface | pass |
| Seek to 12 s (exact) | pass, 12 000 ms |
| Picture in Picture | not runnable here: AVKit logs `isPictureInPictureSupported NO` on this simulator runtime. The plugin reports `pipPossible false`; start / stop are harmless no-ops and playback goes on. PiP itself is a device check (below). |
| `setDeinterlace(true)` hands the MP4 to libmpv | pass: 18 000 ms before, 18 033 ms after, still playing |
| MKV routes to libmpv and plays | pass |
| The next MP4 `open` returns to AVPlayer | pass |
| Errors | none, apart from libmpv's known simulator "Could not open/initialize audio device" (`AudioOutputUnavailable`, as in 1.1 and S2-QA) |

Note from the smoke: libmpv's property calls wait for media_kit's texture, which exists only once
the `Video` widget is mounted and a frame is drawn. In the app the viewport switches to libmpv as
soon as the handoff makes it active, so this holds; a handoff started while no frames are drawn
(app in the background) would wait until the app is back. Handoff triggers are UI actions, so
this should not happen.

### Owner's device checks still to do (iPhone, with the lead)

- Picture in Picture on device: the PiP button starts and stops it; "Picture in Picture
  automatically" starts it on going home while playing; restoring from PiP returns to the
  player; PiP keeps playing after the player screen closes.
- AirPlay to a TV: the route picker lists it, video (not just audio) moves to the TV, "Playing
  on {route}" shows over the viewport, controls drive the TV, disconnecting returns to the phone.
- Lock screen and background: Now Playing card from `AppDelegate`, background audio on
  AVPlayer, interruption (call / Siri) and resume.
- Heat and battery: a 30–60 min 1080p and 4K HEVC / H.264 MP4 session on AVPlayer against the
  same file forced to libmpv (e.g. via deinterlace): battery drop, device temperature, no
  thermal warnings.
- HDR / Dolby Vision MP4 or MOV on AVPlayer shows in HDR.
- libmpv sound on device after a handoff and for MKV (the simulator has no libmpv audio device).

## Player sheets and live settings

Gate PLS-GATE, run 2026-11-23 on the Mac (Flutter 3.50, Xcode 27.2), branch `v1.2-wip`.

### Fix made in this gate: styled subtitles on libmpv

The smoke showed that Settings › Subtitles had no visible effect on libmpv. The style reached
libmpv (`sub-color #FFFFE14D`, `sub-font-size 78`), but media_kit's player was created without
libass. media_kit then sets `sub-visibility no`, and its Flutter subtitle view in `Video` drew
every line in plain white 32 pt on a dark box, whatever the style was. Fixed:

- `MpvPlaybackEngine.drawsSubtitles` (true everywhere except Android, where libass finds no
  system font) turns on `PlayerConfiguration.libass`. libmpv then draws the subtitles with the
  bundled fonts and the player's style: font, size, color, outline, box and position.
- The viewport hides media_kit's Flutter subtitle view where libmpv draws them
  (`playerEngineDrawsSubtitlesProvider`, `playerSubtitleView`), so no line shows twice. Android
  keeps the Flutter view as before.
- Test: `test/player_controls_live_test.dart` checks the flag and the hidden view.
- On iOS the viewport draws the color adjustments over libmpv's picture, so the subtitles are
  tinted with the video while colors are adjusted. They are not tinted at neutral. (Fixed
  since, see "Known limits fixed" below.)

### Analyze (`flutter analyze --fatal-infos`)

App (`lib`, `test`, `integration_test`), `dovo_features`, `dovo_playback`, `dovo_playback`,
`dovo_ui_kit`: clean. The app-root run still lists the known `spikes/**` issues (separate
projects with their own unresolved dependencies), as in the Gate above.

### Tests

| Suite | Result |
| --- | --- |
| `scripts/ci/v12/home_preservation.sh` | 419 passed |
| `test/player_screen_test.dart`, `test/player_gestures_test.dart`, `test/hybrid_player_ui_test.dart`, `test/player_controls_live_test.dart`, `test/v12/wiring/` | 222 passed |
| `packages/dovo_playback` | 113 passed |
| `packages/dovo_playback` | 10 passed |

### iOS build

`flutter build ios --release --no-codesign --dart-define=DOVO_EDITOR=true
--dart-define=DOVO_FILES_HOME=true --dart-define=DOVO_AUTO_CAPTIONS=true`: passed, `Runner.app`
75.7 MB (before and after the subtitle fix).

### Simulator smoke (iPhone 17 Pro, debug build with the same defines)

A temporary integration test (since deleted) started the real app (`main()`, hybrid engine).
The media was made with ffmpeg in a temp folder: a 30 s H.264 High + AAC MP4, the same MP4
with an SRT next to it, and an MKV. Taps were 0.1 s pointer presses. The host took a simulator
screenshot of each sheet. `tester.takeException()` was null after every step. Every sheet was
opened alone: each check found exactly one active sheet route once the open animation had
finished.

| Check | Result |
| --- | --- |
| MP4 without subtitles routes to AVPlayer | pass |
| ⋯ sheet, Speed 1.5x while paused: stays paused at the same position, then plays at 1.5x | pass, measured 1.47 to 1.57x on AVPlayer |
| ⋯ › Settings opens Settings as the only sheet | pass |
| Color › Brightness +40 (paused) hands the MP4 to libmpv | pass: 15 376 ms before, 15 400 ms after, still paused, speed 1.5 carried (`speed 1.500000`) |
| Brightness / Contrast reach the picture | pass: the viewport's `PlayerColorAdjust` has the state's values and a `ColorFilterLayer` is painted (libmpv's iOS software output has no equalizer, see `appliesVideoAdjust`) |
| Audio › Audio delay +400 ms | pass, libmpv `audio-delay 0.400000` |
| Playback › Set A, Set B, loop wraps back to A, Clear | pass, libmpv `ab-loop-a/b` equal to the state |
| Video › Aspect 4:3 | pass, the picture box measures 402 × 302 |
| Reopen Settings: aspect 4:3, "Adjusted", delay +400 ms and 1.5x still shown | pass |
| Queue (from ⋯) and Stats (top bar) as sheets, one at a time | pass |
| MP4 with an SRT next to it routes to libmpv with 1 subtitle track | pass |
| Subtitles › Yellow and font size 78 | pass: libmpv `sub-color #FFFFE14D`, `sub-font-size 78`, `sub-visibility yes`. The screenshot shows a large yellow line on the picture (after the fix above) |
| Reopen Settings › Subtitles: Yellow selected, 78 pt shown | pass |
| Scrolling inside the Settings sheet | portrait: Subtitles and Audio fit the 17 Pro, so there is nothing to scroll; landscape: Subtitles scrolls (346 → 371 of 381 pt) and the sheet stays open |
| Landscape (rotate button policy): ⋯, Settings, Subtitles (Cyan reaches libmpv), Queue and Stats | pass, centred sheets at most 560 pt wide, no overflow |
| MKV on libmpv: Playback speed to 0.25x while paused, then play | pass: stays paused, libmpv `speed 0.250000`, measured 0.25x |
| Back to portrait | pass |

Notes from the smoke (no change made):

- Audio and subtitle delays are per video by design. `PlayerController` restores each file's
  saved delay on open, so the next file shows "Delay 0 ms".
- A sidecar subtitle on libmpv reports the track as `auto` (media_kit's automatic choice), so
  the Subtitles dropdown shows "Auto" rather than the track name while it plays.
- libmpv logs its known "Could not open/initialize audio device" on the simulator (no libmpv
  audio device there, as in the Gate above).

### Known limits fixed

Engine and controller lane (PKL-A, 2026-11-23):

- **Settings survive a restart.** `SessionRepository` now keeps the subtitle style and the audio
  filter (10-band equalizer, so its preset, night mode, loudness) globally as JSON, and the view
  transform (aspect ratio, zoom) per file like colours and delays; Auto at 100 % is not stored.
  `PlayerController` sends a non-default style and a non-neutral filter to the engine in `_init`,
  before any file opens, and the file's transform right after `open`, next to its colours. The
  sliders have no change-end hook, so the three are written 400 ms after the last change (and
  at once before another file opens and on dispose), never on every drag frame. Per-file
  transforms move with `migrateMediaIds` like the other per-file values.
- **Captions iOS turns on by itself stay on AVPlayer.** `HybridPlaybackEngine` hands a styled
  file to libmpv only for a subtitle the user turned on in Dovo (`setSubtitleTrack` with a track
  id; cleared by Off and by every `open`). A subtitle AVFoundation selects itself (forced-only
  subtitles, the system's captions/SDH setting, the file's default) keeps iOS's caption
  style, and the video keeps Picture in Picture and AirPlay. A restored style never routes a
  file to libmpv at open. A saved non-flat equalizer still plays every file on libmpv, as it did
  within a session before.
- Tests: `test/playback_controllers_test.dart` (style, equalizer and per-file aspect/zoom round
  trips through a new controller, no leak to another file, one write per drag, migration) and
  `packages/dovo_playback/test/hybrid_playback_engine_test.dart` (auto-selected subtitle under a
  style stays on AVPlayer, a user pick hands over at the same position, Off and a new file clear
  the pick, a restored style opens an MP4 on AVPlayer).

Viewport and stats lane (PKL-B, 2026-11-23):

- **Subtitles keep their colors while the picture is tinted.** On iOS libmpv has no video
  equalizer, so the viewport tints its picture with `PlayerColorAdjust` and libass used to burn
  the subtitles into that picture. The viewport now wraps libmpv's picture in
  `PlayerMpvPicture` (`player_subtitle_layer.dart`): the color filter, and beside it, outside the
  filter, a subtitle layer that is always there. While the colors are not neutral (and the
  subtitles are text), the player tells the engine `setEngineDrawsSubtitles(false)` (libmpv:
  `sub-visibility` and `secondary-sub-visibility` off; the tracks stay selected and timed, so
  `sub-text` keeps coming) and the layer draws the line in the user's style: size in scaled
  pixels of a 720-high frame like `sub-font-size` (converted from libass's ascent+descent size to
  Flutter's em), text color, outline, shadow, dark box, vertical position and libmpv's margins,
  placed on the video frame as the fit puts it; the secondary subtitle at the top. Reset or
  sliders back to 0 give the subtitles back to libmpv and empty the layer. The video surface is
  never remounted. The hybrid engine passes the call to libmpv only (never to AVPlayer, never
  moving the file) and again to a libmpv created later. Android and libmpv's GPU output (which
  apply the colors themselves or never tint subtitles) are unchanged.
  Limits that remain, only while the colors are tinted: an ASS file's own styling (fonts,
  positions, karaoke, signs) shows as plain lines in the user's style; picture subtitles
  (PGS, DVD, DVB) have no text, so libmpv keeps drawing them and they stay tinted.
- **Stats › Copy report no longer copies the link.** The report names what plays by
  `diagnosticsMediaLabel`: a link by its host only (`example.com (link)`, no path, query, user
  info or port), a file by its name only (`clip.mkv (file)`, no folder). The other rows carry
  no path or URL.
- Tests: `test/player_subtitle_tint_test.dart` (tinted colors: the line is drawn outside the
  `ColorFilterLayer` in the user's color and size and the engine is told not to draw; new lines
  while drawing; Reset gives them back and empties the layer; the video `State` survives every
  toggle; leaving the player gives them back; picture subtitles, GPU output and Android stay on
  libmpv), `packages/dovo_playback/test/engine_draws_subtitles_test.dart` (hybrid forwarding) and
  `test/diagnostics_report_test.dart` (labels, and the clipboard after tapping Copy report holds
  no `http`, no folder of the file, no query).

Review fixes (2026-11-23):

- **One owner for libmpv's subtitle switch.** Each `PlayerMpvPicture` used to send
  `setEngineDrawsSubtitles` from its own lifecycle, so with two pictures mounted (a player
  pushed over another, e.g. editor › export › Play in Dovo, or a remount whose new picture
  mounts before the old one is disposed) the leaving one turned libmpv's subtitles back on while
  the other still drew them, and every line showed twice. The pictures now register with one
  per-engine owner (`_EngineSubtitleOwners`): libmpv is told to stop at the first drawing picture
  and to draw again only when the last one lets go.
- **A link Uri can't parse is still a link in the report.** `diagnosticsMediaLabel` decides
  link or file from the text (`scheme://`) before parsing, so a malformed link (a bad port, a
  broken IPv6 host) gives `— (link)` instead of its last path part with the query. A file or
  content URI that doesn't parse loses its `?`/`#` part; a plain path keeps a `#` in its name.
- **Aspect ratio and zoom follow Save to Dovo.** `SessionRepository.migrateMediaIds` and
  `moveMediaValues` share one `_perFilePrefixes` list, so the view transform now moves to the
  saved copy with the resume point, delays and colours.
- Tests: `test/player_subtitle_tint_test.dart` (two pictures: the upper one leaving keeps libmpv
  off; a keyed remount keeps it off), `test/diagnostics_report_test.dart` (unparseable port and
  IPv6 host with a query; broken file URI; `#` in a plain file name),
  `test/playback_controllers_test.dart` (`moveMediaValues` moves all six per-file values,
  transform included).
