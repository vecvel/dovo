# dovo_ai

Dovo's AI, cloud and on-device, in one Flutter plugin (iOS and Android).

| Library | Folder | What |
|---|---|---|
| — | `lib/src/core` | AI Studio switch, feature registry, shared client, usage ledger, key store port |
| `providers.dart` | `lib/src/providers` | provider contracts, send consent, the HTTPS transport, bring-your-own-key adapters (pure Dart) |
| `studio.dart` | `lib/src/studio` | the editor's AI actions on captions: plan, disclose, send, review (no widgets) |
| `transcription.dart` | `lib/src/transcription` | speech models for Auto captions: catalog, consent, downloads, resource governor, transcript cache (no widgets); the captions pipeline is the video editor's |
| `speech.dart` | `lib/src/speech`, `src/`, `ios/`, `android/` | on-device speech recognition behind the C ABI in `src/dv_whisper.h`; device profile channel |
| `faces.dart` | `lib/src/faces`, `pigeons/` | face mesh, pose and segmentation trackers (beauty suite) |

The folder rules are checked by `test/architecture/dependency_rules_test.dart` at the repo root.

- iOS: `tool/speech/build_ios_xcframework.sh --if-missing` builds `ios/Frameworks/WhisperCore.xcframework`
  (git-ignored) before the first build.
- FFI bindings: `dart run ffigen --config ffigen.yaml` → `lib/src/speech/ffi/dv_whisper_bindings.g.dart`.
- Captions quality: `packages/dovo_editor/tool/captions/` (see its README).
