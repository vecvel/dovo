// AIS-07: parse(serialize(x, o)) == x restricted to the features o carries (D-54), and the 10k
// cue parse budget.

import 'dart:io';
import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:dovo_editor_core/eval.dart' show normalizeCueSpans;
import 'package:dovo_editor_core/formats.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

/// DV_PERF_STRICT=1 (a quiet dev Mac) asserts the absolute budget; otherwise (a loaded machine)
/// [_looseFactor] times it.
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;
num _limit(num budget) => _perfStrict ? budget : budget * _looseFactor;

/// Tokens of the generated text: Latin, CJK, RTL, emoji sequences and characters that need
/// escaping. No ':' (the SRT speaker heuristic), no '-->' or '{\' (v1 rewrites those with styling
/// off; the lossless rich escaping has its own test), no direction marks (import strips them).
const List<String> _tokens = [
  'a', 'Bob', 'hello', 'x1', '42', 'é', 'ñandú', '你好', '好。', 'こんにちは', 'שלום', 'עולם', 'مرحبا', //
  '😍', '👨‍👩‍👧‍👦', '🇺🇸', '1️⃣', '👍🏽', '&', 'AT&T', '&amp;', '<3', 'a>b', '"q"', "it's", '#1', '--', '->', '}',
];

const List<String> _names = ['Anna', 'Bob Smith', 'Speaker 1', 'Zoë', 'דנה', 'Dr. Who'];

const List<int> _colors = [0xFFFF0000, 0xFF00FF00, 0xFF123456, 0x80FFFFFF, 0x00000000];

/// A cue whose text is canonical (single spaces, trimmed lines) and whose words, when present,
/// are exactly its whitespace tokens.
RichSubtitleCue _cue(math.Random r, int startMs, {required bool withWords, String? speaker}) {
  final lines = <String>[];
  for (var l = 0, n = 1 + r.nextInt(3); l < n; l++) {
    lines.add([for (var k = 0, m = 1 + r.nextInt(5); k < m; k++) _tokens[r.nextInt(_tokens.length)]].join(' '));
  }
  final text = lines.join('\n');
  final g = text.characters.toList();
  final n = g.length;
  final spans = <CueSpan>[];
  for (var k = 0, m = r.nextInt(4); k < m; k++) {
    final a = r.nextInt(n), b = a + 1 + r.nextInt(n - a);
    spans.add(CueSpan(
      GraphemeRange(a, b),
      CueStyleOverride(
        bold: r.nextInt(3) == 0 ? true : null,
        italic: r.nextInt(3) == 0 ? true : null,
        underline: r.nextInt(3) == 0 ? true : null,
        strike: r.nextInt(4) == 0 ? true : null,
        sizeScale: r.nextInt(5) == 0 ? 1.5 : null,
        color: r.nextInt(3) == 0 ? _colors[r.nextInt(_colors.length)] : null,
        highlight: r.nextInt(3) == 0 ? Opt.value(_colors[r.nextInt(_colors.length)]) : const Opt.inherit(),
      ),
    ));
  }
  final durMs = 200 + r.nextInt(5000);
  final words = <CueWord>[];
  if (withWords) {
    final ranges = <GraphemeRange>[];
    var s = -1;
    for (var i = 0; i <= n; i++) {
      final white = i == n || g[i].trim().isEmpty;
      if (white && s >= 0) {
        ranges.add(GraphemeRange(s, i));
        s = -1;
      } else if (!white && s < 0) {
        s = i;
      }
    }
    // Strictly increasing ms boundaries, some words with a gap after them.
    final cuts = <int>{};
    while (cuts.length < ranges.length * 2) {
      cuts.add(r.nextInt(durMs + 1));
    }
    final t = cuts.toList()..sort();
    for (var k = 0; k < ranges.length; k++) {
      final t0 = t[2 * k];
      final t1 = r.nextBool() || k == ranges.length - 1 ? t[2 * k + 1] : t[2 * k + 2];
      words.add(CueWord(ranges[k], t0 * 1000, t1 * 1000));
    }
    if (r.nextBool()) {
      // Sometimes the first word starts at the cue start and the last ends at the cue end.
      words[0] = words[0].copyWith(start: 0);
      words[words.length - 1] = words.last.copyWith(end: durMs * 1000);
    }
  }
  return RichSubtitleCue(startMs * 1000, (startMs + durMs) * 1000, text,
      spans: normalizeCueSpans(spans), words: words, speaker: speaker);
}

/// [x] as the file carries it with options [o] in [f].
List<RichSubtitleCue> _restrict(List<RichSubtitleCue> x, SubtitleFormat f, SubtitleFileOptions o) {
  final vtt = f == SubtitleFormat.vtt;
  final named = x.where((c) => c.speaker != null).length;
  final written = o.speakerNames!;
  final speakers = written && (vtt || named * 5 >= x.length * 4);
  // SRT below the 80% heuristic: the written `NAME: ` prefix stays text.
  final prefixText = written && !speakers;
  CueStyleOverride carried(CueStyleOverride s) {
    final color = o.keepStyling ? s.color : null;
    return CueStyleOverride(
      bold: s.bold,
      italic: s.italic,
      underline: o.keepStyling ? s.underline : null,
      color: color == null ? null : (vtt ? color : color | 0xFF000000),
      highlight: o.keepStyling && vtt && s.highlight.hasValue ? s.highlight : const Opt.inherit(),
    );
  }

  return [
    for (final c in x)
      () {
        final prefix = prefixText && c.speaker != null ? '${c.speaker}: ' : '';
        final shift = prefix.characters.length;
        return RichSubtitleCue(
          c.startUs,
          c.endUs,
          '$prefix${c.text}',
          spans: normalizeCueSpans([for (final s in c.spans) CueSpan(s.range.shift(shift), carried(s.style))]),
          words: vtt && o.karaokeTimings ? c.words : const [],
          speaker: speakers ? c.speaker : null,
        );
      }(),
  ];
}

void main() {
  test('parse(serialize(x, o)) == x restricted to o, both formats, all 16 option sets', () {
    final r = math.Random(20261122);
    final options = [
      for (final s in [false, true])
        for (final n in [false, true])
          for (final k in [false, true])
            for (final l in [false, true])
              SubtitleFileOptions(keepStyling: s, speakerNames: n, karaokeTimings: k, rtlMarks: l),
    ];
    var checked = 0;
    for (var round = 0; round < 120; round++) {
      final speakerMode = r.nextInt(3); // none, every cue, about 90%
      final withWords = r.nextBool();
      var t = r.nextInt(5000);
      final x = <RichSubtitleCue>[];
      for (var i = 0, n = 1 + r.nextInt(12); i < n; i++) {
        final speaker = switch (speakerMode) {
          0 => null,
          1 => _names[r.nextInt(_names.length)],
          _ => r.nextInt(10) == 0 ? null : _names[r.nextInt(_names.length)],
        };
        final c = _cue(r, t, withWords: withWords, speaker: speaker);
        x.add(c);
        t = c.endUs ~/ 1000 + r.nextInt(2000);
      }
      for (final f in SubtitleFormat.values) {
        for (final o in options) {
          final bytes = SubtitleCodec.serializeRich(x, f, options: o, bom: r.nextBool());
          final back = SubtitleCodec.parse(bytes);
          expect(back.format, f);
          expect(back.issues, isEmpty, reason: 'round $round $f $o');
          expect(back.richCues, _restrict(x, f, o), reason: 'round $round $f $o');
          checked++;
        }
      }
    }
    expect(checked, 120 * 2 * 16);
  });

  test('10k rich cues parse in <= 120 ms (SRT and VTT; ${_looseFactor}x without DV_PERF_STRICT=1)', () {
    final r = math.Random(7);
    final cues = [
      for (var i = 0; i < 10000; i++)
        RichSubtitleCue(i * 1500000, i * 1500000 + 1200000, 'Line $i of styled text\nsecond line é 😍',
            spans: [
              const CueSpan(GraphemeRange(0, 4), CueStyleOverride(bold: true)),
              CueSpan(const GraphemeRange(8, 14), CueStyleOverride(color: _colors[r.nextInt(3)])),
            ],
            words: [
              const CueWord(GraphemeRange(0, 4), 0, 200000),
              const CueWord(GraphemeRange(5, 7), 200000, 400000),
            ],
            speaker: i.isEven ? 'Anna' : 'Bob'),
    ];
    for (final f in SubtitleFormat.values) {
      final bytes = SubtitleCodec.serializeRich(cues, f, options: SubtitleFileOptions.all);
      SubtitleCodec.parse(bytes); // warm up
      final best = [
        for (var k = 0; k < 3; k++)
          (() {
            final sw = Stopwatch()..start();
            final res = SubtitleCodec.parse(bytes);
            sw.stop();
            expect(res.richCues, hasLength(10000));
            expect(res.styledCueCount, 10000);
            return sw.elapsedMilliseconds;
          })(),
      ].reduce(math.min);
      // ignore: avoid_print
      print('parse 10k rich cues ($f): best $best ms');
      expect(best, lessThanOrEqualTo(_limit(120)), reason: '$f took $best ms');
    }
  });
}
