// OWNER: S5-W
//
// The S5 gate's root wiring test (BUILD_PLAN v1.2 §1A S5-W; the slice's share of AIS-37 and
// INT-106): the rich subtitles (AIS-02…AIS-27, on-device only) reached through the app root's own
// composition (`editorAppOverrides` of lib/main.dart → `EditorBootstrap.overridesFor` →
// `EditorBootstrap.richSubtitleOverrides`), present with
// `DOVO_AUTO_CAPTIONS` on exactly where the editor exists (iOS, Android), absent with it off,
// and never on desktop. `DOVO_AI_STUDIO` stays off: no AI action appears with the S5 flag set.
// Only the platform leaves are fakes (the editor engine, the speech service).
//
// Surfaces: the transcript view, rich text styles and cue placement, speakers, the timing tools,
// karaoke and the emoji tools, caption presets (editor actions); the imported-font library and the
// caption preset store over the runtime's roots (fonts v2: picker, import, missing-font banner;
// presets sheet and the Style section's preset row); Settings › Video editor › Fonts and Auto
// captions; SRT/VTT import mapping and file options (AIS-21); the v1 font picker's Noto rows; the
// licences of the bundled Noto script fonts (every build).
//
// Run plain (the flag is set per group through the editor's test override) and with
// `--dart-define=DOVO_EDITOR=true --dart-define=DOVO_AUTO_CAPTIONS=true`.

// The S5 surfaces are reached through their own entry files under lib/src/ (the editor barrel is
// UX-01's and stays unchanged).
// ignore_for_file: implementation_imports, depend_on_referenced_packages

import 'dart:io';

import 'package:dovo/app.dart';
import 'package:dovo/main.dart' show editorAppOverrides;
import 'package:dovo/router/app_router.dart' show editorSettingsLocation, registerAppLicenses;
import 'package:dovo/wiring/rich_subtitles_wiring.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_video/editor.dart';
import 'package:dovo_video/src/editor/actions/editor_action_registry.dart';
import 'package:dovo_video/src/editor/contracts/contracts.dart';
import 'package:dovo_video/src/editor/panels/font_picker.dart';
import 'package:dovo_video/src/editor/panels/subtitle_io.dart';
import 'package:dovo_video/src/editor/state/presets_controller.dart' show presetStoreOrNullProvider, presetsControllerProvider;
import 'package:dovo_video/src/editor/text/font_catalog.dart' show FontCatalog;
import 'package:dovo_video/src/editor/text/font_library_controller.dart'
    show fontLibraryControllerProvider, fontLibraryStoreOrNullProvider;
import 'package:dovo_video/src/settings/captions_settings_section.dart' show CaptionsSettingsSection;
import 'package:dovo_video/src/settings/fonts_settings_section.dart' show FontsSettingsSection;
import 'package:dovo_video/core/formats.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/store.dart';
import 'package:dovo_video/core/testing.dart' show MemoryStoreFs;
import 'package:dovo_render/plan.dart';
import 'package:dovo_features/dovo_features.dart' show storageContributorsProvider;
import 'package:dovo_video/captions_testing.dart' show FakeTranscriptionService;
import 'package:dovo_render/testing.dart' show FakeEditorEngine;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../library_test_utils.dart';

// ---------------------------------------------------------------------------------------------
// The S5 surfaces.
// ---------------------------------------------------------------------------------------------

/// Every editor action S5 adds (AIS-17…AIS-20, AIS-26), bound in `wiring/action_bindings.dart`.
const Set<EditorActionId> _s5Actions = {
  EditorActionId.transcriptView,
  EditorActionId.cueStyleBold,
  EditorActionId.cueStyleItalic,
  EditorActionId.cueStyleUnderline,
  EditorActionId.cueStyleClear,
  EditorActionId.cuePlacement,
  EditorActionId.speakers,
  EditorActionId.splitCueAtCursor,
  EditorActionId.mergeCueWithPrevious,
  EditorActionId.snapCueToSpeech,
  EditorActionId.estimateWordTimings,
  EditorActionId.karaokeSettings,
  EditorActionId.removeEmojis,
  EditorActionId.reviewEmojis,
  EditorActionId.subtitlePresets,
};

/// The S5 actions that carry a shortcut while the flag is on (T, ⌘/Ctrl+Enter).
const Set<EditorActionId> _s5Shortcuts = {EditorActionId.transcriptView, EditorActionId.splitCueAtCursor};

/// An action context for the visibility predicates (they read only the flag).
final class _BareContext implements EditorActionContext {
  const _BareContext();

  @override
  BuildContext get context => throw UnimplementedError();

  @override
  ProjectId get projectId => const ProjectId('pj_s5');

  @override
  T read<T>(ProviderListenable<T> provider) => throw UnimplementedError();

  @override
  EditorActionSource get source => EditorActionSource.button;
}

Uint8List _fixture(String name) => File('packages/dovo_video/test/core/fixtures/subtitles_v2/$name').readAsBytesSync();

const SpeakerId _anna = SpeakerId('sp_anna');

/// A caption track with a style span, word timings and a named speaker shown as a prefix (D-54's
/// automatic speaker names apply).
Track _richTrack() => Track(
      id: const TrackId('tr_rich'),
      kind: TrackKind.subtitle,
      name: 'Rich',
      subtitle: const SubtitleTrackData(
        language: 'en',
        speakers: [Speaker(id: _anna, name: 'Anna')],
        speakerDisplay: SpeakerDisplay.prefix,
      ),
      items: const [
        SubtitleCue(
          id: ItemId('cu_1'),
          start: 1000000,
          duration: 2000000,
          text: 'Hello there',
          spans: [CueSpan(GraphemeRange(0, 5), CueStyleOverride(underline: true))],
          words: [CueWord(GraphemeRange(0, 5), 0, 500000), CueWord(GraphemeRange(6, 11), 500000, 1000000)],
          speaker: _anna,
        ),
      ],
    );

// ---------------------------------------------------------------------------------------------
// The app root's composition.
// ---------------------------------------------------------------------------------------------

/// The editor overrides of the app root (`editorAppOverrides` of lib/main.dart) over a real
/// runtime in [support] (local file system, as in the app), the speech service faked.
Future<({EditorRuntime runtime, List<Override> overrides})> _rootComposition(Directory support) async {
  final roots = StoreRoots(support: '${support.path}/support', cache: '${support.path}/cache', documents: '${support.path}/documents');
  final runtime = await EditorBootstrap.createRuntime(
    engine: FakeEditorEngine(validatePlans: false),
    roots: roots,
    prefs: EditorPrefs.memory(),
    startGc: false,
    listenToLifecycle: false,
  );
  return (
    runtime: runtime,
    overrides: editorAppOverrides(runtime, transcription: EditorFlags.autoCaptionsEnabled ? FakeTranscriptionService() : null),
  );
}

void _setFlags({required TargetPlatform platform, required bool richSubtitles}) {
  debugDefaultTargetPlatformOverride = platform;
  EditorFlags.debugEditorOverride = true;
  EditorFlags.debugAutoCaptionsOverride = richSubtitles;
  EditorFlags.debugAiStudioOverride = false;
}

void _resetFlags() {
  debugDefaultTargetPlatformOverride = null;
  EditorFlags.debugEditorOverride = null;
  EditorFlags.debugAutoCaptionsOverride = null;
  EditorFlags.debugAiStudioOverride = null;
}

/// The booted app (DovoApp) with the root composition over an in-memory editor store; the S5
/// stores are composed again over the same memory file system (a later override wins), so the
/// widget test needs no real I/O.
final class _App {
  _App(this.tester, this.env, this.container, this.runtime);

  final WidgetTester tester;
  final LibraryTestEnv env;
  final ProviderContainer container;
  final EditorRuntime? runtime;

  static Future<_App> pump(WidgetTester tester, {required TargetPlatform platform, required bool richSubtitles}) async {
    _setFlags(platform: platform, richSubtitles: richSubtitles);
    useSurface(tester, const TestSurface(Size(390, 1600), 1.0));
    final env = await LibraryTestEnv.create();
    final fs = MemoryStoreFs();
    EditorRuntime? runtime;
    final List<Override> editor;
    if (EditorAvailability.platform is EditorSupported) {
      runtime = await EditorBootstrap.createRuntime(
        engine: FakeEditorEngine(validatePlans: false),
        roots: const StoreRoots(support: '/fake/support', cache: '/fake/cache', documents: '/fake/documents'),
        prefs: EditorPrefs.memory(),
        fs: fs,
        startGc: false,
        listenToLifecycle: false,
      );
      editor = editorAppOverrides(runtime, transcription: richSubtitles ? FakeTranscriptionService() : null);
    } else {
      editor = EditorBootstrap.unavailable();
    }
    final container = ProviderContainer(overrides: [...env.overrides, ...editor]);
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const DovoApp()));
    await pumpFrames(tester);
    return _App(tester, env, container, runtime);
  }

  Future<void> go(String location) async {
    GoRouter.of(tester.element(find.byType(Navigator).first)).go(location);
    await pumpFrames(tester, count: 12);
  }

  String get location => GoRouter.of(tester.element(find.byType(Navigator).first)).state.uri.toString();

  Future<void> dispose() async {
    DovoToast.dismiss();
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester, count: 20);
    await runtime?.dispose();
    container.dispose();
    await env.dispose();
    _resetFlags();
  }
}

/// The page's own (vertical) scroll view; choice tabs inside it may scroll sideways.
final _pageScroll = find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).last;

void main() {
  tearDown(_resetFlags);

  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('s5_wiring_'));
  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('rich subtitles off (DOVO_AUTO_CAPTIONS=false): the 1.1 editor', () {
    test('no S5 override; no font library, no presets; every S5 action hidden, unrunnable, without a shortcut', () async {
      _setFlags(platform: TargetPlatform.iOS, richSubtitles: false);
      final root = await _rootComposition(temp);
      addTearDown(root.runtime.dispose);
      expect(richSubtitlesWired, isFalse);
      expect(EditorBootstrap.richSubtitleOverrides(root.runtime), isEmpty);
      final c = ProviderContainer(overrides: root.overrides);
      addTearDown(c.dispose);
      expect(
        () => c.read(fontLibraryProvider),
        throwsA(isA<ProviderException>().having((e) => e.exception, 'exception', isA<EditorNotConfiguredError>())),
      );
      expect(
        () => c.read(subtitlePresetStoreProvider),
        throwsA(isA<ProviderException>().having((e) => e.exception, 'exception', isA<EditorNotConfiguredError>())),
      );
      expect(c.read(fontLibraryStoreOrNullProvider), isNull);
      expect(c.read(presetStoreOrNullProvider), isNull);
      expect(c.read(fontLibraryControllerProvider).available, isFalse);
      expect(c.read(presetsControllerProvider).available, isFalse);

      final registry = c.read(editorActionRegistryProvider);
      const ctx = _BareContext();
      for (final id in _s5Actions) {
        final spec = registry.spec(id);
        expect(spec.isVisible(ctx), isFalse, reason: id.name);
        expect(spec.combos, isEmpty, reason: id.name);
        expect(registry.invoke(id, ctx), EditorActionResult.hidden, reason: id.name);
      }
      expect(registry.shortcutSpecs.map((s) => s.id).toSet().intersection(_s5Actions), isEmpty);
      // Nothing was created for S5 under the support root.
      expect(Directory(FileFontLibraryStore.directoryOf(root.runtime.roots)).existsSync(), isFalse);
      expect(File(FilePresetStore.pathOf(root.runtime.roots)).existsSync(), isFalse);
    });

    test('SRT/VTT are 1.1\'s: the import reads the v1 cues (no spans, words or speakers), every file is v1', () {
      _setFlags(platform: TargetPlatform.iOS, richSubtitles: false);
      for (final name in ['karaoke.vtt', 'voices.vtt', 'styles.vtt']) {
        final result = SubtitleCodec.parse(_fixture(name), hint: SubtitleFormat.vtt);
        expect(result.richCues, isNotEmpty, reason: '$name: the v2 codec reads it');
        final drafts = SubtitleIo.draftsOf(result);
        expect(drafts.map((d) => (d.range, d.text)), [for (final c in result.cues) if (c.endUs >= c.startUs) (TimeRange(c.startUs, c.endUs), c.text)],
            reason: name);
        expect(drafts.every((d) => d.spans.isEmpty && d.words.isEmpty), isTrue, reason: name);
        expect(SubtitleIo.draftSpeakersOf(result).every((s) => s == null), isTrue, reason: name);
      }
      final track = _richTrack();
      for (final format in SubtitleFormat.values) {
        expect(SubtitleIo.fileBytesOf(track, format), SubtitleCodec.serialize(SubtitleIo.cuesOf(track), format), reason: format.name);
        expect(SubtitleIo.fileBytesOf(track, format, SubtitleFileOptions.all), SubtitleCodec.serialize(SubtitleIo.cuesOf(track), format),
            reason: '${format.name}: no option applies with the flag off');
      }
    });

    testWidgets('Settings › Video editor has no Fonts or Auto captions section', (tester) async {
      final app = await _App.pump(tester, platform: TargetPlatform.iOS, richSubtitles: false);
      try {
        await app.go(editorSettingsLocation);
        expect(app.location, editorSettingsLocation);
        expect(find.byType(EditorSettingsScreen), findsOneWidget);
        expect(find.byKey(FontsSettingsSection.sectionKey), findsNothing);
        expect(find.byType(CaptionsSettingsSection), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('the v1 font picker lists the ten curated families, no Noto', (tester) async {
      EditorFlags.debugAutoCaptionsOverride = false;
      useSurface(tester, const TestSurface(Size(390, 3200), 1.0));
      await tester.pumpWidget(MaterialApp(
        theme: DovoTheme.darkTheme,
        home: ColoredBox(
          color: DovoColors.background,
          child: SingleChildScrollView(child: FontPicker(catalog: FontCatalog.instance, selectedId: 'figtree', onSelected: (_) {})),
        ),
      ));
      await tester.pump();
      for (final f in contentFontFamilies) {
        expect(find.byKey(FontPicker.rowKey(f.id)), findsOneWidget, reason: f.id);
      }
      for (final f in notoFontFamilies) {
        expect(find.byKey(FontPicker.rowKey(f.id)), findsNothing, reason: f.id);
      }
    });
  });

  group('rich subtitles on (DOVO_AUTO_CAPTIONS=true, DOVO_AI_STUDIO=false)', () {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      test('${platform.name}: the root composition wires the font library and the preset store over the runtime roots', () async {
        _setFlags(platform: platform, richSubtitles: true);
        final root = await _rootComposition(temp);
        addTearDown(root.runtime.dispose);
        expect(richSubtitlesWired, isTrue);
        expect(EditorBootstrap.richSubtitleOverrides(root.runtime), hasLength(2));
        final c = ProviderContainer(overrides: root.overrides);
        addTearDown(c.dispose);

        final fonts = c.read(fontLibraryProvider);
        final presets = c.read(subtitlePresetStoreProvider);
        expect(fonts, isA<FileFontLibraryStore>());
        expect(presets, isA<FilePresetStore>());
        expect((fonts as FileFontLibraryStore).roots, root.runtime.roots);
        expect((presets as FilePresetStore).roots, root.runtime.roots);
        expect(c.read(fontLibraryStoreOrNullProvider), same(fonts));
        expect(c.read(presetStoreOrNullProvider), same(presets));
        expect(c.read(fontLibraryControllerProvider).available, isTrue);
        expect(c.read(presetsControllerProvider).available, isTrue);
        // The Settings › Storage rows stay the editor's (S5 adds none).
        expect(c.read(storageContributorsProvider), isNotEmpty);

        // A real round trip in the app's folders: a font imported into the library, a preset saved.
        final picked = '${temp.path}/BebasNeue-Regular.ttf';
        File('packages/dovo_video/test/core/fixtures/fonts/BebasNeue-Regular.ttf').copySync(picked);
        final outcome = await fonts.importFile(picked, fileName: 'BebasNeue-Regular.ttf');
        expect(outcome, isA<FontImported>());
        expect(await fonts.list(), hasLength(1));
        final stored = Directory(FileFontLibraryStore.directoryOf(root.runtime.roots)).listSync().map((e) => e.path.split('/').last);
        expect(stored, contains('${(outcome as FontImported).font.sha256}.ttf'));
        expect(File(picked).existsSync(), isTrue, reason: 'the picked file is only read');
        await presets.save('Mine', const SubtitlePresetValues());
        expect(File(FilePresetStore.pathOf(root.runtime.roots)).existsSync(), isTrue);
        expect((await presets.list()).map((p) => p.name), ['Mine']);
        expect(FilePresetStore.pathOf(root.runtime.roots), startsWith(root.runtime.roots.editorSupport));
        expect(FileFontLibraryStore.directoryOf(root.runtime.roots), startsWith(root.runtime.roots.editorSupport));
      });

      test('${platform.name}: every S5 action is visible; T and ⌘/Ctrl+Enter are bound; no AI action', () async {
        _setFlags(platform: platform, richSubtitles: true);
        final root = await _rootComposition(temp);
        addTearDown(root.runtime.dispose);
        final c = ProviderContainer(overrides: root.overrides);
        addTearDown(c.dispose);
        final registry = c.read(editorActionRegistryProvider);
        const ctx = _BareContext();
        for (final id in _s5Actions) {
          expect(registry.spec(id).isVisible(ctx), isTrue, reason: id.name);
        }
        for (final id in _s5Shortcuts) {
          expect(registry.spec(id).combos, isNotEmpty, reason: id.name);
        }
        for (final id in EditorActionId.aiStudioActions) {
          expect(registry.spec(id).isVisible(ctx), isFalse, reason: '${id.name}: DOVO_AI_STUDIO stays off in S5');
          expect(registry.invoke(id, ctx), EditorActionResult.hidden, reason: id.name);
        }
      });
    }

    test('SRT/VTT v2: the import maps styles, words and speakers; the export applies the file options', () {
      _setFlags(platform: TargetPlatform.iOS, richSubtitles: true);
      final karaoke = SubtitleIo.draftsOf(SubtitleCodec.parse(_fixture('karaoke.vtt'), hint: SubtitleFormat.vtt));
      expect(karaoke.any((d) => d.words.isNotEmpty), isTrue);
      final styles = SubtitleIo.draftsOf(SubtitleCodec.parse(_fixture('styles.vtt'), hint: SubtitleFormat.vtt));
      expect(styles.any((d) => d.spans.isNotEmpty), isTrue);
      expect(SubtitleIo.draftSpeakersOf(SubtitleCodec.parse(_fixture('voices.vtt'), hint: SubtitleFormat.vtt)), contains('Anna'));
      final track = _richTrack();
      final v1 = SubtitleCodec.serialize(SubtitleIo.cuesOf(track), SubtitleFormat.vtt);
      expect(SubtitleIo.fileBytesOf(track, SubtitleFormat.vtt, SubtitleFileOptions.v1), v1);
      expect(SubtitleIo.fileBytesOf(track, SubtitleFormat.vtt), isNot(v1), reason: 'D-54 defaults: styling and the speaker name');
    });

    testWidgets('Settings › Video editor › Fonts and Auto captions are reached from the app root', (tester) async {
      final app = await _App.pump(tester, platform: TargetPlatform.iOS, richSubtitles: true);
      try {
        await app.go(editorSettingsLocation);
        expect(app.location, editorSettingsLocation);
        expect(find.byType(CaptionsSettingsSection), findsOneWidget);
        final fonts = find.byKey(FontsSettingsSection.sectionKey);
        await tester.scrollUntilVisible(fonts, 300, scrollable: _pageScroll);
        expect(fonts, findsOneWidget);
        // The note sits under the section's header; scroll on to it (lists stop flat at their ends,
        // so the header showing does not mean the rows under it are built yet).
        final empty = find.byKey(FontsSettingsSection.emptyKey);
        await tester.scrollUntilVisible(empty, 120, scrollable: _pageScroll);
        expect(find.byKey(FontsSettingsSection.importKey), findsOneWidget, reason: 'the engine picker and the library are wired');
        expect(empty, findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await app.dispose();
      }
    });
  });

  group('desktop: the editor is hidden (v1.1 D-17)', () {
    for (final platform in [TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux]) {
      testWidgets('${platform.name}: no S5 store or action, whatever the flag', (tester) async {
        final app = await _App.pump(tester, platform: platform, richSubtitles: true);
        try {
          expect(app.runtime, isNull);
          expect(app.container.read(editorRuntimeProvider), isNull);
          expect(
            () => app.container.read(fontLibraryProvider),
            throwsA(isA<ProviderException>().having((e) => e.exception, 'exception', isA<EditorNotConfiguredError>())),
          );
          expect(
            () => app.container.read(subtitlePresetStoreProvider),
            throwsA(isA<ProviderException>().having((e) => e.exception, 'exception', isA<EditorNotConfiguredError>())),
          );
          expect(app.container.read(fontLibraryControllerProvider).available, isFalse);
          expect(app.container.read(presetsControllerProvider).available, isFalse);
          expect(tester.takeException(), isNull);
        } finally {
          await app.dispose();
        }
      });
    }
  });

  testWidgets('licences: every Noto script font is listed with its OFL text, in every build, downloaded or not', (tester) async {
    registerAppLicenses();
    registerAppLicenses();
    final entries = (await tester.runAsync(() => LicenseRegistry.licenses.toList()))!;
    expect(notoFontFamilies, hasLength(13), reason: 'the 13 Noto families of D-60, downloaded on demand');
    expect(notoFontFamilies.where((f) => f.isBundled), isEmpty);
    for (final f in notoFontFamilies) {
      final name = subtitleFontLicenseName(f.family);
      final matching = entries.where((e) => e.packages.contains(name)).toList();
      expect(matching, hasLength(1), reason: name);
      final text = matching.single.paragraphs.map((p) => p.text).join('\n');
      expect(text, contains('SIL Open Font License'), reason: name);
      expect(f.licenseAsset, 'packages/dovo_render/noto/OFL.txt', reason: 'one shared text');
    }
    expect(File('packages/dovo_render/noto/OFL.txt').existsSync(), isTrue);
    // The curated content fonts stay listed, downloaded or not.
    for (final f in contentFontFamilies) {
      expect(entries.where((e) => e.packages.contains('${f.family} (video editor content font)')), hasLength(1), reason: f.family);
    }
  });
}
