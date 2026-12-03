# dovo_library

The Files & Media Home in one Flutter plugin (iOS, macOS, Android).

| Library | Folder | What |
|---|---|---|
| `core.dart`, `core_testing.dart` | `lib/src/core` | item model, classifier, library.db, Dovo folders, Recently deleted, references, import, inbox, organise, file actions, desktop discovery (pure Dart) |
| `native.dart` | `lib/src/native`, `darwin/`, `android/`, `pigeons/` | photo library, pickers, save out, share, open in, Quick Look, thumbnails, the Share Extension inbox, Android incoming intents |
| `downloads.dart` | `lib/src/downloads`, `darwin/Classes/Downloads`, `android/…/library/downloads` | background link downloads (URLSession background session on iOS, a foreground service on Android) and resumable byte-range downloads; only the app root imports it |
| `search.dart`, `search_testing.dart` | `lib/src/search` | the on-device search index and query engine (pure Dart, offline) |

The folder rules are checked by `test/architecture/dependency_rules_test.dart` at the repo root.

- Pigeon: `dart run pigeon --input pigeons/library_api.dart` regenerates `lib/src/native/pigeon/`,
  `darwin/Classes/Glue/LibraryApi.g.swift` and the Kotlin under `android/…/library/pigeon/`.
- Native tests: `darwin/Tests/<Capability>/run_xctests.sh` (XCTest without the app) and
  `./gradlew :dovo_library:testDebugUnitTest` from the app's `android/` project.
- Timing tests carry the `benchmark` tag (`dart_test.yaml`).
