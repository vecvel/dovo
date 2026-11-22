// OWNER: AIS-20
//
// The Karaoke sheet (AI_STUDIO_PLAN AIS-20, U14, D-68, D-69) driven through the captions panel's
// track menu and the action registry: mode, the metrics-neutral highlight fields, the word-timing
// counts, "Estimate missing timings" as one history entry (undo restores), the loop preview over
// the transport's loop range, a locked lane, and the flag gate.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/strings/karaoke_strings.dart';
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/inspector/inspector_rows.dart';
import 'package:danaview_editor/src/editor/panels/subtitles/karaoke_section.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor_core/eval.dart' show isMetricsNeutralHighlight;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetSubtitleStyle;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import 'karaoke_rig.dart';

Future<KaraokeRig> _openSheet(WidgetTester tester, {SubtitleTrackData data = const SubtitleTrackData()}) async {
  final rig = await KaraokeRig.pump(tester, data: data);
  await rig.menuRow(KaraokeStrings.menuItem);
  expect(find.byType(KaraokeSection), findsOneWidget);
  return rig;
}

Future<void> _pickMode(KaraokeRig rig, KaraokeMode mode) async {
  final control = find.descendant(of: key(KaraokeSectionKeys.mode), matching: find.text(KaraokeStrings.modeName(mode)));
  await rig.tester.ensureVisible(control);
  await rig.tester.pump();
  await rig.tester.tap(control);
  await rig.tester.pump();
}

InspectorColorRow _colorRow(WidgetTester tester, Key k) => tester.widget<InspectorColorRow>(find.byKey(k));

void main() {
  testKaraoke('the track menu offers Karaoke…, Remove all emojis… and Review emojis… with the flag on', (tester) async {
    final rig = await KaraokeRig.pump(tester);
    await rig.openMenu();
    expect(find.text(KaraokeStrings.menuItem), findsOneWidget);
    expect(find.text(EmojiStrings.removeMenuItem), findsOneWidget);
    expect(find.text(EmojiStrings.reviewMenuItem), findsOneWidget);
  });

  testKaraoke('with the flag off the menu and the registry show none of them (1.1 unchanged)', (tester) async {
    final rig = await KaraokeRig.pump(tester, flag: false);
    await rig.openMenu();
    expect(find.text(KaraokeStrings.menuItem), findsNothing);
    expect(find.text(EmojiStrings.removeMenuItem), findsNothing);
    expect(find.text(EmojiStrings.reviewMenuItem), findsNothing);
    final registry = rig.container.read(editorActionRegistryProvider);
    final ctx = WidgetActionContext.container(projectId: rig.id, context: tester.element(find.byType(SubtitlesPanel)), container: rig.container);
    for (final a in const [EditorActionId.karaokeSettings, EditorActionId.removeEmojis, EditorActionId.reviewEmojis]) {
      expect(registry.spec(a).isBound, isTrue, reason: a.name);
      expect(registry.spec(a).isVisible(ctx), isFalse, reason: a.name);
      expect(registry.invoke(a, ctx), EditorActionResult.hidden, reason: a.name);
    }
  });

  testKaraoke('the karaokeSettings action opens the sheet for the caption target lane', (tester) async {
    final rig = await KaraokeRig.pump(tester);
    rig.editor.select(Kr.k2);
    await tester.pump();
    final registry = rig.container.read(editorActionRegistryProvider);
    final ctx = WidgetActionContext.container(projectId: rig.id, context: tester.element(find.byType(SubtitlesPanel)), container: rig.container);
    expect(registry.spec(EditorActionId.karaokeSettings).isEnabled(ctx), isTrue);
    registry.invoke(EditorActionId.karaokeSettings, ctx);
    await rig.settle();
    final section = tester.widget<KaraokeSection>(find.byType(KaraokeSection));
    expect(section.track, Kr.k);
  });

  testKaraoke('mode: one history entry per change, undo restores off', (tester) async {
    final rig = await _openSheet(tester);
    expect(rig.data(Kr.k).karaoke.mode, KaraokeMode.off);
    final before = rig.entries;
    await _pickMode(rig, KaraokeMode.progressive);
    expect(rig.data(Kr.k).karaoke.mode, KaraokeMode.progressive);
    expect(rig.entries, before + 1);
    expect(find.text(KaraokeStrings.modeHint(KaraokeMode.progressive)), findsOneWidget);
    await _pickMode(rig, KaraokeMode.fill);
    expect(rig.data(Kr.k).karaoke.mode, KaraokeMode.fill);
    expect(rig.entries, before + 2);
    rig.editor.undo();
    rig.editor.undo();
    await tester.pump();
    expect(rig.data(Kr.k).karaoke, KaraokeSettings.off);
  });

  testKaraoke('highlight colour, glyph background and outline colour write metrics-neutral highlights', (tester) async {
    final rig = await _openSheet(tester, data: const SubtitleTrackData(style: SubtitleStyle(outline: StrokeStyle(color: 0xFF000000, widthPt: 3))));
    await _pickMode(rig, KaraokeMode.progressive);
    // Highlight colour (a discrete pick: one entry).
    final before = rig.entries;
    _colorRow(tester, KaraokeSectionKeys.color).onChanged(const Color(0xFF00E5FF));
    await tester.pump();
    expect(rig.data(Kr.k).karaoke.highlight.color, 0xFF00E5FF);
    expect(rig.entries, before + 1);
    // Glyph background on, then its colour with opacity.
    await rig.tapKey(KaraokeSectionKeys.background);
    expect(rig.data(Kr.k).karaoke.highlight.highlight, const Opt<int>.value(KaraokeEdits.defaultGlyphBackground));
    _colorRow(tester, KaraokeSectionKeys.backgroundColor).onChanged(const Color(0x80202080));
    await tester.pump();
    expect(rig.data(Kr.k).karaoke.highlight.highlight, const Opt<int>.value(0x80202080));
    // Outline colour: the track outline's width, a colour of its own.
    await rig.tapKey(KaraokeSectionKeys.outline);
    expect(rig.data(Kr.k).karaoke.highlight.outline.value.widthPt, 3);
    _colorRow(tester, KaraokeSectionKeys.outlineColor).onChanged(const Color(0xFFFF4081));
    await tester.pump();
    expect(rig.data(Kr.k).karaoke.highlight.outline, const Opt<StrokeStyle>.value(StrokeStyle(color: 0xFFFF4081, widthPt: 3)));
    final h = rig.data(Kr.k).karaoke.highlight;
    expect(isMetricsNeutralHighlight(h), isTrue);
    expect((h.fontFamily, h.sizeScale, h.bold, h.italic, h.underline, h.strike), (null, null, null, null, null, null));
    // Switching both off returns to the caption's own.
    await rig.tapKey(KaraokeSectionKeys.background);
    await rig.tapKey(KaraokeSectionKeys.outline);
    expect(rig.data(Kr.k).karaoke.highlight, const CueStyleOverride(color: 0xFF00E5FF));
  });

  testKaraoke('the outline colour needs a track outline', (tester) async {
    final rig = await _openSheet(tester);
    expect(find.text(KaraokeStrings.outlineNeedsStyle), findsOneWidget);
    await rig.tapKey(KaraokeSectionKeys.outline);
    expect(rig.data(Kr.k).karaoke.highlight.outline.isInherit, isTrue);
    // Adding an outline in Style enables it.
    rig.editor.apply(SetSubtitleStyle(Kr.k, const SubtitleStyle(outline: StrokeStyle(widthPt: 2))));
    await tester.pump();
    expect(find.text(KaraokeStrings.outlineNeedsStyle), findsNothing);
    await rig.tapKey(KaraokeSectionKeys.outline);
    expect(rig.data(Kr.k).karaoke.highlight.outline.value, const StrokeStyle(color: 0xFFFFFFFF, widthPt: 2));
  });

  testKaraoke('word timings: counts, Estimate missing timings as one entry, undo restores', (tester) async {
    final rig = await _openSheet(tester);
    expect(find.text(KaraokeStrings.timingCounts(1, 1, 3)), findsOneWidget);
    expect(find.text('Word timings: 1 timed, 1 estimated, 3 without timings'), findsOneWidget);
    final before = rig.entries;
    final project = rig.project;
    await rig.tapKey(KaraokeSectionKeys.estimate);
    expect(rig.entries, before + 1, reason: 'one composite entry');
    for (final c in [Kr.k3, Kr.k4, Kr.k5]) {
      final cue = rig.cueOf(c)!;
      expect(cue.words, isNotEmpty, reason: '$c');
      expect(cue.words.every((w) => w.estimated), isTrue, reason: '$c');
      expect(cue.words.last.end, cue.duration);
    }
    expect(rig.cueOf(Kr.k1)!.words, singWords, reason: 'timed words untouched');
    expect(rig.cueOf(Kr.k2)!.words, helloWords);
    expect(find.text(KaraokeStrings.timingCounts(1, 4, 0)), findsOneWidget);
    final button = tester.widget<DanaviewButton>(key(KaraokeSectionKeys.estimate));
    expect(button.onPressed, isNull, reason: 'nothing left to estimate');
    expect(rig.editor.undo(), isTrue);
    await tester.pump();
    expect(rig.lane(Kr.k), project.tracks.firstWhere((t) => t.id == Kr.k), reason: 'undo restores the lane');
    expect(find.text(KaraokeStrings.timingCounts(1, 1, 3)), findsOneWidget);
  });

  testKaraoke('loop preview: loops the caption under the playhead and restores the loop range', (tester) async {
    final rig = await _openSheet(tester);
    await rig.real(() async => rig.playhead.seekExact(4 * s + 100000));
    expect(find.text(KaraokeStrings.loopTarget('00:00:04.00')), findsOneWidget);
    expect(rig.transport.loop.value, isNull);
    await tester.ensureVisible(key(KaraokeSectionKeys.loop));
    await tester.pump();
    await rig.real(() async {
      await tester.tap(key(KaraokeSectionKeys.loop));
    });
    expect(rig.transport.loop.value, const TimeRange(4 * s, 6 * s));
    final state = tester.state<KaraokeSectionState>(find.byType(KaraokeSection));
    expect(state.looping, isTrue);
    expect(find.text(KaraokeStrings.stopLoop), findsOneWidget);
    await rig.real(() async {
      await tester.tap(key(KaraokeSectionKeys.loop));
    });
    expect(state.looping, isFalse);
    expect(rig.transport.loop.value, isNull, reason: 'the earlier (empty) loop range is back');
    expect(rig.transport.playing.value, isFalse);
  });

  testKaraoke('closing the sheet while looping restores the previous loop range', (tester) async {
    final rig = await _openSheet(tester);
    await rig.real(() => rig.transport.setLoop(const TimeRange(20 * s, 30 * s)));
    await rig.real(() async => rig.playhead.seekExact(0));
    await tester.ensureVisible(key(KaraokeSectionKeys.loop));
    await tester.pump();
    await rig.real(() async {
      await tester.tap(key(KaraokeSectionKeys.loop));
    });
    expect(rig.transport.loop.value, const TimeRange(1 * s, 3 * s), reason: 'the next caption after the playhead');
    await rig.tapKey(KaraokeSectionKeys.done);
    await rig.settle();
    await rig.real(() async {});
    expect(find.byType(KaraokeSection), findsNothing);
    expect(rig.transport.loop.value, const TimeRange(20 * s, 30 * s));
  });

  testKaraoke('a locked lane shows its values with every control disabled', (tester) async {
    final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.locked));
    await rig.menuRow(KaraokeStrings.menuItem);
    expect(key(KaraokeSectionKeys.locked), findsOneWidget);
    final before = rig.entries;
    await _pickMode(rig, KaraokeMode.fill);
    expect(rig.data(Kr.locked).karaoke.mode, KaraokeMode.off);
    expect(rig.entries, before);
    expect(_colorRow(tester, KaraokeSectionKeys.color).enabled, isFalse);
    expect(tester.widget<InspectorToggleRow>(find.descendant(of: key(KaraokeSectionKeys.background), matching: find.byType(InspectorToggleRow))).onChanged,
        isNull);
  });

  testKaraoke('an empty lane says so and has nothing to estimate or loop', (tester) async {
    final rig = await KaraokeRig.pump(tester, open: const SubtitlesInspector(track: Kr.empty));
    await rig.menuRow(KaraokeStrings.menuItem);
    expect(find.text(KaraokeStrings.noCues), findsWidgets);
    expect(key(KaraokeSectionKeys.estimate), findsNothing);
    expect(tester.widget<DanaviewButton>(key(KaraokeSectionKeys.loop)).onPressed, isNull);
  });
}
