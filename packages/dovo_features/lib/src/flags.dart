// OWNER: INT-101
// EXTENDED: S5-W (the rich-subtitles flag as dovo_features sees it, for the S5 privacy and terms text)
//
// The 1.2.0 build flags of dovo_features (ARCH v1.2 V2-04, BUILD_PLAN §0.1 rule 5). This is the
// only file of the package that reads them (architecture rule F in
// test/architecture/dependency_rules_test.dart). Every flag is a compile-time `--dart-define`,
// default false and never flipped in code; AIS-41 passes them in release builds, development runs
// with all of them `=true`.
//
// * `DOVO_PHOTO_EDITOR`: the Home entry points into Still Photo Mode (Edit photo, Batch edit).
// * `DOVO_BEAUTY`: Home copy that names beauty tools (the beauty UI itself is the editor's).
// * `DOVO_AI_STUDIO`: the "Search with AI" entry and any other AI entry point in the Home.
// * `DOVO_AUTO_CAPTIONS` (v1.1's flag, extended by slice S5 to the rich subtitles, BUILD_PLAN
//   v1.2 §1A): read here only so the privacy policy and terms describe imported fonts and caption
//   presets in exactly the builds that have them ([FeatureFlags.richSubtitles]).
//
// The Files & Media Home is no longer a flag: it is the only Home (owner, 2026-11-26).
//
// Surfaces read the effective getters ([FeatureFlags.photoEditorEnabled], …) so widget tests can
// override a flag without a rebuild; the overrides are test-only.

import 'package:flutter/foundation.dart';

/// The 1.2.0 compile-time flags as dovo_features sees them (ARCH v1.2 V2-04).
///
/// See ARCH v1.2 V2-04, §1.5.
abstract final class FeatureFlags {
  /// `DOVO_PHOTO_EDITOR`: Still Photo Mode entry points. Default false.
  static const bool photoEditor = bool.fromEnvironment('DOVO_PHOTO_EDITOR');

  /// `DOVO_BEAUTY`: the Beauty & Retouching suite. Default false.
  static const bool beauty = bool.fromEnvironment('DOVO_BEAUTY');

  /// `DOVO_AI_STUDIO`: AI Studio and AI search entry points. Default false.
  static const bool aiStudio = bool.fromEnvironment('DOVO_AI_STUDIO');

  /// `DOVO_AUTO_CAPTIONS`: the editor's Auto captions and, from slice S5, its rich subtitles
  /// (imported fonts, caption presets). Default false.
  static const bool richSubtitles = bool.fromEnvironment('DOVO_AUTO_CAPTIONS');

  /// `DOVO_NATIVE_ENGINE`: on iOS, local MKV and WebM files the native engine can play (Apple's
  /// hardware decoding, Picture in Picture) skip libmpv (docs/v1.2/player/NATIVE_ENGINE.md, phase
  /// 1). Default false.
  static const bool nativeEngine = bool.fromEnvironment('DOVO_NATIVE_ENGINE');

  /// `DOVO_WIFI_SHARE`: Share on Wi-Fi (slice S11: share to nearby Dovo, the browser link and QR
  /// code, Watch together). Default false.
  static const bool wifiShare = bool.fromEnvironment('DOVO_WIFI_SHARE');

  /// `DOVO_SPEAKER_CARE`: More › Tools › Speaker Care (clean and test the speakers and mic, iOS).
  /// Default false.
  static const bool speakerCare = bool.fromEnvironment('DOVO_SPEAKER_CARE');

  /// Test-only override of [photoEditor]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugPhotoEditorOverride;

  /// Test-only override of [beauty]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugBeautyOverride;

  /// Test-only override of [aiStudio]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugAiStudioOverride;

  /// Test-only override of [richSubtitles]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugRichSubtitlesOverride;

  /// Test-only override of [nativeEngine]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugNativeEngineOverride;

  /// Test-only override of [wifiShare]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugWifiShareOverride;

  /// Test-only override of [speakerCare]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugSpeakerCareOverride;

  /// The effective `DOVO_PHOTO_EDITOR` value.
  static bool get photoEditorEnabled => debugPhotoEditorOverride ?? photoEditor;

  /// The effective `DOVO_BEAUTY` value.
  static bool get beautyEnabled => debugBeautyOverride ?? beauty;

  /// The effective `DOVO_AI_STUDIO` value.
  static bool get aiStudioEnabled => debugAiStudioOverride ?? aiStudio;

  /// The effective `DOVO_AUTO_CAPTIONS` value.
  static bool get richSubtitlesEnabled => debugRichSubtitlesOverride ?? richSubtitles;

  /// The effective `DOVO_NATIVE_ENGINE` value.
  static bool get nativeEngineEnabled => debugNativeEngineOverride ?? nativeEngine;

  /// The effective `DOVO_WIFI_SHARE` value.
  static bool get wifiShareEnabled => debugWifiShareOverride ?? wifiShare;

  /// The effective `DOVO_SPEAKER_CARE` value.
  static bool get speakerCareEnabled => debugSpeakerCareOverride ?? speakerCare;

  /// Clears every test override.
  @visibleForTesting
  static void debugReset() {
    debugPhotoEditorOverride = null;
    debugBeautyOverride = null;
    debugAiStudioOverride = null;
    debugRichSubtitlesOverride = null;
    debugNativeEngineOverride = null;
    debugWifiShareOverride = null;
    debugSpeakerCareOverride = null;
  }
}
