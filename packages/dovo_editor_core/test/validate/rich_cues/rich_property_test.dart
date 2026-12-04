// OWNER: AIS-02
//
// Properties of I10/I11 on random rich projects (AIS-02 acceptance):
// * `randomProject(…, richCues: true)` is valid and really rich;
// * incremental `validate(only: S)` equals the full result filtered to S on 500 random rich
//   projects, valid and corrupted (rich and v1 corruptions);
// * `repair()` of a corrupted rich project validates clean, reports what it fixed and is
//   idempotent; `repair()` of a valid rich project is the identity.

import 'dart:math';

import 'package:test/test.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../support/random_project.dart';
import '../corruption.dart';

typedef RichCorruption = EditProject? Function(EditProject p, Random rnd);

/// Replaces one random subtitle cue (or null when there is none) through [update].
EditProject? _onCue(EditProject p, Random rnd, SubtitleCue? Function(SubtitleCue c, Random rnd) update) {
  final spots = <(int, int)>[];
  for (var t = 0; t < p.tracks.length; t++) {
    final items = p.tracks[t].items;
    for (var i = 0; i < items.length; i++) {
      if (items[i] is SubtitleCue) spots.add((t, i));
    }
  }
  if (spots.isEmpty) return null;
  final (ti, ii) = spots[rnd.nextInt(spots.length)];
  final track = p.tracks[ti];
  final next = update(track.items[ii] as SubtitleCue, rnd);
  if (next == null) return null;
  final items = [...track.items]..[ii] = next;
  final tracks = [...p.tracks]..[ti] = track.copyWith(items: items);
  return p.copyWith(timeline: p.timeline.copyWith(tracks: tracks));
}

EditProject? _onData(EditProject p, Random rnd, SubtitleTrackData Function(SubtitleTrackData d, Random rnd) update) {
  final subs = [for (var t = 0; t < p.tracks.length; t++) if (p.tracks[t].subtitle != null) t];
  if (subs.isEmpty) return null;
  final ti = subs[rnd.nextInt(subs.length)];
  final tracks = [...p.tracks]..[ti] = p.tracks[ti].copyWith(subtitle: update(p.tracks[ti].subtitle!, rnd));
  return p.copyWith(timeline: p.timeline.copyWith(tracks: tracks));
}

const CueStyleOverride _bold = CueStyleOverride(bold: true);

/// Rich corruptions: each breaks one I10/I11 rule (or, rarely, lands on a still-valid value).
final Map<String, RichCorruption> richCorruptions = {
  'span beyond text': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: [CueSpan(GraphemeRange(0, 200 + r.nextInt(9)), _bold)])),
  'span empty': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: [...c.spans, const CueSpan(GraphemeRange(1, 1), _bold)])),
  'spans overlap': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: const [CueSpan(GraphemeRange(0, 2), _bold), CueSpan(GraphemeRange(1, 3), CueStyleOverride(italic: true))])),
  'spans unmerged': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: const [CueSpan(GraphemeRange(0, 1), _bold), CueSpan(GraphemeRange(1, 2), _bold)])),
  'span empty style': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: const [CueSpan(GraphemeRange(0, 1), CueStyleOverride.none)])),
  'span size scale': (p, r) => _onCue(p, r, (c, r) => c.copyWith(spans: [CueSpan(const GraphemeRange(0, 1), CueStyleOverride(sizeScale: 3.1 + r.nextDouble()))])),
  'mark on letter': (p, r) => _onCue(p, r, (c, r) => c.copyWith(emojiMarks: const [GraphemeRange(0, 1)])),
  'mark beyond text': (p, r) => _onCue(p, r, (c, r) => c.copyWith(emojiMarks: const [GraphemeRange(300, 301)])),
  'word after cue': (p, r) => _onCue(p, r, (c, r) => c.copyWith(words: [CueWord(const GraphemeRange(0, 1), 0, c.duration + 1 + r.nextInt(1000))])),
  'word negative': (p, r) => _onCue(p, r, (c, r) => c.copyWith(words: const [CueWord(GraphemeRange(0, 1), -1, 10)])),
  'words reversed': (p, r) => c2(p, r),
  'word range beyond text': (p, r) => _onCue(p, r, (c, r) => c.copyWith(words: const [CueWord(GraphemeRange(0, 400), 0, 10)])),
  'empty override': (p, r) => _onCue(p, r, (c, r) => c.copyWith(styleOverride: CueStyleOverride.none)),
  'override size scale': (p, r) => _onCue(p, r, (c, r) => c.copyWith(styleOverride: CueStyleOverride(sizeScale: r.nextDouble() * 0.49))),
  'placement x': (p, r) => _onCue(p, r, (c, r) => c.copyWith(placement: CuePlacement(x: r.nextBool() ? 0.96 + r.nextDouble() : -r.nextDouble()))),
  'placement y': (p, r) => _onCue(p, r, (c, r) => c.copyWith(placement: CuePlacement(vertical: CustomSubtitlePosition(1.01 + r.nextDouble())))),
  'empty placement': (p, r) => _onCue(p, r, (c, r) => c.copyWith(placement: const CuePlacement())),
  'emotion intensity': (p, r) => _onCue(p, r, (c, r) => c.copyWith(emotion: CueEmotion(label: EmotionLabel.joy, intensity: r.nextBool() ? 0 : 4))),
  'emotion confidence': (p, r) => _onCue(p, r, (c, r) => c.copyWith(emotion: CueEmotion(label: EmotionLabel.joy, confidence: 1.01 + r.nextDouble()))),
  'dangling speaker': (p, r) => _onCue(p, r, (c, r) => c.copyWith(speaker: const SpeakerId('sp_dangling0000'))),
  'speaker prefix': (p, r) => _onData(p, r, (d, r) => d.copyWith(speakers: [...d.speakers, const Speaker(id: SpeakerId('xx_bad'), name: 'X')])),
  'speaker duplicate': (p, r) => _onData(p, r, (d, r) {
        const s = Speaker(id: SpeakerId('sp_dup000000000'), name: 'D');
        return d.copyWith(speakers: [...d.speakers, s, s]);
      }),
  'too many speakers': (p, r) => _onData(p, r, (d, r) => d.copyWith(speakers: [
        for (var k = 0; k < 33; k++) Speaker(id: SpeakerId('sp_many${k.toString().padLeft(8, '0')}'), name: 'S$k'),
      ])),
  'speaker colour': (p, r) => _onData(p, r, (d, r) => d.copyWith(speakers: [...d.speakers, const Speaker(id: SpeakerId('sp_neg000000000'), name: 'N', colorIndex: -2)])),
  'preset ref': (p, r) => _onData(p, r, (d, r) => d.copyWith(presetRef: const SubtitlePresetRef(id: 'bad id'))),
  'line height': (p, r) => _onData(p, r, (d, r) => d.copyWith(style: d.style.copyWith(lineHeight: 3.5 + r.nextDouble()))),
  'letter spacing': (p, r) => _onData(p, r, (d, r) => d.copyWith(style: d.style.copyWith(letterSpacing: -21 - r.nextDouble()))),
  'karaoke highlight': (p, r) => _onData(p, r, (d, r) => d.copyWith(karaoke: d.karaoke.copyWith(highlight: const CueStyleOverride(fontFamily: '')))),
};

/// Words in descending order.
EditProject? c2(EditProject p, Random r) => _onCue(p, r, (c, r) {
      if (c.duration < 4) return null;
      return c.copyWith(words: [CueWord(const GraphemeRange(1, 2), c.duration ~/ 2, c.duration), CueWord(const GraphemeRange(0, 1), 0, c.duration ~/ 2)]);
    });

/// [p] with 1–[maxCount] random rich corruptions.
EditProject corruptRich(EditProject p, Random rnd, {int maxCount = 3}) {
  final names = richCorruptions.keys.toList();
  var out = p;
  for (var k = 1 + rnd.nextInt(maxCount); k > 0; k--) {
    out = richCorruptions[names[rnd.nextInt(names.length)]]!(out, rnd) ?? out;
  }
  return out;
}

const RandomProjectSpec rich = RandomProjectSpec(items: 40, richCues: true, maxSubtitleLanes: 3);

void main() {
  test('random rich projects are valid and carry every rich field', () {
    var spans = 0, marks = 0, words = 0, overrides = 0, placements = 0, emotions = 0, speakers = 0, translated = 0;
    var karaoke = 0, presets = 0, trackSpeakers = 0;
    for (var seed = 0; seed < 120; seed++) {
      final p = randomProject(seed, rich);
      expect(validate(p), isEmpty, reason: 'seed $seed: ${validate(p).take(3).join('\n')}');
      for (final t in p.tracks) {
        final d = t.subtitle;
        if (d == null) continue;
        if (d.karaoke.isOn) karaoke++;
        if (d.presetRef != null) presets++;
        if (d.speakers.isNotEmpty) trackSpeakers++;
        for (final c in t.items.whereType<SubtitleCue>()) {
          if (c.spans.isNotEmpty) spans++;
          if (c.emojiMarks.isNotEmpty) marks++;
          if (c.words.isNotEmpty) words++;
          if (c.styleOverride != null) overrides++;
          if (c.placement != null) placements++;
          if (c.emotion != null) emotions++;
          if (c.speaker != null) speakers++;
          if (c.origin == CueOrigin.translated) translated++;
        }
      }
    }
    for (final (name, n) in [
      ('spans', spans), ('marks', marks), ('words', words), ('overrides', overrides), ('placements', placements),
      ('emotions', emotions), ('speakers', speakers), ('translated', translated), ('karaoke', karaoke),
      ('presets', presets), ('track speakers', trackSpeakers),
    ]) {
      expect(n, greaterThan(10), reason: name);
    }
  });

  test('the rich pass leaves everything but subtitle lanes identical to the plain project', () {
    for (var seed = 0; seed < 30; seed++) {
      final plain = randomProject(seed, const RandomProjectSpec(items: 40, maxSubtitleLanes: 3));
      final r = randomProject(seed, rich);
      expect(r.tracks.length, plain.tracks.length);
      for (var t = 0; t < r.tracks.length; t++) {
        final a = plain.tracks[t];
        final b = r.tracks[t];
        if (a.kind != TrackKind.subtitle) {
          expect(b, a);
        } else {
          expect([for (final i in b.items) (i.id, i.start, i.duration)], [for (final i in a.items) (i.id, i.start, i.duration)]);
        }
      }
      expect(r.markers, plain.markers);
      expect(r.pool, plain.pool);
    }
  });

  test('incremental only: equals full validation on 500 random rich projects', () {
    var withViolations = 0;
    var withRichViolations = 0;
    for (var seed = 0; seed < 500; seed++) {
      final rnd = Random(seed);
      var p = randomProject(seed, rich);
      if (seed % 5 != 0) p = corruptRich(p, rnd);
      if (seed % 7 == 0) p = corrupt(p, rnd, maxCount: 2);
      final full = validate(p);
      if (full.isNotEmpty) withViolations++;
      if (full.any((v) => v.invariant == Invariant.i10RichCues || v.invariant == Invariant.i11SubtitleTracks)) withRichViolations++;
      final ids = p.tracks.map((t) => t.id).toList();
      for (var round = 0; round < 3; round++) {
        final only = {for (final id in ids) if (rnd.nextBool()) id};
        final expected = [for (final v in full) if (v.track == null || only.contains(v.track)) v];
        expect(validate(p, only: only), expected, reason: 'seed $seed only $only');
      }
      final union = <Violation>{};
      for (final id in ids.toSet()) {
        union.addAll(validate(p, only: {id}));
      }
      expect(union, full.toSet(), reason: 'seed $seed');
    }
    expect(withViolations, greaterThan(300));
    expect(withRichViolations, greaterThan(250));
  });

  test('every rich corruption is detected and repaired', () {
    for (final entry in richCorruptions.entries) {
      var hits = 0;
      for (var seed = 0; seed < 30; seed++) {
        final bad = entry.value(randomProject(seed, const RandomProjectSpec(items: 24, richCues: true, maxSubtitleLanes: 3)), Random(seed));
        if (bad == null) continue;
        final v = validate(bad);
        if (v.isEmpty) continue;
        hits++;
        final (fixed, warnings) = repair(bad, ids: SeededIdGenerator(seed));
        expect(validate(fixed), isEmpty, reason: '${entry.key} seed $seed: ${validate(fixed).take(3).join('\n')}');
        expect(warnings, isNotEmpty, reason: entry.key);
      }
      expect(hits, greaterThan(10), reason: '${entry.key} is rarely detected');
    }
  });

  test('repair of 300 corrupted rich projects validates clean and is idempotent', () {
    for (var seed = 0; seed < 300; seed++) {
      final rnd = Random(seed);
      var bad = corruptRich(randomProject(seed, rich), rnd, maxCount: 5);
      if (seed.isOdd) bad = corrupt(bad, rnd, maxCount: 3);
      final (fixed, warnings) = repair(bad, ids: SeededIdGenerator(seed));
      final left = validate(fixed);
      expect(left, isEmpty, reason: 'seed $seed: ${left.take(4).join('\n')}');
      if (validate(bad).isNotEmpty) expect(warnings, isNotEmpty);
      final (again, more) = repair(fixed);
      expect(identical(again, fixed), isTrue, reason: 'seed $seed');
      expect(more, isEmpty);
    }
  });

  test('repair of a valid rich project is the identity with no warnings', () {
    for (var seed = 0; seed < 50; seed++) {
      final p = randomProject(seed, rich);
      final (out, warnings) = repair(p);
      expect(identical(out, p), isTrue);
      expect(warnings, isEmpty);
    }
  });
}
