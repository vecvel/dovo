<!-- OWNER: API-01 (API-02 plan sync/transport, API-03 math + reference renderer, API-04 render prep own their directories). -->
# dovo_render

The render contract of the video and photo editors (ARCH §12): `RenderEngine`, preview sessions,
media services and jobs, export (incl. `whenDetached`, `resume`, `consumeJobRecord`; D-22, D-39),
recorder, platform services, capabilities (`tier`, `maxVisualSequences`, `maxTextureSize`) and
typed failures, plus what engines render: the RenderPlan and its codec, validator and diff, time
and ids, placement geometry, the text layout spec, export and encode settings, the photo recipe,
colour, beauty and the content fonts. The contract has no `dart:io` and no platform channels; it
depends only on `flutter`, `characters`, `collection`, `crypto`, `meta` and dovo_data's files
barrel (ARCH §4.2 rule 3). The video editor's core compiles its projects to plans with these types.

It is also the Flutter plugin (iOS + Android) that bridges the contract to the native render layer
of `dovo_media_engine` (ENGINE_TODO §7.2 step 7): `lib/bridge.dart` and `lib/src/bridge/` hold
`MobileRenderEngine`, which implements the engine root over the Pigeon host APIs, the
`EngineEventRouter` (one event stream, demultiplexed by session and job id with the ARCH §12.6
rate limits), the mobile services and `error_mapper.dart` (every channel error becomes an
`EngineFailure`). Only the app root and the plugin's example host import the bridge
(architecture rules 4 and 7). The native side is a thin adapter: `ios/Classes/Glue/`
(`DovoRenderPlugin`, the host API implementations, the generated `EngineApi.g.swift`, the
conversions between the messages and the engine's values in `EngineMessages.swift`, and Flutter's
side of the engine's seams in `FlutterHost.swift`) and
`android/src/main/kotlin/com/vecvel/dovo/render/` (`DovoRenderPlugin`, `glue/`, `pigeon/`). The
render layer they drive is media engine code with its own plain values and no Flutter types:
`packages/dovo_media_engine/apple/Render/` (built in the `DovoMediaEngine` Swift package and pod)
and `packages/dovo_media_engine/android/src/*/kotlin/com/vecvel/dovo/engine/render/` (the
`:dovo_media_engine` Gradle module).

The Pigeon surface is `pigeons/engine_api.dart` (pigeon ^29.0.0, callback-style `@asyncCallback`
host methods). The generated Dart (`lib/src/bridge/pigeon/engine_api.g.dart`), Swift and Kotlin
files are committed, and `test/bridge/glue/pigeon_regeneration_test.dart` fails when they drift.
Regenerate from this directory with `dart run pigeon --input pigeons/engine_api.dart`.

`example/` is the plugin's host app: its iOS RunnerTests and Android JVM and instrumented suites
test the bridge and the engine's render layer, with the shared fixtures in `test_fixtures/`.

Barrels:

- `plan.dart`, `photo.dart`, `beauty.dart`: pure Dart (no Flutter), so the dovo_video core and the
  engines' Dart sides can use them.
- `dovo_render.dart`: the Flutter engine contract; `fonts.dart`: the content fonts.

`package:dovo_render/testing.dart` exports:

- `FakeRenderEngine`: deterministic, in-memory. The preview clock moves only through
  `FakePreviewSession.advanceFrames`; plans are validated like a native engine (`planInvalid`);
  patches check `from` (`planOutOfSync`) and classify structural changes; jobs and exports are
  scriptable (`FakeMediaJob.report/complete/fail`, `FakeExportJob`, `exporter.records`);
  `failNext['preview.seek']` etc. inject one failure per method name (see `FakeCallLog`); every
  call is logged in `calls`.
- `checkEngineContract(engine, {settle, exportOutputPath})`: the framework-free contract kit
  (clock `seq` rules, exact-seek acks on the frame grid, patch revision semantics, transients never
  touching the revision, job cancel semantics, export reattach, one-shot records). It returns the
  list of violations; run it against the fake, a mocked-channel `MobileRenderEngine` and the real
  plugin (ENG-09).
- `FakeTexturePlaceholder`: stands in for `Texture` in widget tests.
- `randomRecipe(seed)`: seeded random photo recipes for codec and schema tests.

D-33 placeholders (`// OWNER:` headers, members throw `UnimplementedError`): `plan_transport.dart`
(API-02), `math/`, `reference/` (API-03), `render_prep/` (API-04). Plan sync, which compiles the
video project, lives in dovo_video (`lib/src/editor/state/plan_sync.dart`).
