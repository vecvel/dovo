# 1.2.0 architecture rule fixtures (INT-101)

Fixture trees for the ARCH v1.2 §4.2 rules 16, 18, 19, 20–31 and the V2-04 flag rule `F` in
`test/architecture/dependency_rules_test.dart`. The format is the one of `../README.md`: each
directory mirrors the repo layout with a `.fixture` suffix on every file (Dart, YAML, Swift and
Kotlin alike), and the test runs every rule against each tree and expects exactly the rule ids in
`v12FixtureExpectations` (and the counts in `v12FixtureViolationCounts`).

| Fixture | Fires | Proves |
|---|---|---|
| `ok_v12_clean` | nothing | the planned manifests of the new packages (the library, native and search code as folders of `dovo_library`); `dart:io` and writes in `store/`, reads in `desktop/` and `actions/`; the Inbox as the App Group reader; `FileHandle(forWritingTo:)` in ExportOut; `openFileDescriptor(…, "r")`; `openOutputStream(uri)` with the default mode; PDF writes in `Tools/`; literal logs; kit components and forbidden names in comments and strings; flags read only in the flags files (and AIS-01's `DOVO_AI_STUDIO` read in `editor_availability.dart`); `OpenNetworkConsent.accepted(` in the consent sheet and its `factory` declaration in dovo_data; v1.0 library files outside the new directories; example apps, URLs in comments and the core store's `dart:io`; a photo recipe in `dovo_render`; the planned `dovo_photo` manifest on `dovo_render` and its flags file reading `DOVO_BEAUTY` |
| `r16_ai_depends_on_flutter` | 16 (×2) | a `package:flutter` import in the `dovo_ai` core and a `flutter_test` import in its tests |
| `r18_search_opens_socket` | 18 (×2) | `HttpClient()` and `WebSocket.connect` in the search folder (the same names in a comment and a string pass) |
| `r19_genkit_outside_genkit_package` | 19 (×3) | `dovo_features` depending on and importing `genkit`, and `package:http` in `dovo_ai_genkit` |
| `r20_library_depends_on_flutter` | 20 (×4) | `package:flutter` and `dovo_ui_kit` imports in the library core folder, and `flutter_test` imported by its tests (an import and a dev dependency) |
| `r20_library_dart_io_outside_allowed` | 20 (×1) | `dart:io` in `lib/src/core/model/` (the `desktop/` and `inbox/` files in the same tree pass) |
| `r21_plugin_depends_on_dovo_and_sockets` | 21 (×4) | the PDF plugin folder of `dovo_documents` importing `dovo_library`, and `URLSession` (Swift), `HttpURLConnection` (Kotlin), `Socket.connect` (Dart) in shipped code |
| `r21_face_tracking_downloads_model` | 21 (×1) | a model URL in face tracking code |
| `r22_documents_depends_on_features_and_search` | 22 (×5), X (×2), S | `dovo_ai`, library search and `go_router` imports in the documents viewers, and `dovo_features` and `dovo_video` imports in their tests (the video editor in a documents test is rule X's too, `dovo_features` in one is rule S's) |
| `r23_features_imports_ai_and_pdf` | 23 (×2) | `dovo_features` importing the PDF plugin (`dovo_documents/pdf.dart`) and `dovo_ai_ui` (its viewers import passes) |
| `r24_search_depends_on_flutter` | 24 (×2) | `dovo_documents` and `package:flutter` imports in the search folder (its library core import passes) |
| `r25_render_pure_folders_import_io_and_flutter` | 25 (×3) | `dart:io` under `dovo_render`'s `lib/src/photo/`, and Flutter and the Flutter barrel under `lib/src/plan/` (the preview folder's Flutter imports and a test's `dart:io` pass) |
| `r26_library_writes_outside_store` | 26 (×4) | a rename in `lib/src/core/actions/`, the App Group container outside the Inbox, `openOutputStream(uri, "wt")`, `overwrite: true` in the save-out wrapper |
| `r27_plugin_opens_source_for_writing` | 27 (×4) | `openFileDescriptor(uri, "rw")`, `FileHandle(forUpdating:)`, `RandomAccessFile(path, "rw")`, a PDF `write(to:)` in the viewer |
| `r28_open_network_consent_outside_sheet` | 28 (×2) | `OpenNetworkConsent.accepted(` in the speed-test screen and a tear-off in dovo_data |
| `r29_editor_imports_library` | 29 (×2), X | `dovo_video` depending on `dovo_library` and importing `dovo_documents` (another medium: rule X too) |
| `r30_v12_logs_content` | 30 (×4) | logging an interpolated path, a document text, a Swift `\(name)` and a Kotlin `$label` |
| `r31_v12_material_chrome` | 31 (×3) | `Switch` in documents, `Card` in a new Home tab, `Slider` in a photo tool panel (dovo_photo) |
| `rF_flag_read_outside_flags_file` | F (×2) | `DOVO_PHOTO_EDITOR` read in a Home file and `DOVO_BEAUTY` in `editor_availability.dart` |

Adding a fixture: create the directory, add it to `v12FixtureExpectations` (and to
`v12FixtureViolationCounts` when the count matters), and add a row here.
