# dovo_data

Dovo's models, storage and SQLite in one Flutter package.

| Library | Folder | What |
|---|---|---|
| `domain.dart` | `lib/src/domain` | media sources, playback and queue state, tracks, profiles, library roots (pure Dart) |
| `data.dart` | `lib/src/data` | storage roots, library/profile/session repositories, scanner and natural sort, media and document inspectors, speed test and stream probe |
| `sqlite.dart` | `lib/src/sqlite`, `src/`, `android/` | SQLite bindings over the OS SQLite (pure Dart); on Android `libdovo_sqlite.so`, built from the public-domain amalgamation in `src/` |

The folder rules are checked by `test/architecture/dependency_rules_test.dart` at the repo root
(rule B).
