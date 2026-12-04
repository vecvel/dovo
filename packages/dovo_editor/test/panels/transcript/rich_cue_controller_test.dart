// OWNER: AIS-17
//
// RichCueController and the transcript display rules (AI_STUDIO_PLAN §4.1, §4.3 U11): spans are
// painted by the display rules (bold, colour as an underline bar, highlight with a computed text
// colour; never the user colour as the text colour), survive typing (remapped like the model), the
// composing region is unstyled and leaves spans intact (simulated CJK IME), nothing is committed
// while composing or blank, and the selection is exposed in graphemes.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/panels/transcript/rich_cue_controller.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

const _base = TextStyle(fontSize: 15, color: DovoColors.textPrimary);

SubtitleCue _cue(String text, List<CueSpan> spans) => SubtitleCue(id: const ItemId('cu_x'), start: 0, duration: 2000000, text: text, spans: spans);

/// The (text, style) runs of [span] (its children, or itself).
List<(String, TextStyle?)> _runs(InlineSpan span) {
  final out = <(String, TextStyle?)>[];
  span.visitChildren((child) {
    if (child is TextSpan && child.text != null) out.add((child.text!, child.style));
    return true;
  });
  return out;
}

TextStyle? _styleOf(InlineSpan span, String text) => _runs(span).firstWhere((r) => r.$1 == text).$2;

class _Context extends StatelessWidget {
  const _Context();
  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  const bold = CueSpan(GraphemeRange(6, 11), CueStyleOverride(bold: true));
  const red = CueSpan(GraphemeRange(12, 17), CueStyleOverride(color: 0xFFFF0000));
  const marked = CueSpan(GraphemeRange(0, 5), CueStyleOverride(highlight: Opt.value(0xFFFFEB3B), italic: true, strike: true));

  group('display rules (§4.1)', () {
    test('bold, italic and strike show as themselves; a colour is an underline bar, never the text colour', () {
      final span = buildCueDisplaySpan(text: 'Hello brave world', spans: const [bold, red], base: _base);
      expect(span.toPlainText(), 'Hello brave world');
      expect(_styleOf(span, 'brave')!.fontWeight, FontWeight.w700);
      final world = _styleOf(span, 'world')!;
      expect(world.color, DovoColors.textPrimary, reason: 'user colours never colour the transcript text');
      expect(world.decoration, TextDecoration.underline);
      expect(world.decorationColor, const Color(0xFFFF0000));
      expect(world.decorationThickness, colourBarThickness);
      expect(_styleOf(span, 'Hello ')!.fontWeight, isNull);
    });

    test('a highlight is a tinted chip with a computed text colour', () {
      final span = buildCueDisplaySpan(text: 'Hello brave world', spans: const [marked], base: _base);
      final hello = _styleOf(span, 'Hello')!;
      expect(hello.backgroundColor, const Color(0xFFFFEB3B));
      expect(hello.color, DovoColors.foregroundOn(const Color(0xFFFFEB3B)));
      expect(hello.fontStyle, FontStyle.italic);
      expect(hello.decoration, TextDecoration.lineThrough);
    });

    test('find matches get a neutral tint; spans keep theirs', () {
      final span = buildCueDisplaySpan(
        text: 'Hello brave world',
        spans: const [bold],
        base: _base,
        marks: const [TextRange(start: 6, end: 11), TextRange(start: 0, end: 2)],
      );
      expect(_styleOf(span, 'brave')!.backgroundColor, DovoColors.highlightStrong);
      expect(_styleOf(span, 'brave')!.fontWeight, FontWeight.w700);
      expect(_styleOf(span, 'He')!.backgroundColor, DovoColors.highlightStrong);
      expect(_styleOf(span, 'llo ')!.backgroundColor, isNull);
    });

    test('fonts and sizes are badges, not styles', () {
      final c = SubtitleCue(
        id: const ItemId('cu_b'),
        start: 0,
        duration: 1000000,
        text: 'Big words',
        styleOverride: const CueStyleOverride(fontFamily: 'Bebas', sizeScale: 1.2),
        spans: const [
          CueSpan(GraphemeRange(0, 3), CueStyleOverride(sizeScale: 1.5)),
          CueSpan(GraphemeRange(4, 9), CueStyleOverride(fontFamily: 'Bebas', sizeScale: 1.2)),
        ],
      );
      expect(cueStyleBadges(c), ['Bebas · 120%', '150%']);
      final span = buildCueDisplaySpan(text: c.text, spans: c.spans, base: _base);
      for (final (_, style) in _runs(span)) {
        expect(style?.fontFamily, isNull);
        expect(style?.fontSize, 15);
      }
    });
  });

  group('graphemes', () {
    test('bounds and offsets follow extended grapheme clusters', () {
      const text = 'a👍🏽b你';
      final b = graphemeBounds(text);
      expect(b, [0, 1, 5, 6, 7]);
      expect(graphemeIndexOf(b, 3), 1, reason: 'inside the emoji rounds down');
      expect(graphemeIndexOf(b, 5), 2);
      expect(graphemeIndexOf(b, 99), 4);
    });

    test('the selection and the cursor are grapheme indices', () {
      final c = RichCueController(cue: _cue('a👍🏽b你', const []));
      c.selection = const TextSelection(baseOffset: 1, extentOffset: 6);
      expect(c.graphemeSelection, const GraphemeRange(1, 3));
      expect(c.graphemeCursor, isNull);
      c.selection = const TextSelection.collapsed(offset: 5);
      expect(c.graphemeCursor, 2);
      expect(c.graphemeCount, 4);
      c.dispose();
    });
  });

  group('typing and commits', () {
    test('spans survive typing before the model answers (remapped like the model)', () {
      final c = RichCueController(cue: _cue('Hello brave world', const [bold, red]));
      c.value = const TextEditingValue(text: 'Oh, Hello brave world!', selection: TextSelection.collapsed(offset: 22));
      expect(c.spans, const [
        CueSpan(GraphemeRange(10, 15), CueStyleOverride(bold: true)),
        CueSpan(GraphemeRange(16, 22), CueStyleOverride(color: 0xFFFF0000)),
      ], reason: 'the inserted "!" inherits the colour before it');
      expect(c.pendingCommit, 'Oh, Hello brave world!');
      c.markCommitted('Oh, Hello brave world!');
      expect(c.pendingCommit, isNull);
      c.dispose();
    });

    test('a blank text is never committed', () {
      final c = RichCueController(cue: _cue('Hi', const []));
      c.value = const TextEditingValue(text: '  ', selection: TextSelection.collapsed(offset: 2));
      expect(c.pendingCommit, isNull);
      c.dispose();
    });

    test('adopt takes the model spans and keeps the field; load replaces the text', () {
      final c = RichCueController(cue: _cue('Hello brave world', const [bold]));
      c.value = const TextEditingValue(text: 'Hello brave world', selection: TextSelection.collapsed(offset: 3));
      c.adopt(_cue('Hello brave world', const [red]));
      expect(c.spans, const [red]);
      expect(c.selection, const TextSelection.collapsed(offset: 3));
      c.load(_cue('Other', const []), cursor: 2);
      expect(c.text, 'Other');
      expect(c.selection, const TextSelection.collapsed(offset: 2));
      expect(c.lastCommitted, 'Other');
      c.dispose();
    });
  });

  group('CJK IME composing (simulated)', () {
    testWidgets('the composing region is unstyled, spans stay intact and nothing commits until it closes', (tester) async {
      await tester.pumpWidget(const _Context());
      final context = tester.element(find.byType(_Context));
      final c = RichCueController(cue: _cue('Hello brave world', const [bold, red]));
      // Pinyin "ni" typed after "Hello " (inside no span), still composing.
      c.value = const TextEditingValue(
        text: 'Hello nibrave world',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 6, end: 8),
      );
      expect(c.isComposing, isTrue);
      expect(c.committedText, 'Hello brave world');
      expect(c.spans, const [bold, red], reason: 'composing never disturbs the spans');
      expect(c.pendingCommit, isNull, reason: 'nothing is committed while composing');
      final span = c.buildTextSpan(context: context, style: _base, withComposing: true);
      expect(span.toPlainText(), 'Hello nibrave world');
      final ni = _styleOf(span, 'ni')!;
      expect(ni.fontWeight, isNull, reason: 'the composing region is unstyled');
      expect(ni.decoration, TextDecoration.underline);
      expect(_styleOf(span, 'brave')!.fontWeight, FontWeight.w700);
      expect(_styleOf(span, 'world')!.decorationColor, const Color(0xFFFF0000));

      // Composing inside a span: the span is drawn around the region.
      c.value = const TextEditingValue(
        text: 'Hello brniave world',
        selection: TextSelection.collapsed(offset: 10),
        composing: TextRange(start: 8, end: 10),
      );
      expect(c.committedText, 'Hello brave world');
      final inside = c.buildTextSpan(context: context, style: _base, withComposing: true);
      expect(_styleOf(inside, 'br')!.fontWeight, FontWeight.w700);
      expect(_styleOf(inside, 'ni')!.fontWeight, isNull);
      expect(_styleOf(inside, 'ave')!.fontWeight, FontWeight.w700);

      // The candidate is chosen: the region closes and the text commits with the spans remapped.
      c.value = const TextEditingValue(text: 'Hello 你brave world', selection: TextSelection.collapsed(offset: 7));
      expect(c.isComposing, isFalse);
      expect(c.pendingCommit, 'Hello 你brave world');
      expect(c.spans, const [
        CueSpan(GraphemeRange(7, 12), CueStyleOverride(bold: true)),
        CueSpan(GraphemeRange(13, 18), CueStyleOverride(color: 0xFFFF0000)),
      ]);
      c.dispose();
    });
  });
}
