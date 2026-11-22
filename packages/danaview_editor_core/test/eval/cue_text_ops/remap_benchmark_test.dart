// OWNER: AIS-03
//
// Remap budget (AIS-03 acceptance): remapping 3,000 cues of 80 graphemes (spans, marks and words
// on every cue; one word replaced per cue) takes ≤ 50 ms. As in the other core benchmarks the
// median of warm runs is asserted: DV_PERF_STRICT=1 (a quiet dev Mac) asserts the budget itself,
// otherwise (a loaded runner) a 3× looser limit. The number is printed.

import 'dart:io' show Platform;

import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:test/test.dart';

import 'support.dart';

final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 3;
const int budgetUs = 50000;

void main() {
  test('remapping 3,000 cues of 80 graphemes ≤ 50 ms', () {
    const latin = ['a', 'e', 'i', 'o', 'n', 's', 't', 'r', ' ', ' ', '😀'];
    final gen = RandomCueText(3);
    final edits = <(String, String, List<CueSpan>, List<GraphemeRange>, List<CueWord>)>[];
    for (var k = 0; k < 3000; k++) {
      final g = gen.graphemeList(80, alphabet: latin);
      final old = g.join();
      // Replace one word with another of a different length.
      final words = estimateWordTimings(old, 3000000);
      final w = words[gen.rnd.nextInt(words.length)];
      final neu = [...g.sublist(0, w.range.start), 'replaced', ...g.sublist(w.range.end)].join();
      edits.add((old, neu, gen.spans(80), gen.marks(old), words));
    }
    void run() {
      for (final (o, n, s, m, w) in edits) {
        remapForEdit(o, n, s, m, w, duration: 3000000);
      }
    }

    for (var i = 0; i < 3; i++) {
      run(); // warm up
    }
    final times = <int>[];
    final sw = Stopwatch();
    for (var i = 0; i < 7; i++) {
      sw
        ..reset()
        ..start();
      run();
      sw.stop();
      times.add(sw.elapsedMicroseconds);
    }
    times.sort();
    final median = times[times.length ~/ 2];
    final limit = _perfStrict ? budgetUs : budgetUs * _looseFactor;
    // ignore: avoid_print
    print('remapForEdit 3000×80: median ${median / 1000} ms (limit ${limit / 1000} ms, '
        '${_perfStrict ? 'DV_PERF_STRICT=1' : 'loose ×$_looseFactor'})');
    expect(median, lessThanOrEqualTo(limit));
  });
}
