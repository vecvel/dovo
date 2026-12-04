// OWNER: AIS-12
//
// AIS-12 acceptance (D-68, D-69): reveal keys exact at word boundaries and monotonic; fill ramps
// linear; counts offset by the speaker prefix clusters; estimated words for a cue without words;
// `karaokeRevealAt` evaluates the same keys.

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

const _anna = Speaker(id: SpeakerId('sp_anna00000001'), name: 'Anna');

SubtitleTrackData _track(KaraokeMode mode, {SpeakerDisplay display = SpeakerDisplay.none}) =>
    SubtitleTrackData(karaoke: KaraokeSettings(mode: mode), speakers: const [_anna], speakerDisplay: display);

// "Hello big world": words [0,5) 100–400 ms, [6,9) 500–700 ms, [10,15) 700–1,000 ms.
final _cue = cueOf('Hello big world', duration: 1200000, words: const [
  CueWord(GraphemeRange(0, 5), 100000, 400000),
  CueWord(GraphemeRange(6, 9), 500000, 700000),
  CueWord(GraphemeRange(10, 15), 700000, 1000000),
]);

List<(int, double)> _plain(List<KaraokeRevealKey> keys) => [for (final k in keys) (k.t, k.n)];

void _expectMonotonic(List<KaraokeRevealKey> keys) {
  for (var i = 1; i < keys.length; i++) {
    expect(keys[i].t, greaterThan(keys[i - 1].t), reason: 'time strictly increasing at $i');
    expect(keys[i].n, greaterThanOrEqualTo(keys[i - 1].n), reason: 'count non-decreasing at $i');
  }
}

void main() {
  group('progressive', () {
    test('steps to each word end at the word start', () {
      final keys = karaokeRevealKeys(_cue, _track(KaraokeMode.progressive));
      expect(_plain(keys), [
        (0, 0.0),
        (99999, 0.0),
        (100000, 5.0),
        (499999, 5.0),
        (500000, 9.0),
        (699999, 9.0),
        (700000, 15.0),
      ]);
      _expectMonotonic(keys);
    });

    test('exact at word boundaries', () {
      final t = _track(KaraokeMode.progressive);
      expect(karaokeRevealAt(_cue, t, 0), 0);
      expect(karaokeRevealAt(_cue, t, 99999), 0);
      expect(karaokeRevealAt(_cue, t, 100000), 5);
      expect(karaokeRevealAt(_cue, t, 399999), 5);
      expect(karaokeRevealAt(_cue, t, 499999), 5);
      expect(karaokeRevealAt(_cue, t, 500000), 9);
      expect(karaokeRevealAt(_cue, t, 700000), 15);
      expect(karaokeRevealAt(_cue, t, 5000000), 15);
      expect(karaokeRevealAt(_cue, t, -10), 0);
    });

    test('a word at the cue start has no key before 0', () {
      final c = cueOf('ab cd', words: const [CueWord(GraphemeRange(0, 2), 0, 300000), CueWord(GraphemeRange(3, 5), 300000, 600000)]);
      expect(_plain(karaokeRevealKeys(c, _track(KaraokeMode.progressive))), [(0, 2.0), (299999, 2.0), (300000, 5.0)]);
    });
  });

  group('fill', () {
    test('ramps linearly across each word and holds in gaps', () {
      final keys = karaokeRevealKeys(_cue, _track(KaraokeMode.fill));
      expect(_plain(keys), [
        (0, 0.0),
        (100000, 0.0),
        (400000, 5.0),
        (500000, 5.0),
        (700000, 9.0),
        (1000000, 15.0),
      ]);
      _expectMonotonic(keys);
    });

    test('linear inside a word, exact at its ends', () {
      final t = _track(KaraokeMode.fill);
      expect(karaokeRevealAt(_cue, t, 100000), 0);
      expect(karaokeRevealAt(_cue, t, 250000), closeTo(2.5, 1e-12));
      expect(karaokeRevealAt(_cue, t, 400000), 5);
      expect(karaokeRevealAt(_cue, t, 450000), 5);
      expect(karaokeRevealAt(_cue, t, 600000), closeTo(7, 1e-12));
      expect(karaokeRevealAt(_cue, t, 700000), 9);
      expect(karaokeRevealAt(_cue, t, 850000), closeTo(12, 1e-12));
      expect(karaokeRevealAt(_cue, t, 1000000), 15);
      for (var us = 100000; us < 400000; us += 7919) {
        expect(karaokeRevealAt(_cue, t, us), closeTo(5 * (us - 100000) / 300000, 1e-9));
      }
    });
  });

  group('speaker prefix offset', () {
    test('counts shift by the prefix clusters; the prefix shows from the start', () {
      final c = _cue.copyWith(speaker: _anna.id);
      for (final mode in [KaraokeMode.progressive, KaraokeMode.fill]) {
        final plain = karaokeRevealKeys(_cue, _track(mode));
        final prefixed = karaokeRevealKeys(c, _track(mode, display: SpeakerDisplay.prefix));
        expect(_plain(prefixed), [for (final k in plain) (k.t, k.n + 6)], reason: mode.name);
        final layout = cueLayoutSpecOf(c, _track(mode, display: SpeakerDisplay.prefix), const CanvasSpec());
        expect(prefixed.last.n, layout.graphemeCount, reason: 'the last word ends at the laid-out text end');
      }
    });

    test('colour display alone adds no offset', () {
      final c = _cue.copyWith(speaker: _anna.id);
      expect(karaokeRevealKeys(c, _track(KaraokeMode.fill, display: SpeakerDisplay.color)), karaokeRevealKeys(_cue, _track(KaraokeMode.fill)));
    });
  });

  group('estimated words', () {
    test('used when the cue has none; proportional to graphemes', () {
      final c = cueOf('aa bbbb', duration: 700000);
      final est = estimatedWordsFor(c);
      expect(est, everyElement(isA<CueWord>().having((w) => w.estimated, 'estimated', isTrue)));
      expect(karaokeWordsOf(c), est);
      expect(karaokeWordsOf(_cue), _cue.words);
      final keys = karaokeRevealKeys(c, _track(KaraokeMode.fill));
      _expectMonotonic(keys);
      expect(keys.last.n, 7);
      expect(keys.last.t, lessThanOrEqualTo(700000));
      expect(est.first.range, const GraphemeRange(0, 2));
      expect(karaokeRevealAt(c, _track(KaraokeMode.fill), est.first.end), 2);
    });

    test('a cue without words or text reveals nothing beyond the prefix', () {
      expect(_plain(karaokeRevealKeys(cueOf(''), _track(KaraokeMode.fill))), [(0, 0.0)]);
    });
  });

  group('robustness', () {
    test('off: no keys and no reveal', () {
      expect(karaokeRevealKeys(_cue, _track(KaraokeMode.off)), isEmpty);
      expect(karaokeRevealAt(_cue, _track(KaraokeMode.off), 500000), isNull);
    });

    test('word times are clamped to the cue and ranges to the text; never decreasing', () {
      final c = cueOf('ab cd ef', duration: 1000000, words: const [
        CueWord(GraphemeRange(0, 2), 200000, 500000),
        CueWord(GraphemeRange(3, 5), 100000, 300000), // out of order in time
        CueWord(GraphemeRange(0, 1), 600000, 700000), // range behind: ignored
        CueWord(GraphemeRange(6, 99), 900000, 3000000), // past the end
      ]);
      for (final mode in [KaraokeMode.progressive, KaraokeMode.fill]) {
        final keys = karaokeRevealKeys(c, _track(mode));
        _expectMonotonic(keys);
        expect(keys.last.n, 8, reason: mode.name);
        expect(keys.last.t, lessThanOrEqualTo(1000000), reason: mode.name);
      }
    });

    test('evaluateRevealKeys', () {
      expect(evaluateRevealKeys(const [], 5), 0);
      const keys = <KaraokeRevealKey>[(t: 10, n: 1), (t: 20, n: 3)];
      expect(evaluateRevealKeys(keys, 0), 1);
      expect(evaluateRevealKeys(keys, 15), 2);
      expect(evaluateRevealKeys(keys, 25), 3);
    });
  });
}
