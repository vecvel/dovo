// OWNER: S5-Q
//
// The S5 gate's accessibility matrix (BUILD_PLAN v1.2 §1A S5-Q, QA-105 scope for the slice; the
// slice's share of AIS-38's "VoiceOver and TalkBack passes on U1, U5, U6, U8, U9, U11, U16"). The
// ticket matrices (transcript, rich text, timing, presets, emoji/karaoke, subtitle files, fonts)
// already check overflow, the owner UI rules, neutral borders and 44 px heights on the ARCH §17.9
// surfaces; none of them runs Flutter's accessibility guidelines. This file opens every new S5
// surface through its real entry (the registry action, the panel route, the sheet button) in the
// tickets' own rigs and checks, on the owner's phone (402×874 @1.0 and @1.35, iOS), the narrowest
// phone (280×500 @0.85 and @1.35) and a desktop-class window (1280×800 @1.35):
//
//   * no exception (overflow) while the surface is shown;
//   * every tappable semantics node has a label (`labeledTapTargetGuideline`);
//   * every tappable node is at least 44×44 (`iOSTapTargetGuideline`, the owner's 44 px rule);
//   * text contrast meets WCAG AA on the phone at 1.0 (`textContrastGuideline`).
//
// Surfaces: the transcript view (U5), the open rich cue editor with its style toolbar (U6), the cue
// section with placement, speaker and word timings (U6/U8), the speaker editor (U8), the Style
// section's preset row and the presets sheet (U17), the Karaoke sheet (U14), Remove emojis and the
// emoji review (U15), Settings › Video editor › Fonts with an imported font (U16).

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderContainer;
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_prefs.dart';
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/panels/presets/preset_tile.dart' show PresetsKeys;
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart' show TranscriptViewKeys;
import 'package:danaview_editor/src/settings/fonts_settings_section.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../panels/karaoke/karaoke_rig.dart';
import '../panels/presets/presets_rig.dart';
import '../support/support.dart';
import '../text/fonts_v2/fonts_v2_support.dart';

/// The S5-Q surfaces (see the file header).
const List<EditorSurface> _surfaces = [
  EditorSurface(Size(402, 874), platform: TargetPlatform.iOS),
  EditorSurface(Size(402, 874), textScale: 1.35, platform: TargetPlatform.iOS),
  EditorSurface(Size(280, 500), textScale: 0.85, platform: TargetPlatform.iOS),
  EditorSurface(Size(280, 500), textScale: 1.35, platform: TargetPlatform.iOS),
  EditorSurface(Size(1280, 800), textScale: 1.35, platform: TargetPlatform.iOS),
];

/// Runs [body] once per S5-Q surface with semantics on; flags and toasts reset whatever happens.
void _matrix(String description, Future<void> Function(WidgetTester tester, EditorSurface surface) body) {
  for (final surface in _surfaces) {
    testWidgets('$description · ${surface.name}', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await body(tester, surface);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        semantics.dispose();
        resetFlags();
        resetKaraokeFlags();
      }
    });
  }
}

/// The checks of the file header on what is on screen now.
Future<void> _a11y(WidgetTester tester, EditorSurface surface, String what) async {
  expect(tester.takeException(), isNull, reason: '$what: no exception (overflow)');
  await expectLater(tester, meetsGuideline(labeledTapTargetGuideline), reason: '$what: every tappable node is labelled');
  await expectLater(tester, meetsGuideline(iOSTapTargetGuideline), reason: '$what: every tappable node is ≥ 44×44');
  if (surface.size.width < 500 && surface.textScale == 1.0) {
    await expectLater(tester, meetsGuideline(textContrastGuideline), reason: '$what: text contrast');
  }
}

/// Runs [action] through the registry as a tool tile would, with [context] below the editor scope.
Future<void> _invoke(WidgetTester tester, ProviderContainer container, ProjectId id, EditorActionId action) async {
  final registry = container.read(editorActionRegistryProvider);
  final ctx = WidgetActionContext.container(projectId: id, context: tester.element(find.byType(SubtitlesPanel)), container: container);
  expect(registry.spec(action).isEnabled(ctx), isTrue, reason: '${action.name} enabled');
  registry.invoke(action, ctx);
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  _matrix('U5 transcript view', (tester, surface) async {
    await TranscriptRig.pump(tester, surface: surface);
    expect(find.byKey(TranscriptViewKeys.scroll), findsOneWidget);
    await _a11y(tester, surface, 'transcript');
  });

  _matrix('U6 rich cue editor with the style toolbar', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    await rig.edit(Tr.t1);
    expect(find.byKey(TranscriptViewKeys.editing), findsOneWidget);
    await _a11y(tester, surface, 'rich cue editor');
  });

  _matrix('U6/U8 cue section (placement, speaker, word timings)', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface, open: const SubtitlesInspector(track: Tr.t, cue: Tr.t1, section: SubtitlesPanelSection.cue));
    rig.editor.select(Tr.t1);
    await tester.pump();
    await _a11y(tester, surface, 'cue section');
  });

  _matrix('U8 speaker editor', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    rig.editor.select(Tr.t1);
    await tester.pump();
    await _invoke(tester, rig.container, rig.id, EditorActionId.speakers);
    expect(find.byKey(const ValueKey<String>('speakers.editor')), findsOneWidget);
    await _a11y(tester, surface, 'speaker editor');
  });

  _matrix('U17 Style section preset row and the presets sheet', (tester, surface) async {
    final world = PresetsWorld();
    final rig = await pumpPresetsRig(tester, store: world.store(), surface: surface);
    // On a short phone the row is below the fold of the Style section.
    final row = find.byKey(PresetsKeys.styleRow);
    if (row.evaluate().isEmpty) {
      await tester.scrollUntilVisible(row, 120, scrollable: find.descendant(of: find.byType(SubtitlesPanel), matching: find.byType(Scrollable)).first);
    }
    await tester.ensureVisible(row);
    await tester.pump();
    expect(row, findsOneWidget);
    await _a11y(tester, surface, 'style section preset row');
    await openSheet(rig);
    expect(find.byKey(PresetsKeys.sheet), findsOneWidget);
    await _a11y(tester, surface, 'presets sheet');
  });

  _matrix('U14 Karaoke sheet', (tester, surface) async {
    final rig = await KaraokeRig.pump(tester, surface: surface);
    rig.editor.selectAt(Kr.k, -1);
    await tester.pump();
    await _invoke(tester, rig.container, rig.id, EditorActionId.karaokeSettings);
    expect(find.byKey(const ValueKey<String>('karaoke.section')), findsOneWidget);
    await _a11y(tester, surface, 'karaoke sheet');
  });

  _matrix('U15 Remove emojis', (tester, surface) async {
    final rig = await KaraokeRig.pump(tester, surface: surface);
    rig.editor.selectAt(Kr.k, -1);
    await tester.pump();
    await _invoke(tester, rig.container, rig.id, EditorActionId.removeEmojis);
    expect(find.byKey(const ValueKey<String>('removeEmojis.sheet')), findsOneWidget);
    await _a11y(tester, surface, 'remove emojis');
  });

  _matrix('U15 emoji review', (tester, surface) async {
    final rig = await KaraokeRig.pump(tester, surface: surface);
    rig.editor.selectAt(Kr.k, -1);
    await tester.pump();
    await _invoke(tester, rig.container, rig.id, EditorActionId.reviewEmojis);
    expect(find.byKey(const ValueKey<String>('emojiReview.sheet')), findsOneWidget);
    await _a11y(tester, surface, 'emoji review');
  });

  _matrix('U16 Settings › Video editor › Fonts with an imported font', (tester, surface) async {
    enableFontsV2();
    final w = FontWorld();
    await tester.runAsync(() => w.seed('BebasNeue-Regular.ttf'));
    final harness = EditorTestHarness(prefs: EditorPrefs.memory(), overrides: w.overrides);
    await harness.pumpApp(
      tester,
      DefaultTextStyle(
        style: DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family),
        child: ColoredBox(
          color: DanaviewColors.background,
          child: SingleChildScrollView(padding: const EdgeInsets.all(16), child: const FontsSettingsSection()),
        ),
      ),
      surface: surface,
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    });
    await settleLibrary(tester);
    expect(find.byKey(FontsSettingsSection.sectionKey), findsOneWidget);
    expect(find.byKey(FontsSettingsSection.importKey), findsOneWidget);
    await _a11y(tester, surface, 'fonts settings');
  });
}
