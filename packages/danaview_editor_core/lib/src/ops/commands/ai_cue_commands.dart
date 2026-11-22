// OWNER: AIS-06
//
// AI batch commands (AI_STUDIO_PLAN D-55, D-57, D-59, D-64; AIS-06): accepted suggestions, derived
// (translated) tracks, speakers and emoji removal. Model output never reaches the project except
// through these commands, after the user accepts it in review (G-S3).
//
// * `ApplyCueEdits(track, edits, record)`: one history entry for a group of accepted cue edits
//   (text, spans, emoji marks, emotion, speaker, cue-level override). An edit whose cue changed
//   since it was suggested (`cueContentHash` ≠ `baseHash`) or was deleted is skipped with the
//   `staleSkipped` notice; the rest apply atomically. The group's `AiEditRecord` is appended to the
//   track's provenance (D-64, at most 50).
// * `AddDerivedSubtitleTrack(sourceTrack, cues, data, translation)`: a translated track directly
//   above its source (D-57): `CueOrigin.translated` cues, burn-in off, provenance with the
//   translation. The source is not touched (it may be locked).
// * `SetTrackSpeakers(track, speakers, merge)` and `AssignSpeaker(cues, speaker)` (D-59).
// * `RemoveEmojis(track, cues, onlyAiAdded)` (D-55): one entry; cues left empty are deleted
//   (I8), with notices counting the emoji removed and the cues deleted.
//
// Rules: each command is one history entry and validated as a whole; locked lanes refuse with
// `TrackLocked`, non-subtitle lanes with `IncompatibleTrack`; values outside their I10/I11 ranges
// are `InvalidValue(<field>)`, never repaired silently. Any content change of a generated cue sets
// `editedAfterGeneration` (as the AIS-05 commands do).
//
// Privacy (rule 30): `toString` shows ids and counts only, never cue text or speaker names.

part of '../edit_command.dart';

/// Stable notice codes of the AI cue commands (UX maps them to copy).
abstract final class AiCueNoticeCodes {
  /// Edits were skipped because their cue changed since the suggestion or was deleted
  /// ([EditNotice.items] the cue ids, [EditNotice.count] how many).
  static const String staleSkipped = 'staleSkipped';

  /// Emoji were removed ([EditNotice.count] emoji graphemes).
  static const String emojisRemoved = 'emojisRemoved';

  /// Cues left without text by emoji removal were deleted ([EditNotice.items], [EditNotice.count]).
  static const String emptyCuesDeleted = 'emptyCuesDeleted';
}

// -------------------------------------------------------------------------------------------
// Content hash (D-64)
// -------------------------------------------------------------------------------------------

/// A stable hash of what an AI suggestion is based on (D-64): the cue's text, spans, emoji marks,
/// cue-level override, words, emotion and speaker (not its timing or placement). Suggestions store
/// it as `baseHash`; a different current value means the cue changed since the suggestion.
///
/// 16 lowercase hex digits (FNV-1a 64 over a canonical form), equal across runs and app versions
/// for equal content, so it can be persisted in the suggestion sidecar.
String cueContentHash(SubtitleCue cue) {
  final b = StringBuffer()
    ..write('c1\u0001')
    ..write(cue.text)
    ..write('\u0001');
  for (final s in cue.spans) {
    b.write('s${s.range.start},${s.range.end}');
    _writeStyle(b, s.style);
  }
  b.write('\u0001');
  for (final m in cue.emojiMarks) {
    b.write('m${m.start},${m.end};');
  }
  b.write('\u0001');
  final o = cue.styleOverride;
  if (o != null) _writeStyle(b, o);
  b.write('\u0001');
  for (final w in cue.words) {
    b.write('w${w.range.start},${w.range.end},${w.start},${w.end},${w.estimated ? 1 : 0};');
  }
  b.write('\u0001');
  final e = cue.emotion;
  if (e != null) b.write('e${e.label.name},${e.intensity},${e.confidence},${e.source.name}');
  b.write('\u0001');
  final sp = cue.speaker;
  if (sp != null) b.write(sp);
  return _fnv1a64Hex(b.toString());
}

void _writeStyle(StringBuffer b, CueStyleOverride s) {
  String opt<T extends Object>(Opt<T> o, String Function(T v) show) =>
      o.isInherit ? '-' : (o.isOff ? 'off' : show(o.value));
  b
    ..write('{')
    ..write(s.fontFamily ?? '-')
    ..write('|${s.sizeScale ?? '-'}|${s.bold ?? '-'}|${s.italic ?? '-'}|${s.underline ?? '-'}|${s.strike ?? '-'}')
    ..write('|${s.color ?? '-'}|${opt(s.highlight, (v) => '$v')}')
    ..write('|${opt(s.outline, (v) => '${v.color},${v.widthPt}')}')
    ..write('|${opt(s.shadow, (v) => '${v.color},${v.opacity},${v.blurPt},${v.distancePt},${v.angleDeg}')}')
    ..write('}');
}

/// FNV-1a 64 of [s]'s UTF-16 code units (each fed low byte then high byte), as 16 hex digits.
/// Relies on 64-bit wrapping ints (the VM and AOT; the editor core does not run on the web).
String _fnv1a64Hex(String s) {
  var h = 0xcbf29ce484222325;
  const prime = 0x100000001b3;
  for (final u in s.codeUnits) {
    h = (h ^ (u & 0xFF)) * prime;
    h = (h ^ (u >> 8)) * prime;
  }
  String hex32(int v) => v.toRadixString(16).padLeft(8, '0');
  return '${hex32((h >> 32) & 0xFFFFFFFF)}${hex32(h & 0xFFFFFFFF)}';
}

// -------------------------------------------------------------------------------------------
// Shared checks
// -------------------------------------------------------------------------------------------

/// Refuses an emotion outside its I10 ranges (`InvalidValue('emotion')`).
void _checkEmotion(_Draft d, CueEmotion e) {
  if (e.intensity < minEmotionIntensity ||
      e.intensity > maxEmotionIntensity ||
      !(e.confidence >= 0 && e.confidence <= 1)) {
    d.reject(const InvalidValue('emotion'));
  }
}

/// Refuses a placement outside its I10 ranges (`InvalidValue('x')`, `InvalidValue('position')`).
void _checkPlacement(_Draft d, CuePlacement p) {
  final x = p.x;
  if (x != null && !(x >= minCuePlacementX && x <= maxCuePlacementX)) d.reject(const InvalidValue('x'));
  final v = p.vertical;
  if (v != null) _checkSubtitlePosition(d, v);
}

/// Refuses a cue-level override outside its ranges (`InvalidValue(<field>)`); null when empty.
CueStyleOverride? _checkedOverride(_Draft d, CueStyleOverride? o) {
  if (o == null || o.isEmpty) return null;
  final problem = _cueStyleProblem(o);
  if (problem != null) d.reject(InvalidValue(problem));
  return o;
}

/// [spans] checked against a text of [n] graphemes (ranges non-empty, inside the text, not
/// overlapping, styles valid and non-empty; else `InvalidValue('spans')`), normalized.
List<CueSpan> _checkedSpans(_Draft d, List<CueSpan> spans, int n) {
  if (spans.isEmpty) return const [];
  final sorted = [...spans]..sort((a, b) => a.range.compareTo(b.range));
  for (var i = 0; i < sorted.length; i++) {
    final r = sorted[i].range;
    final bad = r.isEmpty ||
        r.start < 0 ||
        r.end > n ||
        sorted[i].style.isEmpty ||
        _cueStyleProblem(sorted[i].style) != null ||
        (i > 0 && r.start < sorted[i - 1].range.end);
    if (bad) d.reject(const InvalidValue('spans'));
  }
  return normalizeCueSpans(sorted);
}

/// Emoji [marks] checked against [text] (ranges non-empty, inside the text, not overlapping,
/// covering emoji graphemes only; else `InvalidValue('marks')`), sorted.
List<GraphemeRange> _checkedMarks(_Draft d, List<GraphemeRange> marks, String text) {
  if (marks.isEmpty) return const [];
  final g = graphemes(text);
  final sorted = [...marks]..sort();
  for (var i = 0; i < sorted.length; i++) {
    final r = sorted[i];
    if (r.isEmpty || r.start < 0 || r.end > g.length || (i > 0 && r.start < sorted[i - 1].end)) {
      d.reject(const InvalidValue('marks'));
    }
    for (var k = r.start; k < r.end; k++) {
      if (!isEmojiGrapheme(g[k])) d.reject(const InvalidValue('marks'));
    }
  }
  return List.unmodifiable(sorted);
}

/// Refuses [speakers] that break I11, or with [names] have a blank name (`InvalidValue('speakers')`).
void _checkSpeakers(_Draft d, List<Speaker> speakers, {bool names = false}) {
  if (speakers.length > maxSpeakersPerTrack) d.reject(const InvalidValue('speakers'));
  final seen = <String>{};
  for (final s in speakers) {
    final ok = s.id.length > speakerIdPrefix.length &&
        s.id.startsWith(speakerIdPrefix) &&
        seen.add(s.id) &&
        s.colorIndex >= 0 &&
        (!names || s.name.trim().isNotEmpty);
    if (!ok) d.reject(const InvalidValue('speakers'));
  }
}

// -------------------------------------------------------------------------------------------
// ApplyCueEdits
// -------------------------------------------------------------------------------------------

/// One accepted AI edit of a cue (D-64). Only the fields given change: [text], [spans] and
/// [marks] when non-null; [emotion], [speaker] and [styleOverride] when not `Opt.inherit()`
/// (`Opt.off()` clears the field, `Opt.value(v)` sets it).
///
/// With [text] the cue's spans, emoji marks and words follow the edit (`remapForEdit`) unless
/// [spans] or [marks] give the new ones (over the new text).
@immutable
final class CueEdit {
  /// Creates an edit. The lists must not be mutated.
  CueEdit(
    this.cue, {
    required this.baseHash,
    this.text,
    List<CueSpan>? spans,
    List<GraphemeRange>? marks,
    this.emotion = const Opt.inherit(),
    this.speaker = const Opt.inherit(),
    this.styleOverride = const Opt.inherit(),
  })  : spans = spans == null ? null : List.unmodifiable(spans),
        marks = marks == null ? null : List.unmodifiable(marks);

  /// The cue.
  final ItemId cue;

  /// [cueContentHash] of the cue when the edit was suggested.
  final String baseHash;

  /// New text (`\n` line breaks), or null to keep it.
  final String? text;

  /// New style spans, or null to keep (or remap) them.
  final List<CueSpan>? spans;

  /// New AI emoji marks (D-55), or null to keep (or remap) them.
  final List<GraphemeRange>? marks;

  /// New emotion (D-58).
  final Opt<CueEmotion> emotion;

  /// New speaker (D-59); it must be on the track.
  final Opt<SpeakerId> speaker;

  /// New cue-level override (D-52); an empty one clears it.
  final Opt<CueStyleOverride> styleOverride;

  @override
  bool operator ==(Object other) =>
      other is CueEdit &&
      other.cue == cue &&
      other.baseHash == baseHash &&
      other.text == text &&
      _nullableListEq(other.spans, spans) &&
      _nullableListEq(other.marks, marks) &&
      other.emotion == emotion &&
      other.speaker == speaker &&
      other.styleOverride == styleOverride;

  @override
  int get hashCode => Object.hash(cue, baseHash, text, spans == null ? null : Object.hashAll(spans!),
      marks == null ? null : Object.hashAll(marks!), emotion, speaker, styleOverride);

  @override
  String toString() => 'CueEdit($cue${text == null ? '' : ', text'}${spans == null ? '' : ', spans'}'
      '${marks == null ? '' : ', marks'}${emotion.isInherit ? '' : ', emotion'}${speaker.isInherit ? '' : ', speaker'}'
      '${styleOverride.isInherit ? '' : ', override'})';
}

bool _nullableListEq<T>(List<T>? a, List<T>? b) =>
    a == null ? b == null : (b != null && const ListEquality<Object?>().equals(a, b));

/// Applies a group of accepted AI cue edits on one subtitle lane as one history entry (D-64).
///
/// Edits whose cue is no longer on [track] or whose [cueContentHash] differs from the edit's
/// `baseHash` are skipped with the `staleSkipped` notice; the others apply together. When at least
/// one cue changed and the lane has provenance, [record] is appended to it (at most 50 kept). A
/// lane without provenance (typed or imported captions) records nothing: a made-up provenance would
/// mark it as Auto captions.
///
/// Rejections: `ItemNotFound`, `TrackLocked`, `IncompatibleTrack`, `InvalidValue('edits')` (none,
/// or the same cue twice), `EmptyText`, `InvalidValue('spans' | 'marks' | 'emotion' | 'speaker' |
/// <style field>)`.
final class ApplyCueEdits extends EditCommand {
  /// Creates the command.
  ApplyCueEdits(this.track, List<CueEdit> edits, {this.record}) : edits = List.unmodifiable(edits);

  /// The lane.
  final TrackId track;

  /// The edits.
  final List<CueEdit> edits;

  /// The accepted group, for the lane's provenance.
  final AiEditRecord? record;

  @override
  String get label => edits.length == 1 ? 'Accept suggestion' : 'Accept suggestions';

  @override
  void _apply(_Draft d) {
    final lane = _subtitleLane(d, track);
    if (edits.isEmpty) d.reject(const InvalidValue('edits'));
    final seen = <ItemId>{};
    for (final e in edits) {
      if (!seen.add(e.cue)) d.reject(const InvalidValue('edits'));
    }
    final data = lane.subtitle ?? const SubtitleTrackData();
    final byId = <ItemId, SubtitleCue>{
      for (final i in lane.items)
        if (i is SubtitleCue) i.id: i,
    };
    final stale = <ItemId>{};
    final changed = <SubtitleCue>[];
    for (final e in edits) {
      final cur = byId[e.cue];
      if (cur == null || cueContentHash(cur) != e.baseHash) {
        stale.add(e.cue);
        continue;
      }
      final next = _edit(d, cur, e, data);
      if (next != cur) changed.add(_edited(next));
    }
    if (stale.isNotEmpty) d.notices.add(EditNotice(AiCueNoticeCodes.staleSkipped, items: stale, count: stale.length));
    if (changed.isEmpty) return;
    d.replaceItems(changed);
    final r = record;
    final prov = data.provenance;
    if (r != null && prov != null) {
      d.putTrack(d.track(lane.id).copyWith(subtitle: data.copyWith(provenance: prov.withAiEdit(r))));
    }
  }

  /// [cur] with [e] applied.
  static SubtitleCue _edit(_Draft d, SubtitleCue cur, CueEdit e, SubtitleTrackData data) {
    var next = cur;
    final t = e.text;
    if (t != null) {
      final clean = _lineBreaks(t);
      if (_blank(clean)) d.reject(const EmptyText());
      if (clean != cur.text) {
        next = next.copyWith(text: clean);
        if (_hasRuns(cur)) {
          final r = remapForEdit(cur.text, clean, cur.spans, cur.emojiMarks, cur.words, duration: cur.duration);
          next = next.copyWith(spans: r.spans, emojiMarks: r.emojiMarks, words: r.words);
        }
      }
    }
    final spans = e.spans;
    if (spans != null) next = next.copyWith(spans: _checkedSpans(d, spans, next.text.characters.length));
    final marks = e.marks;
    if (marks != null) next = next.copyWith(emojiMarks: _checkedMarks(d, marks, next.text));
    final emo = e.emotion;
    if (!emo.isInherit) {
      final v = emo.valueOrNull;
      if (v != null) _checkEmotion(d, v);
      next = next.copyWith(emotion: v);
    }
    final sp = e.speaker;
    if (!sp.isInherit) {
      final v = sp.valueOrNull;
      if (v != null && data.speakerById(v) == null) d.reject(const InvalidValue('speaker'));
      next = next.copyWith(speaker: v);
    }
    final ov = e.styleOverride;
    if (!ov.isInherit) next = next.copyWith(styleOverride: _checkedOverride(d, ov.valueOrNull));
    return next;
  }

  @override
  String toString() => 'ApplyCueEdits($track, ${edits.length} edits${record == null ? '' : ', ${record!.action}'})';
}

// -------------------------------------------------------------------------------------------
// AddDerivedSubtitleTrack
// -------------------------------------------------------------------------------------------

/// A cue of a derived (translated) track before it is inserted (D-57): a rich draft plus the
/// cue-level values carried over from the dominant source cue.
@immutable
final class DerivedCueDraft {
  /// Creates a draft. The lists must not be mutated.
  DerivedCueDraft(
    this.range,
    this.text, {
    List<CueWord> words = const [],
    List<CueSpan> spans = const [],
    this.styleOverride,
    this.placement,
    this.emotion,
    this.speaker,
  })  : words = List.unmodifiable(words),
        spans = List.unmodifiable(spans);

  /// Timeline range (put on the grid by the command).
  final TimeRange range;

  /// Text with `\n` between lines.
  final String text;

  /// Word timings relative to [range]'s start (estimated for translations).
  final List<CueWord> words;

  /// Style spans over [text]'s graphemes (translations drop partial spans, D-52).
  final List<CueSpan> spans;

  /// Cue-level override.
  final CueStyleOverride? styleOverride;

  /// Cue placement.
  final CuePlacement? placement;

  /// Emotion.
  final CueEmotion? emotion;

  /// Speaker; dropped when it is not on the new track.
  final SpeakerId? speaker;

  @override
  bool operator ==(Object other) =>
      other is DerivedCueDraft &&
      other.range == range &&
      other.text == text &&
      const ListEquality<CueWord>().equals(other.words, words) &&
      const ListEquality<CueSpan>().equals(other.spans, spans) &&
      other.styleOverride == styleOverride &&
      other.placement == placement &&
      other.emotion == emotion &&
      other.speaker == speaker;

  @override
  int get hashCode => Object.hash(
      range, text, Object.hashAll(words), Object.hashAll(spans), styleOverride, placement, emotion, speaker);

  @override
  String toString() => 'DerivedCueDraft($range, ${words.length} words, ${spans.length} spans)';
}

/// Creates a translated subtitle track from accepted drafts as one history entry (D-57,
/// label "Translated track").
///
/// The lane is named [name] and placed directly above [sourceTrack] in display order. Its data is
/// [data] (style, position, karaoke, direction, speaker display, emotion styles; speakers default
/// to the source's when [data] has none) with `language` = the target language, burn-in **off**
/// and a new provenance: the source's whisper fields when it has provenance, else neutral values
/// (`generator: 'translation'`), with [translation] and no AI edit records. Cues are put on the
/// grid (nearest frames, at least one frame, text trimmed, a cue starting before the previous one
/// ended starts at its end) with `CueOrigin.translated`; blank or squeezed-out drafts are dropped
/// (notice `cuesSkipped`). The source track is not changed and may be locked.
///
/// Rejections: `ItemNotFound` (source), `IncompatibleTrack` (source not a subtitle lane),
/// `InvalidValue('cues')` (none with text), `InvalidValue('translation')` (another source track),
/// the style and position ranges of `SetSubtitleStyle`/`SetSubtitlePosition`,
/// `InvalidValue('speakers' | 'emotion' | 'x' | 'position' | <style field>)`.
final class AddDerivedSubtitleTrack extends EditCommand {
  /// Creates the command.
  AddDerivedSubtitleTrack({
    required this.sourceTrack,
    required this.name,
    required List<DerivedCueDraft> cues,
    this.data = const SubtitleTrackData(),
    required this.translation,
    required this.at,
  }) : cues = List.unmodifiable(cues);

  /// The translated lane.
  final TrackId sourceTrack;

  /// Name of the new lane.
  final String name;

  /// The accepted drafts.
  final List<DerivedCueDraft> cues;

  /// Settings of the new lane (its language, burn-in and provenance are set by the command).
  final SubtitleTrackData data;

  /// How the track was made.
  final TranslationProvenance translation;

  /// When the translation was accepted (UTC).
  final DateTime at;

  @override
  String get label => 'Translated track';

  @override
  void _apply(_Draft d) {
    final source = d.track(sourceTrack);
    if (source.kind != TrackKind.subtitle) d.reject(IncompatibleTrack(sourceTrack));
    if (translation.sourceTrack != sourceTrack) d.reject(const InvalidValue('translation'));
    if (cues.isEmpty) d.reject(const InvalidValue('cues'));
    _checkSubtitleStyle(d, data.style);
    _checkSubtitlePosition(d, data.position);
    final srcData = source.subtitle ?? const SubtitleTrackData();
    final speakers = data.speakers.isEmpty ? srcData.speakers : data.speakers;
    _checkSpeakers(d, speakers);

    // Grid each draft on its own so its cue-level values stay with it, then fit them in order.
    var dropped = 0;
    final placed = <(int, _GridCue, DerivedCueDraft)>[];
    for (var i = 0; i < cues.length; i++) {
      final c = cues[i];
      final grid = _gridCues(d, [SubtitleCueDraft(c.range, c.text, words: c.words, spans: c.spans)], () => dropped++);
      if (grid.isNotEmpty) placed.add((i, grid.single, c));
    }
    placed.sort((a, b) {
      final k = a.$2.k0.compareTo(b.$2.k0);
      if (k != 0) return k;
      final e = a.$2.k1.compareTo(b.$2.k1);
      return e != 0 ? e : a.$1.compareTo(b.$1);
    });
    final created = <SubtitleCue>[];
    var prevEnd = 0;
    for (final (_, g, c) in placed) {
      final k0 = g.k0 < prevEnd ? prevEnd : g.k0;
      if (g.k1 - k0 < 1) {
        dropped++;
        continue;
      }
      final emo = c.emotion;
      if (emo != null) _checkEmotion(d, emo);
      final pl = c.placement == null || c.placement!.isEmpty ? null : c.placement;
      if (pl != null) _checkPlacement(d, pl);
      final cue = _newCue(d, k0, g.k1, g.text, origin: CueOrigin.translated, spans: g.spans, absoluteWords: g.words);
      created.add(cue.copyWith(
        styleOverride: _checkedOverride(d, c.styleOverride),
        placement: pl,
        emotion: emo,
        speaker: c.speaker,
      ));
      prevEnd = g.k1;
    }
    if (created.isEmpty) d.reject(const InvalidValue('cues'));

    final laneData = data.copyWith(
      language: translation.targetLanguage,
      burnIn: false,
      speakers: speakers,
      provenance: _provenance(srcData.provenance),
    );
    final id = d.createTrack(TrackKind.subtitle, name: name, subtitle: laneData);
    // Directly above the source: the next index in canonical order (display order is reversed).
    final from = d.indexOfTrack(id);
    final to = d.indexOfTrack(sourceTrack) + 1;
    if (from != to) {
      final lane = d.tracks.removeAt(from);
      final at = to < from ? to : to - 1;
      d.tracks.insert(at, lane);
      // The lanes it passed moved up one z position: their composite order changed too.
      for (var i = at < from ? at : from; i <= (at < from ? from : at); i++) {
        d.changed.add(d.tracks[i].id);
      }
      d._invalidate();
    }
    d.addItems(id, created);
    if (dropped > 0) d.notices.add(EditNotice(SubtitleNoticeCodes.cuesSkipped, count: dropped));
    d.selection = SelectionHint(const {}, lane: id);
  }

  /// The new lane's provenance (D-57).
  CaptionProvenance _provenance(CaptionProvenance? src) {
    if (src != null) {
      return src.copyWith(
        language: translation.targetLanguage,
        languageDetected: false,
        languageConfidence: null,
        generatedAt: at.toUtc(),
        translation: translation,
        aiEdits: const [],
      );
    }
    return CaptionProvenance(
      generator: 'translation',
      engineVersion: '',
      modelId: translation.model,
      modelSha256: '',
      language: translation.targetLanguage,
      languageDetected: false,
      segmentation: const SegmentationSettings(),
      scope: CaptionScopeData(tracks: [sourceTrack]),
      generatedAt: at.toUtc(),
      translation: translation,
    );
  }

  @override
  String toString() => 'AddDerivedSubtitleTrack($sourceTrack → ${translation.targetLanguage}, ${cues.length} cues)';
}

// -------------------------------------------------------------------------------------------
// Speakers
// -------------------------------------------------------------------------------------------

/// The speaker id [SetTrackSpeakers] replaces with a freshly minted one (a new speaker added in the
/// speaker table). It is not a valid id itself.
const SpeakerId newSpeakerId = SpeakerId(speakerIdPrefix);

/// Replaces a subtitle lane's speaker table (D-59) as one history entry: rename and recolour
/// (same id, new values), add (a [newSpeakerId] entry gets a fresh `sp_` id), merge ([merge] maps
/// a speaker's cues to another speaker of the new table) and delete (cues of a speaker missing
/// from the new table lose their speaker).
///
/// Rejections: `ItemNotFound`, `TrackLocked`, `IncompatibleTrack`, `InvalidValue('speakers')`
/// (malformed or duplicate ids, a blank name, a negative colour, more than 32),
/// `InvalidValue('merge')` (a target not in the new table).
final class SetTrackSpeakers extends EditCommand {
  /// Creates the command.
  SetTrackSpeakers(this.track, List<Speaker> speakers, {Map<SpeakerId, SpeakerId> merge = const {}})
      : speakers = List.unmodifiable(speakers),
        merge = Map.unmodifiable(merge);

  /// The lane.
  final TrackId track;

  /// The new speaker table.
  final List<Speaker> speakers;

  /// Old speaker → speaker of [speakers] whose cues it joins.
  final Map<SpeakerId, SpeakerId> merge;

  @override
  String get label => 'Speakers';

  @override
  void _apply(_Draft d) {
    final lane = _subtitleLane(d, track);
    final table = [
      for (final s in speakers)
        if (s.id == newSpeakerId) Speaker(id: d.ids.speakerId(), name: s.name, colorIndex: s.colorIndex) else s,
    ];
    _checkSpeakers(d, table, names: true);
    final ids = {for (final s in table) s.id};
    for (final target in merge.values) {
      if (!ids.contains(target)) d.reject(const InvalidValue('merge'));
    }
    final data = lane.subtitle ?? const SubtitleTrackData();
    final next = data.copyWith(speakers: table);
    final cues = <SubtitleCue>[];
    for (final i in lane.items) {
      if (i is! SubtitleCue) continue;
      final sp = i.speaker;
      if (sp == null) continue;
      final mapped = merge[sp] ?? sp;
      final kept = ids.contains(mapped) ? mapped : null;
      if (kept != sp) cues.add(_edited(i.copyWith(speaker: kept)));
    }
    if (next == data && cues.isEmpty) return;
    d.putTrack(lane.copyWith(subtitle: next));
    if (cues.isNotEmpty) d.replaceItems(cues);
  }

  @override
  String toString() => 'SetTrackSpeakers($track, ${speakers.length} speakers, ${merge.length} merged)';
}

/// Sets (or with null clears) the speaker of cues (D-59) as one history entry. The speaker must be
/// on each cue's lane.
///
/// Rejections: `InvalidValue('cues')` (none), `ItemNotFound`, `UnsupportedForKind`,
/// `TrackLocked`, `InvalidValue('speaker')`.
final class AssignSpeaker extends EditCommand {
  /// Creates the command.
  AssignSpeaker(Set<ItemId> cues, this.speaker) : cues = Set.unmodifiable(cues);

  /// The cues.
  final Set<ItemId> cues;

  /// The speaker, or null to clear.
  final SpeakerId? speaker;

  @override
  String get label => speaker == null ? 'Clear speaker' : 'Assign speaker';

  @override
  void _apply(_Draft d) {
    if (cues.isEmpty) d.reject(const InvalidValue('cues'));
    final changed = <SubtitleCue>[];
    for (final id in cues) {
      final loc = _cueOf(d, id);
      final sp = speaker;
      if (sp != null && loc.track.subtitle?.speakerById(sp) == null) d.reject(const InvalidValue('speaker'));
      if (loc.cue.speaker != sp) changed.add(_edited(loc.cue.copyWith(speaker: sp)));
    }
    if (changed.isNotEmpty) d.replaceItems(changed);
  }

  @override
  String toString() => 'AssignSpeaker(${cues.length} cues, ${speaker ?? 'none'})';
}

// -------------------------------------------------------------------------------------------
// RemoveEmojis
// -------------------------------------------------------------------------------------------

/// Removes emoji from the cues of a subtitle lane (D-55) as one history entry: from [cues] (every
/// cue of the lane when null), only the AI-added ones (`emojiMarks`) when [onlyAiAdded], else every
/// emoji grapheme. The spacing left behind collapses (`stripEmojis`); spans and words follow. A cue
/// left without text is deleted (I8). Notices: `emojisRemoved` (count) and `emptyCuesDeleted`
/// (cue ids, count). Nothing to remove is a no-op.
///
/// Rejections: `ItemNotFound`, `TrackLocked`, `IncompatibleTrack`, `UnsupportedForKind`,
/// `InvalidValue('cues')` (a cue on another lane).
final class RemoveEmojis extends EditCommand {
  /// Creates the command.
  RemoveEmojis(this.track, {Set<ItemId>? cues, this.onlyAiAdded = false})
      : cues = cues == null ? null : Set.unmodifiable(cues);

  /// The lane.
  final TrackId track;

  /// The cues, or null for all of the lane's.
  final Set<ItemId>? cues;

  /// Whether only AI-added emoji are removed.
  final bool onlyAiAdded;

  @override
  String get label => 'Remove emojis';

  @override
  void _apply(_Draft d) {
    final lane = _subtitleLane(d, track);
    final only = cues;
    final targets = <SubtitleCue>[];
    if (only == null) {
      targets.addAll(lane.items.whereType<SubtitleCue>());
    } else {
      for (final id in only) {
        final loc = _cueOf(d, id);
        if (loc.track.id != lane.id) d.reject(const InvalidValue('cues'));
        targets.add(loc.cue);
      }
    }
    var removed = 0;
    final changed = <SubtitleCue>[];
    final emptied = <ItemId>{};
    for (final c in targets) {
      final count = _emojiCount(c);
      if (count == 0) continue;
      final part = stripEmojis(c.text, c.spans, c.emojiMarks,
          onlyAiMarked: onlyAiAdded, words: c.words, duration: c.duration);
      removed += count;
      if (_blank(part.text)) {
        emptied.add(c.id);
      } else {
        changed.add(_edited(c.withRichPart(part)));
      }
    }
    if (removed == 0) return;
    if (changed.isNotEmpty) d.replaceItems(changed);
    if (emptied.isNotEmpty) d.removeItems(emptied);
    d.notices.add(EditNotice(AiCueNoticeCodes.emojisRemoved, count: removed));
    if (emptied.isNotEmpty) {
      d.notices.add(EditNotice(AiCueNoticeCodes.emptyCuesDeleted, items: emptied, count: emptied.length));
    }
  }

  /// The emoji graphemes of [c] this command removes.
  int _emojiCount(SubtitleCue c) {
    final at = <int>{
      for (final r in c.emojiMarks)
        for (var g = r.start; g < r.end; g++) g,
    };
    if (!onlyAiAdded) {
      for (final r in emojiRangesOf(c.text)) {
        at.add(r.start);
      }
    }
    return at.length;
  }

  @override
  String toString() => 'RemoveEmojis($track, ${cues?.length ?? 'all'} cues${onlyAiAdded ? ', AI only' : ''})';
}
