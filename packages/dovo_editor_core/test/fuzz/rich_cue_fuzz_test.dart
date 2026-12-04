// OWNER: AIS-05
//
// Rich cue fuzz-lite (AI_STUDIO_PLAN AIS-05): 200 seeds × 500 steps of the span-aware subtitle
// commands and the rich cue / track commands on CORE-08 random projects with rich cues (AIS-02),
// driven through `EditSession` with the CORE-34 harness's `Choices` stream and ids. After every
// step:
//
// * the full `validate()` of the project is empty, and no command is refused with
//   `InternalInconsistency` (an exception or a broken invariant inside a command);
// * the history model holds: undo and redo land on the identical lanes of the modelled
//   snapshots, and a full walk (undo^n then redo^n) does too at the end of the run;
// * the JSON round trip `decode(encode(p))` (schema 2, AIS-04) is the identity without warnings,
//   and every tenth check a cold re-encode gives the same bytes.
//
// Every command of AIS-05 must have changed the project at least once over the seeds.
// Environment (local exploration): FUZZ_FIRST, FUZZ_SEEDS (default 200), FUZZ_STEPS (default 500).

@Tags(['fuzz-lite'])
library;

import 'dart:io';
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:dovo_editor_core/codec.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import '../support/random_project.dart';
import 'fuzz_choices.dart';

int _env(String name, int fallback) => int.tryParse(Platform.environment[name] ?? '') ?? fallback;

/// The commands this fuzz must apply at least once over the seeds.
const List<String> richCommandNames = [
  'SetCueText', 'SplitCue', 'SplitCueAtGrapheme', 'MergeCues', 'SetCueRange', 'ShiftCues', 'ImportSubtitles',
  'ApplyCueStyle', 'ClearCueStyle', 'SetCuePlacement', 'SetCueWords', 'SetSubtitleKaraoke', 'SetSubtitleDirection',
  'SetSpeakerDisplay', 'SetEmotionStyles', 'ApplySubtitlePreset',
];

/// Text edits the fuzz types into cues: words, emoji, scripts without spaces, combining marks.
const List<String> _snippets = [
  'word', 'new', ' ', 'and then', '👋', '👨‍👩‍👧', '🇯🇵', '1️⃣', 'é', '字幕', 'مرحبا', 'नमस्ते', '!', '\n', 'Ok',
];

final class _Failure {
  _Failure(this.seed, this.step, this.what);
  final int seed;
  final int step;
  final String what;
  @override
  String toString() => 'seed $seed step $step: $what';
}

final class _Fail implements Exception {
  _Fail(this.what);
  final String what;
}

final class _RichFuzz {
  _RichFuzz(this.seed, this.steps);

  final int seed;
  final int steps;
  final Map<String, int> applied = {};
  late EditSession s;
  final List<Timeline> states = [];
  int cursor = 0;
  final ProjectJsonCodec codec = ProjectJsonCodec();
  int jsonChecks = 0;

  static EditProject start(int seed) {
    final rates = FrameRate.supportedProjectRates;
    return randomProject(
      seed,
      RandomProjectSpec(
        items: 12 + (seed * 37) % 50,
        frameRate: FrameRate(rates[(seed * 7) % rates.length], 1),
        transitions: seed % 3 == 0,
        ramps: false,
        keyframes: false,
        markers: false,
        richCues: true,
      ),
    );
  }

  _Failure? run() {
    var step = -1;
    String? action;
    try {
      s = EditSession(start(seed), ids: SeededIdGenerator(seed + 1), clock: () => DateTime.utc(2026, 11, 22));
      states.add(s.committedProject.timeline);
      _check(s.project);
      for (step = 0; step < steps; step++) {
        final c = Choices.random(Random(seed * 1000003 + step));
        switch (c.weighted(const [80, 9, 8, 3])) {
          case 0:
            final cmd = _command(s.project, c);
            action = '$cmd';
            _apply(cmd);
          case 1:
            action = 'undo';
            _undo();
          case 2:
            action = 'redo';
            _redo();
          default:
            action = 'walk';
            _walk();
        }
        _check(s.project);
      }
      action = 'final walk';
      _walk();
      return null;
    } on _Fail catch (e) {
      return _Failure(seed, step, '${e.what} (after $action)');
    } catch (e, st) {
      return _Failure(seed, step, '$e (after $action)\n${st.toString().split('\n').take(8).join('\n')}');
    }
  }

  void _apply(EditCommand cmd) {
    final out = s.apply(cmd);
    final r = out.rejection;
    if (r is InternalInconsistency) throw _Fail('InternalInconsistency $r');
    if (!out.changed) return;
    final name = '${cmd.runtimeType}';
    applied[name] = (applied[name] ?? 0) + 1;
    states
      ..length = cursor + 1
      ..add(s.committedProject.timeline);
    cursor++;
    if (s.history.position != cursor) {
      // The session evicted old entries (history limits): rebase the model.
      final drop = cursor - s.history.position;
      states.removeRange(0, drop);
      cursor -= drop;
    }
  }

  void _expectState(String what) {
    final t = s.committedProject.timeline;
    final m = states[cursor];
    if (t.tracks.length != m.tracks.length) throw _Fail('$what: lane count differs from the model');
    for (var i = 0; i < t.tracks.length; i++) {
      if (!identical(t.tracks[i], m.tracks[i])) throw _Fail('$what: lane $i is not the modelled snapshot');
    }
  }

  void _undo() {
    if (s.undo() == null) {
      if (cursor != 0 && s.history.position != 0) throw _Fail('undo refused with history left');
      return;
    }
    cursor--;
    _expectState('undo');
  }

  void _redo() {
    if (s.redo() == null) {
      if (cursor != states.length - 1) throw _Fail('redo refused with entries left');
      return;
    }
    cursor++;
    _expectState('redo');
  }

  void _walk() {
    final n = cursor;
    for (var i = 0; i < n; i++) {
      _undo();
    }
    for (var i = 0; i < n; i++) {
      _redo();
    }
    _expectState('walk');
  }

  void _check(EditProject p) {
    final v = validate(p);
    if (v.isNotEmpty) throw _Fail('validator: ${v.take(3).toList()}');
    final text = codec.encode(p);
    final decoded = codec.decode(text);
    if (decoded.warnings.isNotEmpty) throw _Fail('decode warnings ${decoded.warnings.take(3).toList()}');
    if (decoded.project != p) throw _Fail('decode(encode(p)) != p');
    if (++jsonChecks % 10 == 0 && ProjectJsonCodec().encode(decoded.project) != text) {
      throw _Fail('a cold re-encode of the decoded project differs');
    }
  }

  // -------------------------------------------------------------------------------------------
  // Command generator.
  // -------------------------------------------------------------------------------------------

  List<Track> _lanes(EditProject p) => [for (final t in p.tracks) if (t.kind == TrackKind.subtitle) t];

  List<(Track, int, SubtitleCue)> _cues(EditProject p) => [
        for (final t in _lanes(p))
          for (var i = 0; i < t.items.length; i++)
            if (t.items[i] case final SubtitleCue c) (t, i, c),
      ];

  GraphemeRange _range(Choices c, int n) {
    if (c.chance(1, 30)) return GraphemeRange(c.below(4) - 2, c.below(4));
    final a = c.below(n + 1);
    final b = a + 1 + c.below(max(1, n - a + 2));
    return GraphemeRange(a, b);
  }

  CueStyleOverride _patch(Choices c) {
    if (c.chance(1, 40)) return CueStyleOverride(sizeScale: c.flip() ? 9 : 0.1);
    return CueStyleOverride(
      fontFamily: c.chance(1, 5) ? c.pick(const ['inter', 'lora', 'montserrat']) : null,
      sizeScale: c.chance(1, 4) ? 0.5 + c.below(6) * 0.5 : null,
      bold: c.chance(1, 3) ? c.flip() : null,
      italic: c.chance(1, 4) ? c.flip() : null,
      underline: c.chance(1, 5) ? c.flip() : null,
      strike: c.chance(1, 8) ? c.flip() : null,
      color: c.chance(1, 3) ? c.pick(const [0xFFFF0000, 0xFF00FF00, 0xFFFFD400]) : null,
      highlight: switch (c.below(8)) { 0 => const Opt.off(), 1 => const Opt.value(0x80000000), _ => const Opt.inherit() },
      outline: switch (c.below(8)) { 0 => const Opt.off(), 1 => const Opt.value(StrokeStyle(widthPt: 3)), _ => const Opt.inherit() },
    );
  }

  Set<CueStyleField>? _fields(Choices c) =>
      c.flip() ? null : {for (var i = 0; i < 1 + c.below(3); i++) c.pick(CueStyleField.values)};

  String _edit(Choices c, String text) {
    final gs = text.characters.toList();
    final at = c.below(gs.length + 1);
    final cut = min(gs.length, at + c.below(4));
    return switch (c.below(4)) {
      0 => [...gs.take(at), c.pick(_snippets), ...gs.skip(at)].join(),
      1 => [...gs.take(at), ...gs.skip(cut)].join(),
      2 => [...gs.take(at), c.pick(_snippets), ...gs.skip(cut)].join(),
      _ => c.chance(1, 3) ? '${c.pick(_snippets)} ${c.pick(_snippets)}' : text.toUpperCase(),
    };
  }

  List<CueWord> _words(Choices c, SubtitleCue cue) {
    final est = estimateWordTimings(cue.text, cue.duration);
    if (c.chance(1, 6) && est.length >= 2) return [est[1], est[0]]; // unsorted: refused
    if (c.chance(1, 8)) return const [];
    return est;
  }

  List<SubtitleCueDraft> _drafts(Choices c, EditProject p) {
    final rate = p.settings.frameRate;
    final out = <SubtitleCueDraft>[];
    var k = c.below(400);
    for (var i = 0; i < 1 + c.below(5); i++) {
      final n = 1 + c.below(60);
      final text = c.chance(1, 10) ? '  ' : '${c.pick(_snippets)} ${c.pick(_snippets)} ${c.pick(const ['one', 'two three'])}';
      final range = TimeRange(rate.timeOfFrame(k), rate.timeOfFrame(k + n));
      final g = text.characters.length;
      final words = c.flip() ? estimateWordTimings(text, range.duration) : <CueWord>[];
      final spans = [if (c.flip()) CueSpan(_range(c, g), _patch(c))];
      out.add(SubtitleCueDraft(range, text, words: words, spans: spans));
      k += c.chance(1, 4) ? n - c.below(n) : n + c.below(20);
    }
    return out;
  }

  EditCommand _command(EditProject p, Choices c) {
    final rate = p.settings.frameRate;
    final lanes = _lanes(p);
    final cues = _cues(p);
    final laneId = lanes.isEmpty ? const TrackId('tr_none') : c.pick(lanes).id;
    if (cues.isEmpty || c.chance(1, 25)) {
      return ImportSubtitles(_drafts(c, p),
          mode: lanes.isNotEmpty && c.flip() ? SubtitleImportMode.replace : SubtitleImportMode.newTrack,
          track: lanes.isEmpty ? null : laneId,
          name: 'Fuzz');
    }
    final (lane, index, cue) = c.pick(cues);
    final n = cue.text.characters.length;
    Set<ItemId> some() => {cue.id, for (var i = 0; i < c.below(3); i++) c.pick(cues).$3.id};
    final k0 = rate.frameIndexOf(cue.start);
    final k1 = rate.frameIndexOf(cue.end);
    switch (c.below(19)) {
      case 0:
      case 1:
        return SetCueText(cue.id, _edit(c, cue.text));
      case 2:
        return SplitCue(cue.id, rate.timeOfFrame(k0 + c.below(max(1, k1 - k0 + 1))),
            textSplit: c.chance(1, 3) ? c.below(cue.text.length + 1) : null);
      case 3:
        return SplitCueAtGrapheme(cue.id, c.below(n + 1));
      case 4:
        final last = min(lane.items.length - 1, index + 1 + c.below(2));
        return MergeCues({for (var i = index; i <= last; i++) lane.items[i].id});
      case 5:
        final ds = c.below(21) - 10;
        final de = c.chance(1, 3) ? ds : c.below(21) - 10;
        return SetCueRange(cue.id, rate.timeOfFrame(k0 + ds), rate.timeOfFrame(k1 + de), clamp: c.flip());
      case 6:
        return ShiftCues(lane.id, rate.timeOfFrame(c.below(11)) * (c.flip() ? 1 : -1));
      case 7:
      case 8:
        return ApplyCueStyle(some(), _patch(c), range: c.chance(1, 3) ? null : _range(c, n));
      case 9:
        return ClearCueStyle(some(), range: c.flip() ? null : _range(c, n), fields: _fields(c));
      case 10:
        return SetCuePlacement(
            some(),
            c.chance(1, 4)
                ? null
                : CuePlacement(
                    vertical: c.pick([null, SubtitlePosition.top, SubtitlePosition.bottom, CustomSubtitlePosition(c.chance(1, 20) ? 1.4 : c.unit())]),
                    x: c.chance(1, 2) ? (c.chance(1, 20) ? 0.99 : 0.05 + c.unit() * 0.9) : null,
                    align: c.chance(1, 3) ? c.pick(TextAlignH.values) : null,
                  ));
      case 11:
        return SetCueWords(cue.id, _words(c, cue));
      case 12:
        return SetSubtitleKaraoke(
            laneId,
            KaraokeSettings(
                mode: c.pick(KaraokeMode.values),
                highlight: c.chance(1, 10) ? const CueStyleOverride(sizeScale: 7) : CueStyleOverride(color: c.pick(const [0xFFFFD400, 0xFF00FFFF]))));
      case 13:
        return SetSubtitleDirection(laneId, c.pick(SubtitleDirection.values));
      case 14:
        return SetSpeakerDisplay(laneId, c.pick(SpeakerDisplay.values));
      case 15:
        return SetEmotionStyles(laneId, c.flip());
      case 16:
        return ApplySubtitlePreset(
          laneId,
          style: SubtitleStyle(
              fontSizePt: 20 + c.below(60).toDouble(),
              letterSpacing: c.chance(1, 15) ? 500 : c.below(10).toDouble(),
              lineHeight: 1 + c.below(5) / 10),
          karaoke: KaraokeSettings(mode: c.pick(KaraokeMode.values)),
          position: c.pick([SubtitlePosition.bottom, SubtitlePosition.top, const CustomSubtitlePosition(0.62)]),
          speakerDisplay: c.pick(SpeakerDisplay.values),
          emotionStyles: c.flip(),
          presetRef: SubtitlePresetRef(id: c.chance(1, 15) ? 'bad id' : c.pick(const ['builtin.karaoke', 'user.1']), builtIn: c.flip(), revision: 1 + c.below(3)),
        );
      case 17:
        return DeleteCues({cue.id});
      default:
        return AddCue(rate.timeOfFrame(c.below(600)), c.pick(_snippets).trim().isEmpty ? 'Hi' : c.pick(_snippets), track: c.flip() ? laneId : null);
    }
  }
}

void main() {
  final first = _env('FUZZ_FIRST', 0);
  final count = _env('FUZZ_SEEDS', 200);
  final steps = _env('FUZZ_STEPS', 500);

  test('rich cue fuzz-lite: $count seeds × $steps steps', () {
    final applied = <String, int>{};
    final failures = <_Failure>[];
    for (var seed = first; seed < first + count; seed++) {
      final f = _RichFuzz(seed, steps);
      final failure = f.run();
      if (failure != null) failures.add(failure);
      f.applied.forEach((k, v) => applied[k] = (applied[k] ?? 0) + v);
      if (failures.length >= 5) break;
    }
    expect(failures, isEmpty, reason: failures.join('\n'));
    if (count >= 25) {
      expect([for (final n in richCommandNames) if ((applied[n] ?? 0) == 0) n], isEmpty, reason: 'commands never applied');
    }
    // ignore: avoid_print
    print('rich cue fuzz-lite: $count seeds passed; applied ${applied.entries.map((e) => '${e.key} ${e.value}').join(', ')}');
  }, timeout: const Timeout(Duration(minutes: 15)));
}
