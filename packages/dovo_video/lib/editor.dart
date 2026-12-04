// OWNER: UX-01
// EXTENDED: AIS-22 (exports notoFontFamilies: the Noto families whose OFL entries AIS-37 registers)
//
// Public entry point of the Dovo video editor UI (ARCH §4.6, §17). The app root (router, main)
// uses only this library. Entry points never change after UX-01 (BUILD_PLAN §2): every file
// exported here is exported whole, so the owner tickets that replace these placeholders add public
// names without editing this barrel.

library;

export 'package:dovo_render/plan.dart' show ProjectId, TimeUs;

export 'src/app/adapters/adapters.dart';
export 'src/app/editor_availability.dart';
export 'src/app/editor_bootstrap.dart';
export 'src/app/editor_launcher.dart';
export 'src/app/editor_prefs.dart';
export 'src/app/editor_providers.dart';
export 'src/app/editor_storage_contributor.dart';
export 'src/app/export_output_sweeper.dart';
export 'src/app/speech_storage_contributor.dart';
export 'src/editor/editor_screen.dart';
// The app's Settings > About > Open-source licences screen registers the content-font OFL texts
// and lists the families (FIX-LICENSES, FIX-TESTS-R6).
export 'src/editor/text/font_catalog.dart'
    show ContentFontFamily, contentFontFamilies, notoFontFamilies, registerContentFontLicenses;
// The downloaded content fonts (PDF typed signatures ask the store for their script fonts).
export 'src/editor/text/content_font_store.dart' show ContentFontStore, contentFontReadyIdsProvider, contentFontStoreProvider;
export 'src/projects/projects_screen.dart';
export 'src/settings/editor_settings_screen.dart';
