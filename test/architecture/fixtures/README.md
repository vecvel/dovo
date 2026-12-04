# Architecture rule fixtures (INT-01)

Fixture trees for `test/architecture/dependency_rules_test.dart`. Each directory mirrors the repo
layout (`packages/<name>/pubspec.yaml`, `packages/<name>/lib/...`) with a `.fixture` suffix on
every file, so neither pub nor the analyzer treats them as real packages or sources. The AI layer
is one package, `packages/dovo_ai`, whose folders (`lib/src/providers/`, `test/providers/`, …) are
checked as the packages they were (`dovo_ai_providers`, …); rule `A` checks its manifest. Likewise
`packages/dovo_documents` holds the viewers (`lib/src/viewers/`, checked as `dovo_documents_viewers`)
and the PDF plugin (`lib/src/pdf/`, `darwin/`, `android/`, checked as `dovo_pdf`); rule `P` checks its
manifest. `packages/dovo_data` holds the former `dovo_data` (`lib/src/data/`, seen as `dovo_data_core`),
`dovo_domain` and `dovo_sqlite` folders and the undo history (`lib/src/history/`, seen as `dovo_history`)
the same way; rule `B` checks its manifest and keeps the domain, sqlite and history folders pure. The Files & Media Home is one package too, `packages/dovo_library` (folders
`core`, `native`, `downloads`, `search`, checked as `dovo_library_core`, `dovo_library_native`,
`dovo_downloads`, `dovo_search`); rule `L` checks its manifest. `packages/dovo_video` holds the
video editor and its pure core folder (`lib/src/core/`, `lib/core/`, `test/core/`, checked as
`dovo_editor_core` by rule 2); rules 7, 12 and 29 check the editor and its manifest. The test runs
every rule (ARCH §4.2 rules 1–7, the 1.2.0 AI rules 9–12, 14 and 15 added by AIS-01, the
ENGINE_TODO §7.2 package rules (`H` for `dovo_photo`, `X` keeping the media packages apart, `S` keeping
the app shell `dovo_features` for the app root alone) and the
ARCH §1.3 Material rule `M`) against each tree and expects
exactly the rule ids listed in `fixtureExpectations`.

| Fixture | Fires | Proves |
|---|---|---|
| `ok_wrappers_and_barrels` | nothing | kit wrappers (`DovoTextField`, `DovoIconButton`), forbidden names in comments/strings, `switch`, `dart:io` under `lib/src/core/store/` and in `test/core/`, nested `example/` packages, the shared kit and the orientation policy from `dovo_platform` in the editor, the planned `dovo_data` manifest and folder imports, the core and the PDF markup importing `package:dovo_data/history.dart`, the core and the AI code on `dovo_render` (through `package:dovo_render/plan.dart`), and a platform channel in `dovo_render`'s `lib/src/bridge/` behind `bridge.dart`, using the contract (channel names in comments and strings elsewhere), all pass |
| `m_unlisted_file_not_scanned` | nothing | the Material scan covers only the editor-touched file list |
| `r1_features_depends_on_editor` | 1 | `dovo_features` listing an editor package in `dependencies` |
| `r1_features_dev_dependency_and_override` | 1 (×2) | the same in `dev_dependencies` and `dependency_overrides` |
| `r1_features_imports_editor` | 1 | `dovo_features` importing an editor package without declaring it |
| `r2_core_imports_flutter` | 2 (×3) | the core folder of `dovo_video` importing Flutter, and a core test importing `flutter_test` (an import and the dev dependency it implies) |
| `r2_core_imports_dovo_package` | 2 | the core importing a `dovo_*` package |
| `r2_core_imports_history_internals` | 2 (×2) | the core importing dovo_data other than through `package:dovo_data/history.dart` (a history internal and the data barrel) |
| `r2_core_imports_render_contract` | 2 | the core importing `package:dovo_render/dovo_render.dart` (the pure `plan.dart` barrel passes) |
| `r2_core_dart_io_outside_store` | 2 (×1) | `dart:io` outside `lib/src/core/store/` (the store file in the same tree passes) |
| `r2_core_imports_dart_ui_and_third_party` | 2 (×2) | `dart:ui` and a package outside meta/collection/crypto/path/characters |
| `r3_render_extra_dependency` | 3 (×3) | `dovo_render` listing `path_provider` and the core (the core twice: outside the allowed list and a forbidden `dovo_*`) |
| `r3_render_depends_on_core_and_plugin` | 3 | `dovo_render` depending on the core and importing the core and the playback plugin |
| `r3_render_platform_channel` | 3 (×4) | `MethodChannel`, `EventChannel`, `BinaryMessenger` and `dart:ffi` in `dovo_render`'s lib outside `lib/src/bridge/` (the bridge file and names in comments and strings pass) |
| `r4_contract_imports_bridge` | 4 (×2) | `dovo_render`'s contract reaching its plugin side: `dovo_render.dart` exporting `bridge.dart` and `lib/src/engine.dart` importing `lib/src/bridge/` (the bridge using the contract passes) |
| `r4_package_imports_bridge` | 4 | a package other than the app root importing `package:dovo_render/bridge.dart` (its contract barrel passes) |
| `r5_whisper_imports_dovo` | 5 | `dovo_whisper` importing a `dovo_*` package |
| `r6_transcription_widget_code` | 6 | widget library import plus a widget class in transcription |
| `r6_transcription_widget_class_without_import` | 6 | a widget/`State` class is caught even without a widgets import |
| `r7_editor_imports_bridge` | 7 (×2) | `dovo_video` importing `dovo_render`'s plugin side (`bridge.dart` and a file in `lib/src/bridge/`; the contract barrel passes) |
| `m_features_material_chrome` | M (×5) | `Switch`, `Slider`, `TextButton`, `showDialog`, `AlertDialog` in an editor-touched file |
| `m_features_material_in_interpolation` | M | a forbidden name inside `${…}` string interpolation is code |
| `ok_ai_packages_clean` | nothing | 1.2.0 (AIS-01): the planned AI manifests and imports, `HttpClient()` only in `http_transport.dart`, `HttpClient` in comments/strings/types, literal logs, `math.log`/`ledger.log`, and tests (not scanned by 14/15) all pass |
| `rA_ai_depends_on_engine_editor_and_keys` | A (×5) | `dovo_ai` listing `http`, `dovo_video`, the playback plugin and the key store, and importing `dovo_render`'s Flutter barrel (its `plan.dart` passes) |
| `rB_data_depends_on_ui_and_impure_folders` | B (×6), S | `dovo_data` listing `dovo_ui_kit` and a `dovo_*` dev dependency; its domain folder importing Flutter and the data folder; its sqlite folder importing `meta`; a sqlite test on `flutter_test` (the `dovo_features` dev dependency is rule S's too) |
| `rB_history_folder_imports_flutter_and_data` | B (×3) | the history folder importing Flutter and the domain folder; a history test on `flutter_test` |
| `r9_providers_imports_flutter_and_dovo` | 9 (×3) | `package:flutter`, a `dovo_*` package and a third-party package imported by the providers |
| `r10_studio_widget_code` | 10 (×2) | a widgets import and a widget class in AI Studio |
| `r11_secure_keys_depends_on_dovo` | 11 (×2) | the key store depending on and importing a `dovo_*` package |
| `r11_features_imports_secure_keys` | 11 (×2) | a package other than the app root depending on and importing the key store |
| `r12_editor_imports_native_plugins` | 12 (×3) | `dovo_video` depending on the key store and diarization and importing face tracking |
| `rP_documents_depends_on_features_and_editor` | P (×4), S | `dovo_documents` listing `http`, `dovo_features`, `dovo_search` and a `dovo_video` dev dependency (`dovo_features` is rule S's too) |
| `r14_http_client_outside_transport` | 14 (×3) | `HttpClient()`, `new HttpClient()` and `HttpClient.new` outside the transport |
| `r15_key_in_url` | 15 (×2) | `?key=` in a provider URL and in a tool comment |
| `r15_logs_content` | 15 (×4) | logging an interpolated body, a response, a caption and a prompt |
| `rD_downloads_depends_on_dovo` | D (×2) | the downloads folder importing `dovo_domain` and the library core folder |
| `rD_features_imports_downloads` | D (×2) | `dovo_features` and another package importing the downloads (the app root and the folder's own tests pass) |
| `rD_downloads_logs_link` | D (×2) | logging an interpolated URL in Dart and in the folder's Swift (literal logs pass) |
| `rL_library_depends_on_network_and_ui` | L (×3), S | `dovo_library` listing `http` and `dovo_ui_kit`, and a `dovo_features` dev dependency (rule S's too) |
| `rH_photo_depends_on_features_and_ai` | H (×6), X (×2), S | `dovo_photo` listing `dovo_video`, `dovo_features`, `dovo_ai` and `http`, and its document folder importing Flutter and the video core (the screen's Flutter import and `package:dovo_render/photo.dart` pass); listing and importing `dovo_video` is rule X's too; listing `dovo_features` is rule S's too |
| `rX_media_packages_use_each_other` | X (×4) | `dovo_photo` importing `dovo_video`, `dovo_video` depending on and importing `dovo_photo`, and the shared `dovo_ui_kit` depending on `dovo_photo` (the app shell `dovo_features` using `dovo_photo` and `dovo_documents` passes) |
| `rS_video_imports_features_internals` | S (×3) | `dovo_video` listing `dovo_features` and importing its former `chrome.dart` entry point and a `src/` file |
| `rS_video_imports_features_barrel` | S (×2) | `dovo_video` listing `dovo_features` and a test importing its full barrel |
| `rS_media_packages_use_app_shell` | S (×4) | `dovo_photo` and `dovo_documents` importing `dovo_features`, the future `dovo_music` listing it, and the shared `dovo_ui_kit` importing it (`dovo_features` using its own barrel, and the name in a comment or a string, pass) |

Adding a fixture: create the directory, add it to `fixtureExpectations` (and to
`fixtureViolationCounts` when the count matters), and add a row here.
