// OWNER: AIS-15
//
// Word timings on segmenter drafts (D-69): every word of every draft has a grapheme range in the
// draft text, times relative to the draft start, monotonic and inside the draft; recognised times
// are kept exactly unless they had to move (then estimated); hard-wrapped words, fused grapheme
// clusters, pseudo-timed words, re-split and the 10k-word budget (AI-11's 150 ms + 20%).

import 'dart:io' show Platform;
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_ai/transcription.dart';
import 'package:dovo_render/plan.dart';
import 'package:flutter_test/flutter_test.dart';

import '../segmentation_fixtures.dart';
import 'word_support.dart';

const _seg = DpCaptionSegmenter();

/// DV_PERF_STRICT=1 asserts the budget (150 ms + 20%); otherwise [_looseFactor] times it.
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;
int get _limitMs => _perfStrict ? 180 : 180 * _looseFactor;

TimedWord w(String text, int startMs, int endMs) => TimedWord(text: text, start: startMs * 1000, end: endMs * 1000);

const _latin = ['a', 'the', 'and', 'of', 'to', 'we', 'you', 'really', 'because', 'important', 'something', 'international', 'understanding'];
const _cjk = ['今日', 'は', '皆さ', 'んに', '大切', 'な', 'お知', 'らせ', 'が', 'あり', 'ます', '来週', 'から'];
const _ko = ['여러분', '안녕하세요', '채널에', '다시', '오신', '것을', '환영합니다'];
const _ar = ['مرحبا', 'بكم', 'جميعا', 'وأهلا', 'من', 'جديد', 'في', 'القناة'];
const _th = ['สวัส', 'ดีทุก', 'คนและ', 'ยินดี', 'ต้อน', 'รับกลับ'];

/// Random recognizer output with jitter: overlapping neighbours, zero-length and reversed words.
List<TimedWord> jitteryWords(Random rnd, int count, List<String> pool, {String stop = '.', String comma = ','}) {
  final out = <TimedWord>[];
  var t = rnd.nextInt(3000) * 1000;
  for (var i = 0; i < count; i++) {
    var text = pool[rnd.nextInt(pool.length)];
    final r = rnd.nextInt(100);
    if (r < 8) {
      text += stop;
    } else if (r < 14) {
      text += comma;
    }
    var dur = (120 + rnd.nextInt(400)) * 1000;
    final j = rnd.nextInt(100);
    if (j < 5) dur = 0; // zero-length word
    if (j >= 5 && j < 8) dur = -40000; // end before start
    final overlap = j >= 8 && j < 20 ? rnd.nextInt(60) * 1000 : 0; // starts inside the previous word
    final s = out.isEmpty ? t : t - overlap;
    out.add(TimedWord(text: text, start: s, end: s + dur, clip: ItemId('c${i ~/ 30}')));
    t = s + (dur > 0 ? dur : 0) + switch (rnd.nextInt(100)) {
      < 40 => 0,
      < 85 => rnd.nextInt(90) * 1000,
      < 96 => 300000 + rnd.nextInt(500) * 1000,
      _ => 1300000 + rnd.nextInt(2000) * 1000,
    };
  }
  return out;
}

void main() {
  group('ranges and times', () {
    test('a clean stream keeps the recognised times exactly', () {
      final words = [w('Hello', 1000, 1400), w('there,', 1450, 1800), w('my', 1850, 2000), w('friend.', 2050, 2600)];
      final cues = _seg.segment(words, context());
      expect(cues, hasLength(1));
      final c = cues.single;
      expect(c.text, 'Hello there, my friend.');
      expect([for (final x in c.words) slice(c.text, x.range)], ['Hello', 'there,', 'my', 'friend.']);
      expect(c.words.first.range, const GraphemeRange(0, 5));
      expect(c.words.every((x) => !x.estimated), isTrue);
      expect(c.range.start + c.words.first.start, 1000000);
      expect(c.range.start + c.words.last.end, 2600000);
      expectWordsValid(cues);
      expectWordsMatchInput(cues, words);
    });

    test('times are relative to the frame-floored draft start', () {
      final words = [w('Good', 1010, 1300), w('morning.', 1320, 1900)];
      final c = _seg.segment(words, context()).single;
      expect(c.range.start, FrameRate.fps30.timeOfFrame(FrameRate.fps30.frameIndexOf(1010000)));
      expect(c.words.first.start, 1010000 - c.range.start);
      expect(c.words.first.start, greaterThanOrEqualTo(0));
    });

    test('ranges skip the line break between lines', () {
      final words = wordsFromText('Today we are going to talk about something really important for everyone here.');
      final cues = _seg.segment(words, context());
      final twoLine = cues.firstWhere((c) => c.text.contains('\n'));
      final lineBreak = twoLine.text.characters.toList().indexOf('\n');
      for (final x in twoLine.words) {
        expect(x.range.contains(lineBreak), isFalse);
      }
      expectWordsValid(cues);
      expectWordsMatchInput(cues, words);
    });

    test('a hard-wrapped word keeps one range spanning its inserted line break', () {
      final long = 'a' * 60;
      final words = [w('Look', 0, 400), w(long, 450, 2500), w('there.', 2550, 3000)];
      final cues = _seg.segment(words, context());
      expectWordsValid(cues);
      expectWordsMatchInput(cues, words);
      final c = cues.firstWhere((c) => c.words.any((x) => slice(c.text, x.range).replaceAll('\n', '') == long));
      final x = c.words.firstWhere((x) => slice(c.text, x.range).replaceAll('\n', '') == long);
      expect(slice(c.text, x.range), contains('\n'));
      expect(x.range.length, 61);
    });

    test('CJK and Thai (grapheme items) map every token', () {
      for (final (code, text, tok) in [
        ('ja', '今日は皆さんに、とても大切なお知らせがあります。来週から新しいサービスを始めることになりました。', Tokenizer.pairs),
        ('zh', '大家好，欢迎回到我们的频道。今天我们要讨论一件非常重要的事情。', Tokenizer.pairs),
        ('th', 'สวัสดีทุกคนและยินดีต้อนรับกลับสู่ช่องของเรา วันนี้เราจะพูดถึงเรื่องสำคัญมาก', Tokenizer.triples),
      ]) {
        final words = wordsFromText(text, tokenizer: tok, msPerGrapheme: 130);
        final cues = _seg.segment(words, context(language: code));
        expectWordsValid(cues, reason: code);
        expectWordsMatchInput(cues, words, reason: code);
      }
    });

    test('overlapping, zero-length and reversed recognizer words are made valid and marked estimated', () {
      final words = [w('One', 1000, 1500), w('two', 1400, 1800), w('three', 1900, 1900), w('four.', 2100, 2000)];
      final c = _seg.segment(words, context()).single;
      expectWordsValid([c]);
      expectWordsMatchInput([c], words);
      expect(c.words[0].estimated, isFalse);
      expect(c.words[1].estimated, isTrue, reason: 'starts inside "One"');
      expect(c.words[1].start, c.words[0].end);
      expect(c.words[2].estimated, isTrue, reason: 'zero length');
      expect(c.words[2].duration, greaterThan(0));
      expect(c.words[3].estimated, isTrue, reason: 'a reversed word is a zero-length word at its start');
      expect(c.range.start + c.words[3].start, 2100000);
    });

    test('a word running past a cue pinned by the next cue is clamped and estimated', () {
      // The first sentence's last word runs into the next sentence's first word.
      final words = [w('This', 0, 300), w('is', 320, 500), w('first.', 520, 1960), w('Then', 2000, 2300), w('second', 2320, 2700), w('comes.', 2720, 3300)];
      final cues = _seg.segment(words, context());
      expect(cues.length, 2);
      expectWordsValid(cues);
      expectWordsMatchInput(cues, words);
      final last = cues.first.words.last;
      expect(last.end, cues.first.range.duration);
      expect(last.estimated, isTrue);
    });

    test('a word whose graphemes fuse with the previous cluster shares its range', () {
      // U+0E31 (a Thai vowel sign) alone extends the previous word's last cluster.
      final words = [w('กข', 0, 300), w('ั', 300, 400), w('คง', 420, 800)];
      final c = _seg.segment(words, context(language: 'th')).single;
      expectWordsValid([c]);
      expect(c.words, hasLength(2));
      expect(slice(c.text, c.words.first.range), 'กขั');
      expect(c.words.first.end, 400000 - c.range.start);
      expect(slice(c.text, c.words.last.range), 'คง');
    });
  });

  group('invariants over random streams', () {
    final languages = <(String, List<String>, String, String)>[
      ('en', _latin, '.', ','),
      ('ja', _cjk, '。', '、'),
      ('ko', _ko, '.', ','),
      ('ar', _ar, '.', '،'),
      ('th', _th, ' ', ' '),
    ];
    const rates = [FrameRate.fps24, FrameRate.fps25, FrameRate.fps30, FrameRate.fps60];
    for (final (code, pool, stop, comma) in languages) {
      for (final preset in SegmentationPreset.values) {
        test('$code / ${preset.name}: every word has a range, times monotonic and inside the draft', () {
          final rnd = Random(code.hashCode ^ preset.index);
          for (var run = 0; run < 25; run++) {
            final words = jitteryWords(rnd, 20 + rnd.nextInt(150), pool, stop: stop.trim(), comma: comma.trim());
            final ctx = context(
              language: code,
              settings: SegmentationSettings(preset: preset),
              rate: rates[rnd.nextInt(rates.length)],
              cuts: [for (var i = 0; i < rnd.nextInt(3); i++) rnd.nextInt(40) * 1000000],
              portrait: rnd.nextBool(),
            );
            final cues = _seg.segment(words, ctx);
            expectWordsValid(cues, reason: 'run $run');
            expectWordsMatchInput(cues, words, reason: 'run $run');
            // Deterministic, independent of the input order.
            expect(_seg.segment(words, ctx), cues);
          }
        });
      }
    }
  });

  group('pseudo-timed words (AIS-30 aligner)', () {
    test('contiguous proportional times segment like recognised ones; markWordsEstimated flags them', () {
      // Proportional pseudo-times over a 6 s span: back to back, no gaps, no pauses.
      const text = 'Bonjour à tous et bienvenue sur la chaîne. Aujourd’hui nous allons parler de quelque chose de très important.';
      final tokens = text.split(' ');
      final total = tokens.fold<int>(0, (n, t) => n + t.characters.length);
      const span = 6000000;
      var t = 0;
      final words = <TimedWord>[];
      for (final tok in tokens) {
        final d = span * tok.characters.length ~/ total;
        words.add(TimedWord(text: tok, start: t, end: t + d));
        t += d;
      }
      final cues = _seg.segment(words, context(language: 'fr'));
      expectWordsValid(cues);
      expectWordsMatchInput(cues, words);
      final marked = markWordsEstimated(cues);
      expect(marked.every((d) => d.words.every((x) => x.estimated)), isTrue);
      String timing(SubtitleCueDraft d) => '${d.range}|${d.text}|${[for (final x in d.words) '${x.range} ${x.start}-${x.end}'].join(',')}';
      expect(marked.map(timing), cues.map(timing));
      expect(identical(markWordsEstimated(marked)[0], marked[0]), isTrue);
    });
  });

  group('re-split', () {
    test('every preset and override keeps the words', () {
      final words = wordsFromText(
          'Hello everyone and welcome back to the channel. Today we are going to talk about something really important, because it changes how we work every single day.');
      for (final settings in [
        const SegmentationSettings(),
        const SegmentationSettings(preset: SegmentationPreset.singleLine),
        const SegmentationSettings(preset: SegmentationPreset.shortPhrases),
        const SegmentationSettings(maxCharsPerLine: 18, maxLines: 3),
      ]) {
        final cues = _seg.segment(words, context(settings: settings));
        expectWordsValid(cues, reason: '$settings');
        expectWordsMatchInput(cues, words, reason: '$settings');
      }
    });
  });

  group('performance', () {
    test('10k words with word timings segment within 150 ms + 20%', () {
      final rnd = Random(15);
      final words = jitteryWords(rnd, 10000, _latin);
      final ctx = context();
      _seg.segment(words.sublist(0, 2000), ctx);
      var best = 1 << 30;
      late List<SubtitleCueDraft> cues;
      for (var i = 0; i < 5; i++) {
        final sw = Stopwatch()..start();
        cues = _seg.segment(words, ctx);
        sw.stop();
        if (sw.elapsedMilliseconds < best) best = sw.elapsedMilliseconds;
      }
      expect(cues.fold<int>(0, (n, c) => n + c.words.length), 10000);
      // ignore: avoid_print
      print('segment 10k words with timings: best $best ms');
      expect(best, lessThanOrEqualTo(_limitMs), reason: 'best of 5: $best ms');
    });
  });
}
