# Hybrid player (iOS) — build plan

Owner decision 2026-11-23: the player becomes a hybrid on iOS for speed, battery, heat and native
features. **AVPlayer** plays everything iOS plays itself (MP4, MOV, M4V, M4A, MP3, AAC, WAV, CAF,
HLS `.m3u8` and http(s) streams of those). It brings Picture in Picture, AirPlay of the video,
HDR / Dolby Vision and hardware decoding. **libmpv** (media_kit, unchanged) plays everything else:
MKV, AVI, WebM, FLV, WMV, RTSP, RTMP and files with codecs AVFoundation refuses. iOS only for now:
other platforms keep `MpvPlaybackEngine` alone. Versions stay `1.0.0+1`. No new third-party
dependencies: AVFoundation, AVKit and MediaPlayer only.

## Contract (fixed, already generated)

- Package `packages/dovo_avplayer` (iOS plugin, `pluginClass: DovoAvPlayerPlugin`).
- Pigeon surface: `pigeons/avplayer_api.dart` → `lib/src/pigeon/avplayer_api.g.dart` and
  `ios/Classes/Glue/AvPlayerApi.g.swift`. Read the conventions at the top of the Pigeon file.
  Change the contract only together with both sides, and regenerate with
  `dart run pigeon --input pigeons/avplayer_api.dart`.
- Platform views: `dovo/avplayer_surface` (creation params `{playerId: int, gravity: String}`),
  `dovo/airplay_button` (creation params `{tint: int}`).
- Dart widgets exported by `package:dovo_avplayer/dovo_avplayer.dart`:
  `AvPlayerSurface({required int playerId, String gravity = 'aspect'})` (a `UiKitView`) and
  `AirPlayButton({Color tint})` (a `UiKitView`, 44×44).
- Engine types in `dovo_engine` (HYB-02):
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

`packages/dovo_avplayer/**` (generated files excepted). The package needs:

- **Packaging:** podspec at iOS 15.0 with `-Werror=unguarded-availability-new`; frameworks
  AVFoundation, AVKit and MediaPlayer; the privacy bundle `dovo_avplayer_privacy`.
- **Plugin class:** `DovoAvPlayerPlugin` registers the host API, the flutter API and both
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
    one rule: it depends on no `dovo_*` package, and only `dovo_engine` and the app root import
    it.
  - Add `test/pigeon_regeneration_test.dart` like dovo_secure_keys'.
- **Done:** `flutter build ios --simulator --debug` with `--dart-define=DOVO_EDITOR=true
  --dart-define=DOVO_FILES_HOME=true` passes, and the package analyzes clean.

### HYB-02 · Hybrid engine (Dart lane)

Owns these `packages/dovo_engine` files: `av_player_engine.dart`, `hybrid_playback_engine.dart`,
`engine_route.dart`, the exports, the tests, plus the `PlayerSnapshot` and `PlaybackEngine`
additions above (with `FakePlaybackEngine` and `MpvPlaybackEngine` updated). Add `dovo_avplayer`
as a path dependency of dovo_engine.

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
    - or the user asks for a libmpv-only feature: `setVideoAdjust` other than neutral,
      `setDeinterlace(true)`, `setAudioFilters` other than none, a non-zero audio or subtitle
      delay, `addSubtitleFile`, a secondary subtitle track, `setHwdec`, or `setProperty` /
      `command` (raw mpv).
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
