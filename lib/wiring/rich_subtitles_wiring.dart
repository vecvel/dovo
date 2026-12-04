// OWNER: S5-W
//
// S5 wiring of the rich subtitles (BUILD_PLAN v1.2 §1A slice S5; AI_STUDIO_PLAN AIS-02…AIS-27; the
// slice's share of AIS-37 and INT-106). Rich subtitles ride v1.1's `DOVO_AUTO_CAPTIONS`
// ("extended", §1A; default false, never flipped in code) and need no network (S5 is on-device
// only); `DOVO_AI_STUDIO` stays off.
//
// * The editor's S5 stores come with the app root's editor composition: `editorAppOverrides`
//   (lib/main.dart) → `EditorBootstrap.overridesFor` → `EditorBootstrap.richSubtitleOverrides`,
//   which, with the flag on, wires `fontLibraryProvider` (`FileFontLibraryStore` in
//   `<support>/dovo/editor/fonts/`, D-61: font picker v2, import, missing-font banner, Settings ›
//   Video editor › Fonts) and `subtitlePresetStoreProvider` (`FilePresetStore` in
//   `<support>/dovo/editor/presets/subtitle_presets.json`, D-62: the Caption presets sheet and
//   the Style section's preset row) over the runtime's roots. Both live in the editor's support
//   tree, so they follow the editor projects' backup class (in device backups on iPhone and iPad,
//   out of Android's, v1.1 D-43 f). Off, or on desktop, nothing is wired (the editor is 1.1's).
// * [registerSubtitleFontLicenses]: the OFL-1.1 text of every Noto script family (AIS-22, D-60)
//   on Settings › About › Open-source licences, as "<family> (video editor script font)". The
//   families download on demand (the content-font catalog of `dovo_render`); their one shared OFL
//   text ships in every build, so the entries are listed in every build, downloaded or not, like
//   the curated content fonts' (`registerContentFontLicenses`); the router calls it from
//   `registerAppLicenses`.
//
// Nothing here logs (ARCH v1.2 rule 30).

import 'package:dovo_video/editor.dart' show EditorFlags, notoFontFamilies;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Whether this build wires the S5 rich subtitles (`DOVO_AUTO_CAPTIONS`, default false).
bool get richSubtitlesWired => EditorFlags.autoCaptionsEnabled;

/// The licences-screen name of a Noto family.
String subtitleFontLicenseName(String family) => '$family (video editor script font)';

bool _licensesRegistered = false;

/// Adds the OFL text of the Noto script families to Flutter's [LicenseRegistry], one entry naming
/// every family (they share the text; read from [bundle], default the root bundle). Safe to call
/// more than once.
void registerSubtitleFontLicenses({AssetBundle? bundle}) {
  if (_licensesRegistered) return;
  _licensesRegistered = true;
  final assets = bundle ?? rootBundle;
  LicenseRegistry.addLicense(() async* {
    final String text;
    try {
      text = await assets.loadString(notoFontFamilies.first.licenseAsset);
    } on Object {
      return;
    }
    yield LicenseEntryWithLineBreaks([for (final f in notoFontFamilies) subtitleFontLicenseName(f.family)], text);
  });
}
