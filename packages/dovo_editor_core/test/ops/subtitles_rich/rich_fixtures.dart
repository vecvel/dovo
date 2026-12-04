// OWNER: AIS-05
//
// Fixtures of the rich cue command tests: a project with rich cues (spans, emoji marks, words, a
// cue-level override, a placement, an emotion and a speaker) on a manual lane, a generated lane
// and a locked lane, and a golden renderer that adds every rich field `describe` does not show.

import 'package:test/test.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../framework/ops_support.dart';

const TrackId r1 = TrackId('tr_r1');
const TrackId r2 = TrackId('tr_r2');
const TrackId rl = TrackId('tr_rl');

ItemId id(String s) => ItemId(s);
Set<ItemId> ids(List<String> s) => {for (final x in s) ItemId(x)};

const CueStyleOverride bold = CueStyleOverride(bold: true);
const CueStyleOverride italic = CueStyleOverride(italic: true);
const CueStyleOverride red = CueStyleOverride(color: 0xFFFF0000);

/// A word `[g0, g1)` from [t0] to [t1] µs.
CueWord word(int g0, int g1, int t0, int t1, {bool estimated = false}) =>
    CueWord(GraphemeRange(g0, g1), t0, t1, estimated: estimated);

/// A rich cue on frames `[k0, k0 + n)`.
SubtitleCue richCue(
  String id,
  int k0,
  int n,
  String text, {
  CueOrigin origin = CueOrigin.manual,
  List<CueSpan> spans = const [],
  List<GraphemeRange> marks = const [],
  List<CueWord> words = const [],
  CueStyleOverride? override,
  CuePlacement? placement,
  CueEmotion? emotion,
  SpeakerId? speaker,
}) =>
    SubtitleCue(
      id: ItemId(id),
      start: f(k0),
      duration: f(k0 + n) - f(k0),
      text: text,
      origin: origin,
      spans: spans,
      emojiMarks: marks,
      words: words,
      styleOverride: override,
      placement: placement,
      emotion: emotion,
      speaker: speaker,
    );

Track richLane(String id, List<TimelineItem> cues, {bool locked = false, SubtitleTrackData data = const SubtitleTrackData()}) =>
    Track(id: TrackId(id), kind: TrackKind.subtitle, locked: locked, subtitle: data, items: cues);

const Speaker anna = Speaker(id: SpeakerId('sp_anna'), name: 'Anna', colorIndex: 2);

/// Main lane; `tr_r1` (manual, speaker Anna):
/// * a [0,60) "Hello brave world", "brave" bold, three words;
/// * b [70,100) "Second line", "Second" italic, a red cue override, two words, speaker Anna;
/// * e [130,160) "Wave 👋 now", the emoji marked, placed in the middle, joyful;
/// * p [200,230) "Plain"; s [240,270) "Edge " (trailing space); o [300,301) "Tiny cue".
/// `tr_r2` (generated): g1 [0,60) "Generated words here" with words. `tr_rl` (locked): l1.
EditProject rich() => project([
      lane('tr_main', TrackKind.video, [vclip('v', 0, 400)], main: true),
      richLane('tr_r1', [
        richCue('a', 0, 60, 'Hello brave world',
            spans: const [CueSpan(GraphemeRange(6, 11), bold)],
            words: [word(0, 5, 0, 600000), word(6, 11, 700000, 1200000), word(12, 17, 1300000, 1900000)]),
        richCue('b', 70, 30, 'Second line',
            spans: const [CueSpan(GraphemeRange(0, 6), italic)],
            words: [word(0, 6, 0, 400000), word(7, 11, 450000, 900000)],
            override: red,
            speaker: anna.id),
        richCue('e', 130, 30, 'Wave 👋 now',
            marks: const [GraphemeRange(5, 6)],
            placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5)),
            emotion: const CueEmotion(label: EmotionLabel.joy, intensity: 2)),
        richCue('p', 200, 30, 'Plain'),
        richCue('s', 240, 30, 'Edge '),
        richCue('o', 300, 1, 'Tiny cue'),
      ], data: const SubtitleTrackData(speakers: [anna])),
      richLane('tr_r2', [
        richCue('g1', 0, 60, 'Generated words here',
            origin: CueOrigin.generated, words: [word(0, 9, 0, 800000), word(10, 15, 900000, 1400000), word(16, 20, 1500000, 1900000)]),
      ]),
      richLane('tr_rl', [
        richCue('l1', 0, 30, 'Locked', spans: const [CueSpan(GraphemeRange(0, 6), bold)]),
      ], locked: true),
    ]);

String _hex(int c) => '#${c.toRadixString(16).padLeft(8, '0').toUpperCase()}';

String _opt<T extends Object>(String name, Opt<T> o, String Function(T v) show) =>
    o.isInherit ? '' : (o.isOff ? ' $name=off' : ' $name=${show(o.value)}');

/// A compact style: only the fields that are set.
String styleOf(CueStyleOverride s) {
  final b = StringBuffer();
  if (s.fontFamily != null) b.write(' font=${s.fontFamily}');
  if (s.sizeScale != null) b.write(' size×${s.sizeScale}');
  if (s.bold != null) b.write(' bold=${s.bold}');
  if (s.italic != null) b.write(' italic=${s.italic}');
  if (s.underline != null) b.write(' underline=${s.underline}');
  if (s.strike != null) b.write(' strike=${s.strike}');
  if (s.color != null) b.write(' color=${_hex(s.color!)}');
  b.write(_opt('highlight', s.highlight, _hex));
  b.write(_opt('outline', s.outline, (o) => '${_hex(o.color)}/${o.widthPt}'));
  b.write(_opt('shadow', s.shadow, (o) => 'set'));
  final out = b.toString().trim();
  return out.isEmpty ? '{}' : '{$out}';
}

String _pos(SubtitlePosition p) => switch (p) {
      BottomSubtitlePosition() => 'bottom',
      TopSubtitlePosition() => 'top',
      CustomSubtitlePosition(:final yFraction) => 'y=$yFraction',
    };

String _quote(String s) => '"${s.replaceAll('\n', r'\n')}"';

String _name(String id, Map<String, String> names) =>
    id.length == 15 ? names.putIfAbsent(id, () => 'new${names.length + 1}') : id;

/// Subtitle lanes and cues with every rich field.
String richDetails(EditProject p) {
  final r = p.settings.frameRate;
  final names = <String, String>{};
  final b = StringBuffer();
  for (final t in p.tracks) {
    if (t.kind != TrackKind.subtitle) continue;
    final d = t.subtitle!;
    b.writeln('lane ${_name(t.id.value, names)}${t.locked ? ' locked' : ''} pos=${_pos(d.position)} '
        'size=${d.style.fontSizePt} spacing=${d.style.letterSpacing} lineHeight=${d.style.lineHeight} '
        'karaoke=${d.karaoke.mode.name}${d.karaoke.highlight == KaraokeSettings.defaultHighlight ? '' : styleOf(d.karaoke.highlight)} '
        'dir=${d.direction.name} speakers=${d.speakerDisplay.name}/${d.speakers.length} emotion=${d.emotionStyles}'
        '${d.presetRef == null ? '' : ' preset=${d.presetRef!.id}${d.presetRef!.builtIn ? ' built-in' : ''} r${d.presetRef!.revision}'}');
    for (final c in t.items.whereType<SubtitleCue>()) {
      b.writeln('  ${_name(c.id.value, names)} [${r.frameIndexOf(c.start)},${r.frameIndexOf(c.end)}) ${c.origin.name}'
          '${c.editedAfterGeneration ? ' edited' : ''} ${_quote(c.text)}');
      for (final s in c.spans) {
        b.writeln('    span ${s.range} ${styleOf(s.style)}');
      }
      for (final m in c.emojiMarks) {
        b.writeln('    mark $m');
      }
      for (final w in c.words) {
        b.writeln('    word ${w.range} ${w.start}..${w.end}${w.estimated ? ' est' : ''}');
      }
      if (c.styleOverride != null) b.writeln('    override ${styleOf(c.styleOverride!)}');
      final pl = c.placement;
      if (pl != null) {
        b.writeln('    placement${pl.vertical == null ? '' : ' ${_pos(pl.vertical!)}'}'
            '${pl.x == null ? '' : ' x=${pl.x}'}${pl.align == null ? '' : ' align=${pl.align!.name}'}');
      }
      if (c.emotion != null) b.writeln('    emotion ${c.emotion!.label.name} ${c.emotion!.intensity}');
      if (c.speaker != null) b.writeln('    speaker ${c.speaker}');
    }
  }
  return b.toString();
}

/// `runCase` plus the rich details of the result.
String runRichCase(String name, EditProject before, EditCommand command) {
  final block = runCase(name, before, command);
  final out = applyCommand(before, command, ctx());
  if (out.rejection != null || out.noop) return block;
  return '$block-- rich\n${richDetails(out.project)}';
}

typedef RichCase = (String, EditProject Function(), EditCommand);

/// Registers a golden test per case.
void richGoldenCases(GoldenFile golden, String prefix, List<RichCase> cases) {
  for (final (name, make, command) in cases) {
    test(name, () => golden.check('$prefix: $name', runRichCase('$prefix: $name', make(), command)));
  }
}

SubtitleCue cueIn(EditProject p, String id) => p.index.item(ItemId(id)) as SubtitleCue;

List<SubtitleCue> cuesOf(EditProject p, TrackId lane) =>
    p.tracks.firstWhere((t) => t.id == lane).items.whereType<SubtitleCue>().toList();
