// OWNER: AIS-03
//
// fromMarkup / toMarkup goldens (D-54) and the markup round trip on 1,000 seeded cues (AIS-03
// acceptance).

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

const bold = CueStyleOverride(bold: true);
const italic = CueStyleOverride(italic: true);
const underline = CueStyleOverride(underline: true);

CueSpan span(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);

void main() {
  group('fromMarkup', () {
    test('b, i and u, nested, any case', () {
      final p = fromMarkup('<b>Hello</b> <I>world</I> <u>x</u>');
      expect(p.text, 'Hello world x');
      expect(p.spans, [span(0, 5, bold), span(6, 11, italic), span(12, 13, underline)]);
      final q = fromMarkup('<b>a<i>b</i></b>c');
      expect(q.text, 'abc');
      expect(q.spans, [span(0, 1, bold), span(1, 2, const CueStyleOverride(bold: true, italic: true))]);
    });

    test('font colours', () {
      expect(fromMarkup('<font color="#ff0000">red</font>').spans,
          [span(0, 3, const CueStyleOverride(color: 0xFFFF0000))]);
      expect(fromMarkup('<FONT COLOR=lime>g</FONT>').spans, [span(0, 1, const CueStyleOverride(color: 0xFF00FF00))]);
      expect(fromMarkup("<font color='#0f0'>g</font>").spans, [span(0, 1, const CueStyleOverride(color: 0xFF00FF00))]);
      expect(fromMarkup('<font color="#11223344">g</font>').spans,
          [span(0, 1, const CueStyleOverride(color: 0x44112233))]);
      // No readable colour: the tag is consumed without a style.
      final f = fromMarkup('<font face="Arial">x</font><font color="nope">y</font>');
      expect(f.text, 'xy');
      expect(f.spans, isEmpty);
      // Nested colours: the inner one wins until it closes.
      final n = fromMarkup('<font color="red">a<font color="blue">b</font>c</font>');
      expect(n.spans, [
        span(0, 1, const CueStyleOverride(color: 0xFFFF0000)),
        span(1, 2, const CueStyleOverride(color: 0xFF0000FF)),
        span(2, 3, const CueStyleOverride(color: 0xFFFF0000)),
      ]);
    });

    test('unknown tags stay literal, unmatched closings drop, unclosed tags run to the end', () {
      expect(fromMarkup('<x>a</x>').text, '<x>a</x>');
      final p = fromMarkup('</b>a<b>open');
      expect(p.text, 'aopen');
      expect(p.spans, [span(1, 5, bold)]);
    });

    test('entities decode after tags are read', () {
      final p = fromMarkup('a &lt;b&gt; &amp; c &#233;&#x1F600;&nbsp;');
      expect(p.text, 'a <b> & c é😀 ');
      expect(p.spans, isEmpty);
      expect(fromMarkup('&lt;b&gt;', decodeEntities: false).text, '&lt;b&gt;');
      expect(fromMarkup('a & b &bogus;').text, 'a & b &bogus;');
    });

    test('ranges count graphemes', () {
      final p = fromMarkup('<b>😀👍🏽</b>x<i>é</i>');
      expect(p.spans, [span(0, 2, bold), span(3, 4, italic)]);
    });

    test('a tag inside a cluster widens to the whole cluster', () {
      final p = fromMarkup('e<b>́</b>x');
      expect(p.text, 'éx');
      expect(p.spans, [span(0, 1, bold)]);
    });
  });

  group('toMarkup', () {
    final spans = [
      span(0, 5, const CueStyleOverride(bold: true, italic: true, underline: true)),
      span(6, 11, const CueStyleOverride(color: 0xFFFF0000, highlight: Opt.value(0x80FFFF00)))
    ];

    test('srt', () {
      expect(toMarkup('Hello world', spans, MarkupDialect.srt),
          '<b><i><u>Hello</u></i></b> <font color="#FF0000">world</font>');
    });

    test('vtt with colour classes and a STYLE block', () {
      final classes = VttStyleClasses();
      expect(toMarkup('Hello world', spans, MarkupDialect.vtt, vttClasses: classes),
          '<b><i><u>Hello</u></i></b> <c.dv0>world</c>');
      expect(
          toMarkup('more', [span(0, 4, const CueStyleOverride(color: 0xFFFF0000, highlight: Opt.value(0x80FFFF00)))],
              MarkupDialect.vtt,
              vttClasses: classes),
          '<c.dv0>more</c>');
      expect(classes.styleBlock, 'STYLE\n::cue(.dv0) { color: #FF0000; background-color: rgba(255,255,0,0.502); }\n');
      // Without classes colours are dropped.
      expect(toMarkup('Hello world', spans, MarkupDialect.vtt), '<b><i><u>Hello</u></i></b> world');
      expect(VttStyleClasses().styleBlock, '');
    });

    test('v1 keeps b and i only', () {
      expect(toMarkup('Hello world', spans, MarkupDialect.v1), '<b><i>Hello</i></b> world');
    });

    test('tags nest properly across runs', () {
      final s = [span(0, 3, bold), span(3, 6, const CueStyleOverride(bold: true, italic: true)), span(6, 9, italic)];
      expect(toMarkup('abcdefghi', s, MarkupDialect.srt), '<b>abc<i>def</i></b><i>ghi</i>');
    });

    test('escaping per dialect', () {
      expect(toMarkup('a<b & c>', const [], MarkupDialect.srt), 'a&lt;b &amp; c>');
      expect(toMarkup('a<b & c>', const [], MarkupDialect.vtt), 'a&lt;b &amp; c&gt;');
      expect(toMarkup('a<b & c>', const [], MarkupDialect.v1), 'a<b & c>');
    });

    test('v1 output parses with the v1 parser', () {
      final runs = parseCueMarkup(toMarkup('Hello world', spans, MarkupDialect.v1));
      expect(runs.map((r) => (r.text, r.bold, r.italic)), [('Hello', true, true), (' world', false, false)]);
    });
  });

  group('round trip (1,000 seeds)', () {
    const alphabet = [...textAlphabet, '<', '>', '&', '<b>'];
    CueStyleOverride basic(RandomCueText g, {bool color = true, bool u = true}) => CueStyleOverride(
          bold: g.rnd.nextBool() ? true : null,
          italic: g.rnd.nextBool() ? true : null,
          underline: u && g.rnd.nextBool() ? true : null,
          color: color && g.rnd.nextBool() ? 0xFF000000 | g.rnd.nextInt(0xFFFFFF) : null,
        );

    List<CueSpan> basicSpans(RandomCueText g, int n, {bool color = true, bool u = true}) {
      final out = <CueSpan>[];
      var at = 0;
      while (at < n) {
        final end = at + 1 + g.rnd.nextInt(n - at);
        out.add(CueSpan(GraphemeRange(at, end), basic(g, color: color, u: u)));
        at = end;
      }
      return normalizeCueSpans(out);
    }

    test('srt and vtt: fromMarkup(toMarkup(t, s)) == (t, s)', () {
      for (var seed = 0; seed < 1000; seed++) {
        final g = RandomCueText(seed);
        final gs = g.graphemeList(1 + g.rnd.nextInt(30), alphabet: alphabet);
        final text = gs.join();
        final n = graphemes(text).length;
        final s = basicSpans(g, n);
        final srt = fromMarkup(toMarkup(text, s, MarkupDialect.srt));
        expect(srt, RichCuePart(text, spans: s), reason: 'srt seed $seed');
        final sv = basicSpans(g, n, color: false);
        final vtt = fromMarkup(toMarkup(text, sv, MarkupDialect.vtt));
        expect(vtt, RichCuePart(text, spans: sv), reason: 'vtt seed $seed');
      }
    });

    test('v1: b and i survive through v1 markup', () {
      for (var seed = 0; seed < 1000; seed++) {
        final g = RandomCueText(seed);
        final text = g.text(1 + g.rnd.nextInt(30));
        final s = basicSpans(g, graphemes(text).length, color: false, u: false);
        expect(fromMarkup(toMarkup(text, s, MarkupDialect.v1), decodeEntities: false), RichCuePart(text, spans: s),
            reason: 'seed $seed');
      }
    });
  });
}
