// OWNER: AIS-03
//
// applyStyle / clearStyle / normalizeCueSpans goldens and graphemes().

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

const bold = CueStyleOverride(bold: true);
const italic = CueStyleOverride(italic: true);
const boldItalic = CueStyleOverride(bold: true, italic: true);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);

void main() {
  group('graphemes', () {
    test('counts extended grapheme clusters', () {
      expect(graphemes('ab'), ['a', 'b']);
      expect(graphemes('éx'), ['é', 'x']);
      expect(graphemes('👨‍👩‍👧🇯🇵1️⃣👍🏽'), hasLength(4));
      expect(graphemes('a\r\nb'), ['a', '\r\n', 'b']);
      expect(graphemes(''), isEmpty);
    });
  });

  group('normalizeCueSpans', () {
    test('sorts, drops empty ranges and styles, clips overlaps, merges equal neighbours', () {
      final out = normalizeCueSpans([
        span(6, 8, italic),
        span(0, 2, bold),
        span(2, 4, bold),
        span(3, 5, italic), // overlaps [2,4): clipped to [4,5)
        span(5, 5, bold),
        span(9, 10, CueStyleOverride.none),
      ]);
      expect(out, [span(0, 4, bold), span(4, 5, italic), span(6, 8, italic)]);
    });

    test('negative starts clip to zero', () {
      expect(normalizeCueSpans([span(-2, 3, bold)]), [span(0, 3, bold)]);
    });
  });

  group('applyStyle', () {
    test('on unstyled text', () {
      expect(applyStyle(const [], const GraphemeRange(2, 5), bold), [span(2, 5, bold)]);
    });

    test('merges the patch over existing styles and splits runs', () {
      expect(applyStyle([span(0, 4, italic)], const GraphemeRange(2, 6), bold), [
        span(0, 2, italic),
        span(2, 4, boldItalic),
        span(4, 6, bold),
      ]);
    });

    test('the patch wins per field', () {
      const red = CueStyleOverride(color: 0xFFFF0000, bold: true);
      const blue = CueStyleOverride(color: 0xFF0000FF);
      expect(applyStyle([span(0, 3, red)], const GraphemeRange(0, 3), blue),
          [span(0, 3, const CueStyleOverride(color: 0xFF0000FF, bold: true))]);
    });

    test('adjacent equal styles merge', () {
      expect(applyStyle([span(0, 2, bold)], const GraphemeRange(2, 4), bold), [span(0, 4, bold)]);
      expect(applyStyle([span(0, 2, bold), span(4, 6, bold)], const GraphemeRange(2, 4), bold), [span(0, 6, bold)]);
    });

    test('an empty patch or range only normalizes', () {
      final spans = [span(0, 2, bold)];
      expect(applyStyle(spans, const GraphemeRange(0, 2), CueStyleOverride.none), spans);
      expect(applyStyle(spans, const GraphemeRange(3, 3), italic), spans);
    });
  });

  group('clearStyle', () {
    test('clears every field over the range', () {
      expect(clearStyle([span(0, 6, boldItalic)], const GraphemeRange(2, 4)), [
        span(0, 2, boldItalic),
        span(4, 6, boldItalic),
      ]);
    });

    test('clears only the given fields', () {
      expect(clearStyle([span(0, 6, boldItalic)], const GraphemeRange(2, 4), fields: {CueStyleField.bold}), [
        span(0, 2, boldItalic),
        span(2, 4, italic),
        span(4, 6, boldItalic),
      ]);
    });

    test('clearing the last field drops the span', () {
      expect(clearStyle([span(0, 3, bold)], const GraphemeRange(0, 3), fields: {CueStyleField.bold}), isEmpty);
    });

    test('Opt fields return to inherit', () {
      const s = CueStyleOverride(highlight: Opt.value(0xFFFFFF00), outline: Opt.off(), shadow: Opt.off(), bold: true);
      final out = clearStyleFields(s, {CueStyleField.highlight, CueStyleField.outline, CueStyleField.shadow});
      expect(out, bold);
      expect(clearStyleFields(s, CueStyleField.values.toSet()).isEmpty, isTrue);
    });
  });
}
