// OWNER: AIS-05
//
// Rich cue commands (AI_STUDIO_PLAN D-52, D-56, D-58, D-59, D-62, D-68, D-69; AIS-05): styles
// over grapheme ranges and cue-level overrides, cue placement, word timings, and the 1.2.0
// subtitle track settings (karaoke, direction, speaker display, emotion styles, presets).
//
// * `ApplyCueStyle(cues, patch, range?)` merges a style patch over a grapheme range of each cue
//   (`applyStyle`, spans normalized) or, with no range, over the cue-level override. Coalesce key
//   `cuestyle:<cueId>` ([ApplyCueStyle.coalesceKey]) for live pickers.
// * `ClearCueStyle(cues, range?, fields?)` resets fields (all when null) to inherit.
// * `SetCuePlacement(cues, placement?)`, `SetCueWords(cue, words)`.
// * `SetSubtitleKaraoke`, `SetSubtitleDirection`, `SetSpeakerDisplay`, `SetEmotionStyles` and
//   `ApplySubtitlePreset` (every preset value plus `presetRef` in one history entry, D-62).
//
// Rules: a command over several cues is one history entry; every cue is checked before any
// changes (locked lanes refuse with `TrackLocked`, non-cues with `UnsupportedForKind`). A range
// is clamped to each cue's grapheme count; a cue it misses is left alone. Style, placement and
// word edits set `editedAfterGeneration` on generated cues. Values outside their I10/I11 ranges
// are `InvalidValue(<field>)`, never repaired silently.
//
// Privacy (rule 30): `toString` shows ids and counts only, never cue text.

part of '../edit_command.dart';

/// The cues [ids] (at least one), each checked: `InvalidValue('cues')` when empty, then
/// `ItemNotFound`, `UnsupportedForKind` or `TrackLocked` for the first bad one.
List<SubtitleCue> _cuesFor(_Draft d, Set<ItemId> ids) {
  if (ids.isEmpty) d.reject(const InvalidValue('cues'));
  return [for (final id in ids) _cueOf(d, id).cue];
}

/// Refuses an empty or negative [range] (`InvalidValue('range')`).
void _checkRange(_Draft d, GraphemeRange? range) {
  if (range != null && (range.start < 0 || range.isEmpty)) d.reject(const InvalidValue('range'));
}

/// [range] clamped to a cue of [n] graphemes, or null when nothing of it is left.
GraphemeRange? _clampTo(GraphemeRange range, int n) {
  final end = math.min(range.end, n);
  if (range.start >= end) return null;
  return end == range.end ? range : GraphemeRange(range.start, end);
}

/// Replaces the cues whose edit changed them (generated ones marked edited).
void _replaceCues(_Draft d, List<SubtitleCue> before, List<SubtitleCue> after) {
  final changed = <SubtitleCue>[
    for (var i = 0; i < before.length; i++)
      if (after[i] != before[i]) _edited(after[i]),
  ];
  if (changed.isNotEmpty) d.replaceItems(changed);
}

/// [o] or null when it overrides nothing (I10: never empty).
CueStyleOverride? _orNull(CueStyleOverride o) => o.isEmpty ? null : o;

// -------------------------------------------------------------------------------------------
// Cue styles
// -------------------------------------------------------------------------------------------

/// Merges [patch] (its set fields win) over grapheme [range] of every cue, or over each cue-level
/// override when [range] is null. The range is clamped to each cue; spans are split and merged as
/// needed (normalized, I10).
///
/// Rejections: `InvalidValue('cues')` (none), `InvalidValue('range')` (empty or negative),
/// `InvalidValue(<field>)` (`sizeScale` outside [0.5, 3], blank `fontFamily`, a colour that is not
/// 32-bit ARGB), `ItemNotFound`, `UnsupportedForKind`, `TrackLocked`.
final class ApplyCueStyle extends EditCommand {
  /// Creates the command.
  ApplyCueStyle(Set<ItemId> cues, this.patch, {this.range}) : cues = Set.unmodifiable(cues);

  /// The coalescing key for live style edits of [cue] (sliders, colour pickers): pass it to
  /// `EditSession.apply` (CORE-19).
  static String coalesceKey(ItemId cue) => 'cuestyle:$cue';

  /// The cues.
  final Set<ItemId> cues;

  /// The style patch.
  final CueStyleOverride patch;

  /// Graphemes to style, or null for the cue-level override.
  final GraphemeRange? range;

  @override
  String get label => 'Caption style';

  @override
  void _apply(_Draft d) {
    _checkRange(d, range);
    final problem = _cueStyleProblem(patch);
    if (problem != null) d.reject(InvalidValue(problem));
    final before = _cuesFor(d, cues);
    if (patch.isEmpty) return;
    final r = range;
    final after = <SubtitleCue>[
      for (final c in before)
        if (r == null)
          c.copyWith(styleOverride: _orNull((c.styleOverride ?? CueStyleOverride.none).merge(patch)))
        else
          switch (_clampTo(r, c.text.characters.length)) {
            null => c,
            final cr => c.copyWith(spans: applyStyle(c.spans, cr, patch)),
          },
    ];
    _replaceCues(d, before, after);
  }

  @override
  String toString() => 'ApplyCueStyle(${cues.length} cues, range: $range)';
}

/// Resets [fields] (every field when null) to inherit over grapheme [range] of every cue, or in
/// each cue-level override when [range] is null (an override left empty is removed).
///
/// Rejections: `InvalidValue('cues')`, `InvalidValue('range')`, `ItemNotFound`,
/// `UnsupportedForKind`, `TrackLocked`.
final class ClearCueStyle extends EditCommand {
  /// Creates the command.
  ClearCueStyle(Set<ItemId> cues, {this.range, Set<CueStyleField>? fields})
      : cues = Set.unmodifiable(cues),
        fields = fields == null ? null : Set.unmodifiable(fields);

  /// The cues.
  final Set<ItemId> cues;

  /// Graphemes to clear, or null for the cue-level override.
  final GraphemeRange? range;

  /// Fields to reset, or null for all.
  final Set<CueStyleField>? fields;

  @override
  String get label => 'Clear caption style';

  @override
  void _apply(_Draft d) {
    _checkRange(d, range);
    final before = _cuesFor(d, cues);
    final r = range;
    final f = fields;
    final after = <SubtitleCue>[
      for (final c in before)
        if (r == null)
          switch (c.styleOverride) {
            null => c,
            final o => c.copyWith(styleOverride: f == null ? null : _orNull(clearStyleFields(o, f))),
          }
        else
          switch (_clampTo(r, c.text.characters.length)) {
            null => c,
            final cr => c.spans.isEmpty ? c : c.copyWith(spans: clearStyle(c.spans, cr, fields: f)),
          },
    ];
    _replaceCues(d, before, after);
  }

  @override
  String toString() => 'ClearCueStyle(${cues.length} cues, range: $range, fields: ${fields?.length})';
}

// -------------------------------------------------------------------------------------------
// Placement and words
// -------------------------------------------------------------------------------------------

/// Sets the placement of every cue over its track's position and alignment (D-52); null or an
/// empty placement returns the cues to the track's.
///
/// Rejections: `InvalidValue('cues')`, `InvalidValue('x')` (outside [0.05, 0.95]),
/// `InvalidValue('position')` (a custom y outside [0, 1]), `ItemNotFound`, `UnsupportedForKind`,
/// `TrackLocked`.
final class SetCuePlacement extends EditCommand {
  /// Creates the command.
  SetCuePlacement(Set<ItemId> cues, this.placement) : cues = Set.unmodifiable(cues);

  /// The cues.
  final Set<ItemId> cues;

  /// The placement, or null for the track's.
  final CuePlacement? placement;

  @override
  String get label => 'Caption placement';

  @override
  void _apply(_Draft d) {
    final p = placement == null || placement!.isEmpty ? null : placement;
    if (p != null) {
      final x = p.x;
      if (x != null && !(x >= minCuePlacementX && x <= maxCuePlacementX)) d.reject(const InvalidValue('x'));
      final v = p.vertical;
      if (v != null) _checkSubtitlePosition(d, v);
    }
    final before = _cuesFor(d, cues);
    _replaceCues(d, before, [for (final c in before) c.copyWith(placement: p)]);
  }

  @override
  String toString() => 'SetCuePlacement(${cues.length} cues, ${placement == null ? 'track' : 'cue'})';
}

/// Sets a cue's word timings (D-69): sorted and non-overlapping by grapheme range and by time,
/// ranges non-empty within the text, times relative to the cue with `0 ≤ start < end ≤ duration`.
/// An empty list clears them.
///
/// Rejections: `InvalidValue('words')`, `ItemNotFound`, `UnsupportedForKind`, `TrackLocked`.
final class SetCueWords extends EditCommand {
  /// Creates the command.
  SetCueWords(this.cue, List<CueWord> words) : words = List.unmodifiable(words);

  /// The cue.
  final ItemId cue;

  /// The words.
  final List<CueWord> words;

  @override
  String get label => 'Word timings';

  @override
  void _apply(_Draft d) {
    final c = _cueOf(d, cue).cue;
    if (words.isNotEmpty) {
      final n = c.text.characters.length;
      for (var i = 0; i < words.length; i++) {
        final w = words[i];
        final ok = !w.range.isEmpty &&
            w.range.start >= 0 &&
            w.range.end <= n &&
            w.start >= 0 &&
            w.start < w.end &&
            w.end <= c.duration &&
            (i == 0 || (w.range.start >= words[i - 1].range.end && w.start >= words[i - 1].end));
        if (!ok) d.reject(const InvalidValue('words'));
      }
    }
    _replaceCues(d, [c], [c.copyWith(words: words)]);
  }

  @override
  String toString() => 'SetCueWords($cue, ${words.length} words)';
}

// -------------------------------------------------------------------------------------------
// Track settings
// -------------------------------------------------------------------------------------------

/// Refuses a karaoke highlight style outside its ranges (`InvalidValue('highlight')`).
void _checkKaraoke(_Draft d, KaraokeSettings k) {
  if (_cueStyleProblem(k.highlight) != null) d.reject(const InvalidValue('highlight'));
}

/// Sets a subtitle lane's karaoke mode and highlight (D-68).
///
/// Rejections: `InvalidValue('highlight')`, `ItemNotFound`, `TrackLocked`, `IncompatibleTrack`.
final class SetSubtitleKaraoke extends EditCommand {
  /// Creates the command.
  const SetSubtitleKaraoke(this.track, this.settings);

  /// The lane.
  final TrackId track;

  /// The settings.
  final KaraokeSettings settings;

  @override
  String get label => 'Karaoke';

  @override
  void _apply(_Draft d) {
    _checkKaraoke(d, settings);
    _editSubtitleData(d, track, (data) => data.copyWith(karaoke: settings));
  }

  @override
  String toString() => 'SetSubtitleKaraoke($track, ${settings.mode.name})';
}

/// Sets a subtitle lane's text direction (D-56).
final class SetSubtitleDirection extends EditCommand {
  /// Creates the command.
  const SetSubtitleDirection(this.track, this.direction);

  /// The lane.
  final TrackId track;

  /// The direction.
  final SubtitleDirection direction;

  @override
  String get label => 'Text direction';

  @override
  void _apply(_Draft d) => _editSubtitleData(d, track, (data) => data.copyWith(direction: direction));

  @override
  String toString() => 'SetSubtitleDirection($track, ${direction.name})';
}

/// Sets how a subtitle lane shows its speakers (D-59).
final class SetSpeakerDisplay extends EditCommand {
  /// Creates the command.
  const SetSpeakerDisplay(this.track, this.mode);

  /// The lane.
  final TrackId track;

  /// The display mode.
  final SpeakerDisplay mode;

  @override
  String get label => 'Speaker display';

  @override
  void _apply(_Draft d) => _editSubtitleData(d, track, (data) => data.copyWith(speakerDisplay: mode));

  @override
  String toString() => 'SetSpeakerDisplay($track, ${mode.name})';
}

/// Switches a subtitle lane's emotion styles on or off (D-58).
final class SetEmotionStyles extends EditCommand {
  /// Creates the command.
  const SetEmotionStyles(this.track, this.on);

  /// The lane.
  final TrackId track;

  /// Whether emotion labels style the cues.
  final bool on;

  @override
  String get label => on ? 'Emotion styles on' : 'Emotion styles off';

  @override
  void _apply(_Draft d) => _editSubtitleData(d, track, (data) => data.copyWith(emotionStyles: on));

  @override
  String toString() => 'SetEmotionStyles($track, $on)';
}

/// Applies a subtitle preset (D-62) as one history entry: copies its style, karaoke, position,
/// speaker display and emotion-styles values into the lane and records [presetRef], so the
/// project never depends on the presets file.
///
/// Rejections: the style ranges of `SetSubtitleStyle`, `InvalidValue('position')`,
/// `InvalidValue('highlight')`, `InvalidValue('presetRef')` (malformed id or revision),
/// `ItemNotFound`, `TrackLocked`, `IncompatibleTrack`.
final class ApplySubtitlePreset extends EditCommand {
  /// Creates the command.
  const ApplySubtitlePreset(
    this.track, {
    required this.style,
    required this.karaoke,
    required this.position,
    required this.speakerDisplay,
    required this.emotionStyles,
    required this.presetRef,
  });

  /// The lane.
  final TrackId track;

  /// The preset's style.
  final SubtitleStyle style;

  /// The preset's karaoke settings.
  final KaraokeSettings karaoke;

  /// The preset's position.
  final SubtitlePosition position;

  /// The preset's speaker display.
  final SpeakerDisplay speakerDisplay;

  /// The preset's emotion-styles switch.
  final bool emotionStyles;

  /// The preset applied.
  final SubtitlePresetRef presetRef;

  @override
  String get label => 'Apply caption preset';

  @override
  void _apply(_Draft d) {
    _checkSubtitleStyle(d, style);
    _checkSubtitlePosition(d, position);
    _checkKaraoke(d, karaoke);
    if (!presetRef.isWellFormed) d.reject(const InvalidValue('presetRef'));
    _editSubtitleData(
      d,
      track,
      (data) => data.copyWith(
        style: style,
        karaoke: karaoke,
        position: position,
        speakerDisplay: speakerDisplay,
        emotionStyles: emotionStyles,
        presetRef: presetRef,
      ),
    );
  }

  @override
  String toString() => 'ApplySubtitlePreset($track, ${presetRef.id})';
}
