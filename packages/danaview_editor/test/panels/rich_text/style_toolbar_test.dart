// OWNER: AIS-18
//
// The style toolbar (U12): the resolved look and the commands (pure), then in the transcript's
// rich editor: every control dispatches the right command with one history entry, over the
// selected range or the whole cue; ⌘B / Ctrl+I in the editor; toggle semantics state; the
// several-lines sheet; and the toolbar scrolls at 280 px @1.35 without overflow.

import 'dart:ui' show Tristate;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/inspector/color_field.dart';
import 'package:danaview_editor/src/editor/panels/font_picker.dart';
import 'package:danaview_editor/src/editor/panels/transcript/style_toolbar.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart';
import 'package:danaview_editor_core/eval.dart' show CueStyleField;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../support/support.dart';
import 'rich_text_rig.dart';

Finder _control(String name) => find.byKey(StyleToolbarKeys.control(name));

SubtitleCue _t1() => cue(Tr.t1, 1 * s, 3 * s, 'Hello brave world', spans: const [braveBold, worldRed]);

void main() {
  group('CueStyleSummary', () {
    const track = SubtitleStyle();
    test('a flag is on only when every grapheme of the range has it', () {
      expect(CueStyleSummary.of(track, [_t1()], const GraphemeRange(6, 11)).bold, isTrue);
      expect(CueStyleSummary.of(track, [_t1()], const GraphemeRange(5, 11)).bold, isFalse);
      expect(CueStyleSummary.of(track, [_t1()], null).bold, isFalse);
      expect(CueStyleSummary.of(track, [_t1()], const GraphemeRange(12, 17)).color, 0xFFFF0000);
    });

    test('layers: track, cue override, span', () {
      final c = cue(Tr.t2, 0, s, 'Second line',
          override: const CueStyleOverride(italic: true, sizeScale: 1.5, outline: Opt.off()),
          spans: const [CueSpan(GraphemeRange(0, 6), CueStyleOverride(italic: false))]);
      const bold = SubtitleStyle(bold: true, outline: StrokeStyle());
      final whole = CueStyleSummary.of(bold, [c], null);
      expect(whole.bold, isTrue);
      expect(whole.italic, isFalse, reason: 'the span turns italic off on "Second"');
      expect(whole.outline, isFalse, reason: 'the cue switches the track outline off');
      expect(whole.sizeScale, 1.5);
      expect(CueStyleSummary.of(bold, [c], const GraphemeRange(7, 11)).italic, isTrue);
    });
  });

  group('CueStyleEdits', () {
    test('a range styles spans, no range the cue-level override', () {
      final t2 = cue(Tr.t2, 0, s, 'Second line');
      final ranged = CueStyleEdits([t2], const GraphemeRange(0, 6)).apply(const CueStyleOverride(bold: true))! as ApplyCueStyle;
      expect(ranged.range, const GraphemeRange(0, 6));
      final whole = CueStyleEdits([t2], null).apply(const CueStyleOverride(bold: true))! as ApplyCueStyle;
      expect(whole.range, isNull);
      expect(whole.cues, {Tr.t2});
    });

    test('a whole-cue change also resets spans that would hide it (one composite)', () {
      final summary = CueStyleSummary.of(const SubtitleStyle(), [_t1()], null);
      final command = CueStyleEdits([_t1()], null).toggle(CueStyleField.bold, summary)!;
      expect(command, isA<CompositeCommand>());
      final children = (command as CompositeCommand).commands;
      expect(children.first, isA<ClearCueStyle>());
      expect((children.first as ClearCueStyle).fields, {CueStyleField.bold});
      expect((children.last as ApplyCueStyle).patch, const CueStyleOverride(bold: true));
    });

    test('size steps stop at the limits; clear', () {
      final t2 = cue(Tr.t2, 0, s, 'Second line', override: const CueStyleOverride(sizeScale: 3));
      final edits = CueStyleEdits([t2], null);
      final at3 = CueStyleSummary.of(const SubtitleStyle(), [t2], null);
      expect(edits.stepSize(at3, up: true), isNull);
      expect((edits.stepSize(at3, up: false)! as ApplyCueStyle).patch.sizeScale, closeTo(2.9, 1e-9));
      expect(edits.clear(), isA<CompositeCommand>());
      expect(CueStyleEdits([t2], const GraphemeRange(0, 2)).clear(), isA<ClearCueStyle>());
    });
  });

  group('in the rich editor', () {
    testTranscript('each control dispatches its command with one history entry (whole cue)', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      expect(_control('bold'), findsOneWidget);
      SubtitleCue t2() => rig.cueOf(Tr.t2)!;
      CueStyleOverride o() => t2().styleOverride ?? CueStyleOverride.none;

      for (final (name, check) in <(String, bool Function())>[
        ('bold', () => o().bold == true),
        ('italic', () => o().italic == true),
        ('underline', () => o().underline == true),
        ('strike', () => o().strike == true),
        ('larger', () => (o().sizeScale! - 1.1).abs() < 1e-9),
        ('smaller', () => (o().sizeScale! - 1.0).abs() < 1e-9),
        ('highlight', () => o().highlight.hasValue),
        ('outline', () => o().outline.hasValue),
        ('shadow', () => o().shadow.hasValue),
        ('bold', () => o().bold == false),
      ]) {
        await expectOneEntry(rig, () => tapKey(tester, StyleToolbarKeys.control(name)), reason: name);
        expect(check(), isTrue, reason: name);
        expect(t2().spans, isEmpty, reason: '$name: no range, so the cue-level override');
      }

      // A colour gesture is one entry.
      await expectOneEntry(rig, () async {
        final field = tester.widget<ColorField>(_control('colour'));
        field.onChangeStart!(const Color(0xFF00FF00));
        field.onChanged(const Color(0xFF00FF00));
        field.onChanged(const Color(0xFF0000FF));
        field.onChangeEnd!(const Color(0xFF0000FF));
        await tester.pump();
      }, reason: 'colour');
      expect(o().color, 0xFF0000FF);

      // Font: the picker sheet; a pick is one entry.
      await tapKey(tester, StyleToolbarKeys.control('font'));
      await tester.pumpAndSettle();
      expect(find.byKey(StyleToolbarKeys.fonts), findsOneWidget);
      await expectOneEntry(rig, () => tapKey(tester, FontPicker.rowKey('bebas')), reason: 'font');
      await tester.pumpAndSettle();
      expect(o().fontFamily, 'bebas');

      await expectOneEntry(rig, () => tapKey(tester, StyleToolbarKeys.control('clear')), reason: 'clear');
      expect(t2().styleOverride, isNull);
    });

    testTranscript('a selected range styles only its graphemes', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      rig.richEditor.controller.selection = const TextSelection(baseOffset: 0, extentOffset: 6);
      await tester.pump();
      await expectOneEntry(rig, () => tapKey(tester, StyleToolbarKeys.control('italic')));
      final c = rig.cueOf(Tr.t2)!;
      expect(c.styleOverride, isNull);
      expect(c.spans, [const CueSpan(GraphemeRange(0, 6), CueStyleOverride(italic: true))]);
      // The field kept the selection; the toggle now shows italic on.
      expect(rig.richEditor.controller.selection, const TextSelection(baseOffset: 0, extentOffset: 6));
      final semantics = tester.ensureSemantics();
      final node = tester.getSemantics(find.descendant(of: _control('italic'), matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.toggled != null)));
      expect(node.flagsCollection.isToggled, Tristate.isTrue);
      semantics.dispose();
    });

    testTranscript('⌘B and Ctrl+I in the editor, one entry each', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      await rig.edit(Tr.t2);
      expect(rig.richEditor.focusNode.hasFocus, isTrue);
      await expectOneEntry(rig, () async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
      });
      expect(rig.cueOf(Tr.t2)!.styleOverride?.bold, isTrue);
      await expectOneEntry(rig, () async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      });
      expect(rig.cueOf(Tr.t2)!.styleOverride?.italic, isTrue);
      expect(rig.cueOf(Tr.t2)!.text, 'Second line', reason: 'the keys type nothing');
    });

    testTranscript('toggle buttons carry their state in semantics', (tester) async {
      final rig = await TranscriptRig.pump(tester);
      final semantics = tester.ensureSemantics();
      await rig.edit(Tr.t4);
      SemanticsNode node(String name) => tester.getSemantics(
          find.descendant(of: _control(name), matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.toggled != null)));
      expect(node('bold').flagsCollection.isToggled, Tristate.isFalse);
      expect(node('bold').label, 'Bold');
      await tapKey(tester, StyleToolbarKeys.control('bold'));
      expect(node('bold').flagsCollection.isToggled, Tristate.isTrue);
      semantics.dispose();
    });

    testTranscript('locked lane: the toolbar does not edit', (tester) async {
      final rig = await TranscriptRig.pump(tester, open: const SubtitlesInspector(track: Tr.locked, section: SubtitlesPanelSection.transcript));
      await rig.edit(Tr.l1);
      final before = rig.entries;
      if (_control('bold').evaluate().isNotEmpty) await tapKey(tester, StyleToolbarKeys.control('bold'));
      expect(rig.entries, before);
    });
  });

  testTranscript('several lines: the style sheet styles whole cues in one entry', (tester) async {
    final rig = await TranscriptRig.pump(tester);
    await rig.showRow(Tr.t2);
    await tester.longPress(key(TranscriptViewKeys.row(Tr.t2)));
    await tester.pump();
    await rig.showRow(Tr.t3);
    await tester.tap(key(TranscriptViewKeys.row(Tr.t3)));
    await tester.pump();
    await tapKey(tester, TranscriptViewKeys.action('style'));
    await tester.pumpAndSettle();
    expect(find.byKey(StyleToolbarKeys.sheet), findsOneWidget);
    await expectOneEntry(rig, () => tapKey(tester, StyleToolbarKeys.control('underline')));
    expect(rig.cueOf(Tr.t2)!.styleOverride?.underline, isTrue);
    expect(rig.cueOf(Tr.t3)!.styleOverride?.underline, isTrue);
  });

  testTranscriptSurfaces('the toolbar scrolls sideways without overflow', (tester, surface) async {
    final rig = await TranscriptRig.pump(tester, surface: surface);
    await rig.edit(Tr.t1);
    await tester.ensureVisible(find.byKey(StyleToolbarKeys.toolbar, skipOffstage: false));
    await tester.pump();
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    final bar = tester.getRect(find.byKey(StyleToolbarKeys.toolbar));
    expect(bar.left, greaterThanOrEqualTo(-0.5));
    expect(bar.right, lessThanOrEqualTo(surface.size.width + 0.5));
    final scroll = tester.state<ScrollableState>(find.descendant(of: find.byKey(StyleToolbarKeys.toolbar), matching: find.byType(Scrollable)).first);
    if (surface.size.width <= 400) {
      expect(scroll.position.maxScrollExtent, greaterThan(0), reason: 'the row scrolls instead of wrapping');
    }
    expect(scroll.position.axis, Axis.horizontal);
    for (final e in find.descendant(of: find.byKey(StyleToolbarKeys.toolbar), matching: find.byType(DanaviewPressable)).evaluate()) {
      final size = (e.renderObject! as RenderBox).size;
      expect(size.height, greaterThanOrEqualTo(44), reason: 'targets ≥ 44 px');
    }
  });
}
