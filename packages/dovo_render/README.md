<!-- OWNER: API-01 (API-02 plan sync/transport, API-03 math + reference renderer, API-04 render prep own their directories). -->
# dovo_render

The render contract of the video and photo editors (ARCH §12): `EditorEngine`, preview sessions,
media services and jobs, export (incl. `whenDetached`, `resume`, `consumeJobRecord`; D-22, D-39),
recorder, platform services, capabilities (`tier`, `maxVisualSequences`, `maxTextureSize`) and
typed failures, plus what engines render: the RenderPlan and its codec, validator and diff, time
and ids, placement geometry, the text layout spec, export and encode settings, the photo recipe,
colour, beauty and the content fonts. No native code, no `dart:io`, no platform channels (a future bridge goes in `lib/src/bridge/`); depends
only on `flutter`, `characters`, `collection`, `crypto`, `meta` and dovo_data's files barrel
(ARCH §4.2 rule 3). The video editor's core compiles its projects to plans with these types.

Barrels:

- `plan.dart`, `photo.dart`, `beauty.dart`: pure Dart (no Flutter), so the dovo_video core and the
  engines' Dart sides can use them.
- `dovo_render.dart`: the Flutter engine contract; `fonts.dart`: the content fonts.

`package:dovo_render/testing.dart` exports:

- `FakeEditorEngine`: deterministic, in-memory. The preview clock moves only through
  `FakePreviewSession.advanceFrames`; plans are validated like a native engine (`planInvalid`);
  patches check `from` (`planOutOfSync`) and classify structural changes; jobs and exports are
  scriptable (`FakeMediaJob.report/complete/fail`, `FakeExportJob`, `exporter.records`);
  `failNext['preview.seek']` etc. inject one failure per method name (see `FakeCallLog`); every
  call is logged in `calls`.
- `checkEngineContract(engine, {settle, exportOutputPath})`: the framework-free contract kit
  (clock `seq` rules, exact-seek acks on the frame grid, patch revision semantics, transients never
  touching the revision, job cancel semantics, export reattach, one-shot records). It returns the
  list of violations; run it against the fake, a mocked-channel `MobileEditorEngine` and the real
  plugin (ENG-09).
- `FakeTexturePlaceholder`: stands in for `Texture` in widget tests.
- `randomRecipe(seed)`: seeded random photo recipes for codec and schema tests.

D-33 placeholders (`// OWNER:` headers, members throw `UnimplementedError`): `plan_transport.dart`
(API-02), `math/`, `reference/` (API-03), `render_prep/` (API-04). Plan sync, which compiles the
video project, lives in dovo_video (`lib/src/editor/state/plan_sync.dart`).
