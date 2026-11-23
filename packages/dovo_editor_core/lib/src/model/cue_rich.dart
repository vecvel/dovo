// OWNER: AIS-02
//
// Rich cue model (AI_STUDIO_PLAN D-52, D-58, D-59, D-62, D-68, D-69): plain cue text plus style
// span runs over grapheme ranges, a cue-level style override and placement, word timings, emotion
// and speaker. `SubtitleCue` (items.dart) and `SubtitleTrackData` (subtitle.dart) hold these values;
// invariants I10/I11 (validate/) keep them consistent with the cue text and duration.
//
// Ranges count extended grapheme clusters (`package:characters`), end exclusive, so they do not
// depend on UTF-16 storage and match what users select and what karaoke reveals. A change in
// segmentation rules can only shorten a range when `repair()` clamps it, never corrupt text.
//
// Constructors do not check their arguments: decoded data may be invalid, and the validator
// reports it (I10/I11) so `repair()` can clamp or drop it.

import 'package:meta/meta.dart';

import '../ids/ids.dart';
import '../time/time.dart';
import 'subtitle.dart';
import 'text_style.dart';

const Object _keep = Object();

// ---------------------------------------------------------------------------------------------
// Opt<T>.
// ---------------------------------------------------------------------------------------------

/// A tri-state style field: inherit the lower layer's value, switch the feature off, or use a
/// value (D-52: highlight, outline and shadow of a [CueStyleOverride]).
@immutable
final class Opt<T extends Object> {
  /// Inherit the value of the layer below (the default).
  const Opt.inherit()
      : _state = 0,
        _value = null;

  /// Switch the feature off at this layer.
  const Opt.off()
      : _state = 1,
        _value = null;

  /// Use [value] at this layer.
  const Opt.value(T value)
      : _state = 2,
        _value = value;

  final int _state;
  final T? _value;

  /// Whether this layer inherits.
  bool get isInherit => _state == 0;

  /// Whether this layer switches the feature off.
  bool get isOff => _state == 1;

  /// Whether this layer sets a value.
  bool get hasValue => _state == 2;

  /// The value, or null when inheriting or off.
  T? get valueOrNull => _value;

  /// The value; throws when there is none.
  T get value {
    final v = _value;
    if (v == null) throw StateError('Opt has no value');
    return v;
  }

  /// [other] when it does not inherit, else this (the later layer wins).
  Opt<T> overriddenBy(Opt<T> other) => other.isInherit ? this : other;

  @override
  bool operator ==(Object other) => other is Opt<T> && other._state == _state && other._value == _value;

  @override
  int get hashCode => Object.hash(_state, _value);

  @override
  String toString() => switch (_state) { 0 => 'inherit', 1 => 'off', _ => 'value($_value)' };
}

// ---------------------------------------------------------------------------------------------
// Ranges, spans and overrides.
// ---------------------------------------------------------------------------------------------

/// `[start, end)` in extended grapheme clusters of a cue's plain text.
@immutable
final class GraphemeRange implements Comparable<GraphemeRange> {
  /// Creates a range.
  const GraphemeRange(this.start, this.end);

  /// First grapheme (inclusive).
  final int start;

  /// End (exclusive).
  final int end;

  /// `end - start`.
  int get length => end - start;

  /// Whether the range holds no grapheme.
  bool get isEmpty => end <= start;

  /// Whether grapheme [k] lies in the range.
  bool contains(int k) => k >= start && k < end;

  /// Whether the ranges share at least one grapheme.
  bool overlaps(GraphemeRange other) => start < other.end && other.start < end;

  /// The range moved by [delta] graphemes.
  GraphemeRange shift(int delta) => delta == 0 ? this : GraphemeRange(start + delta, end + delta);

  /// A copy with the given fields replaced.
  GraphemeRange copyWith({int? start, int? end}) => GraphemeRange(start ?? this.start, end ?? this.end);

  /// Orders by start, then end.
  @override
  int compareTo(GraphemeRange other) => start != other.start ? start.compareTo(other.start) : end.compareTo(other.end);

  @override
  bool operator ==(Object other) => other is GraphemeRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '[$start, $end)';
}

/// Smallest and largest [CueStyleOverride.sizeScale] (× the track size).
const double minCueSizeScale = 0.5, maxCueSizeScale = 3;

/// A style patch over the track style. Every field is optional: null (or [Opt.inherit]) inherits
/// the layer below (D-52 layer table, resolved by `effectiveCueStyle`, AIS-12).
@immutable
final class CueStyleOverride {
  /// Creates an override; the default overrides nothing.
  const CueStyleOverride({
    this.fontFamily,
    this.sizeScale,
    this.bold,
    this.italic,
    this.underline,
    this.strike,
    this.color,
    this.highlight = const Opt.inherit(),
    this.outline = const Opt.inherit(),
    this.shadow = const Opt.inherit(),
  });

  /// The empty override.
  static const CueStyleOverride none = CueStyleOverride();

  /// Content-font id (D-30, D-60).
  final String? fontFamily;

  /// Size multiplier of the track size, [minCueSizeScale, maxCueSizeScale].
  final double? sizeScale;

  /// Bold.
  final bool? bold;

  /// Italic.
  final bool? italic;

  /// Underline.
  final bool? underline;

  /// Strike-through.
  final bool? strike;

  /// ARGB text colour.
  final int? color;

  /// ARGB glyph background (highlighter pen).
  final Opt<int> highlight;

  /// Outline.
  final Opt<StrokeStyle> outline;

  /// Shadow.
  final Opt<ShadowStyle> shadow;

  /// Whether every field inherits.
  bool get isEmpty =>
      fontFamily == null &&
      sizeScale == null &&
      bold == null &&
      italic == null &&
      underline == null &&
      strike == null &&
      color == null &&
      highlight.isInherit &&
      outline.isInherit &&
      shadow.isInherit;

  /// Whether some field is set.
  bool get isNotEmpty => !isEmpty;

  /// This override with [other]'s set fields on top (the later layer wins per field).
  CueStyleOverride merge(CueStyleOverride other) {
    if (other.isEmpty) return this;
    if (isEmpty) return other;
    return CueStyleOverride(
      fontFamily: other.fontFamily ?? fontFamily,
      sizeScale: other.sizeScale ?? sizeScale,
      bold: other.bold ?? bold,
      italic: other.italic ?? italic,
      underline: other.underline ?? underline,
      strike: other.strike ?? strike,
      color: other.color ?? color,
      highlight: highlight.overriddenBy(other.highlight),
      outline: outline.overriddenBy(other.outline),
      shadow: shadow.overriddenBy(other.shadow),
    );
  }

  /// A copy with the given fields replaced; pass null to inherit a nullable field again.
  CueStyleOverride copyWith({
    Object? fontFamily = _keep,
    Object? sizeScale = _keep,
    Object? bold = _keep,
    Object? italic = _keep,
    Object? underline = _keep,
    Object? strike = _keep,
    Object? color = _keep,
    Opt<int>? highlight,
    Opt<StrokeStyle>? outline,
    Opt<ShadowStyle>? shadow,
  }) =>
      CueStyleOverride(
        fontFamily: identical(fontFamily, _keep) ? this.fontFamily : fontFamily as String?,
        sizeScale: identical(sizeScale, _keep) ? this.sizeScale : sizeScale as double?,
        bold: identical(bold, _keep) ? this.bold : bold as bool?,
        italic: identical(italic, _keep) ? this.italic : italic as bool?,
        underline: identical(underline, _keep) ? this.underline : underline as bool?,
        strike: identical(strike, _keep) ? this.strike : strike as bool?,
        color: identical(color, _keep) ? this.color : color as int?,
        highlight: highlight ?? this.highlight,
        outline: outline ?? this.outline,
        shadow: shadow ?? this.shadow,
      );

  @override
  bool operator ==(Object other) =>
      other is CueStyleOverride &&
      other.fontFamily == fontFamily &&
      other.sizeScale == sizeScale &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.strike == strike &&
      other.color == color &&
      other.highlight == highlight &&
      other.outline == outline &&
      other.shadow == shadow;

  @override
  int get hashCode =>
      Object.hash(fontFamily, sizeScale, bold, italic, underline, strike, color, highlight, outline, shadow);
}

/// A style override over a grapheme range of a cue. A cue's spans are sorted, non-overlapping,
/// non-empty, have non-empty styles and adjacent spans differ in style (normalized, I10).
@immutable
final class CueSpan {
  /// Creates a span.
  const CueSpan(this.range, this.style);

  /// Graphemes styled.
  final GraphemeRange range;

  /// Style patch.
  final CueStyleOverride style;

  /// A copy with the given fields replaced.
  CueSpan copyWith({GraphemeRange? range, CueStyleOverride? style}) => CueSpan(range ?? this.range, style ?? this.style);

  @override
  bool operator ==(Object other) => other is CueSpan && other.range == range && other.style == style;

  @override
  int get hashCode => Object.hash(range, style);

  @override
  String toString() => 'CueSpan($range)';
}

// ---------------------------------------------------------------------------------------------
// Placement.
// ---------------------------------------------------------------------------------------------

/// Smallest and largest [CuePlacement.x].
const double minCuePlacementX = 0.05, maxCuePlacementX = 0.95;

/// Per-cue placement over the track's position and alignment. Null fields inherit.
@immutable
final class CuePlacement {
  /// Creates a placement; the default overrides nothing.
  const CuePlacement({this.vertical, this.x, this.align});

  /// Vertical placement (top, bottom or custom y; "Middle" is custom 0.5).
  final SubtitlePosition? vertical;

  /// Horizontal centre of the cue block as a fraction of the canvas width,
  /// [minCuePlacementX, maxCuePlacementX].
  final double? x;

  /// Line alignment.
  final TextAlignH? align;

  /// Whether every field inherits.
  bool get isEmpty => vertical == null && x == null && align == null;

  /// A copy with the given fields replaced; pass null to inherit again.
  CuePlacement copyWith({Object? vertical = _keep, Object? x = _keep, Object? align = _keep}) => CuePlacement(
        vertical: identical(vertical, _keep) ? this.vertical : vertical as SubtitlePosition?,
        x: identical(x, _keep) ? this.x : x as double?,
        align: identical(align, _keep) ? this.align : align as TextAlignH?,
      );

  @override
  bool operator ==(Object other) =>
      other is CuePlacement && other.vertical == vertical && other.x == x && other.align == align;

  @override
  int get hashCode => Object.hash(vertical, x, align);
}

// ---------------------------------------------------------------------------------------------
// Words, emotion, speakers.
// ---------------------------------------------------------------------------------------------

/// A word's graphemes and time (D-69): µs relative to the cue start, not on the frame grid.
/// A cue's words are sorted, non-overlapping in graphemes and time, `0 ≤ start < end ≤ duration`.
@immutable
final class CueWord {
  /// Creates a word.
  const CueWord(this.range, this.start, this.end, {this.estimated = false});

  /// Graphemes of the word in the cue text.
  final GraphemeRange range;

  /// Start relative to the cue start.
  final TimeUs start;

  /// End relative to the cue start.
  final TimeUs end;

  /// True when the time was estimated (proportional or interpolated) rather than recognised.
  final bool estimated;

  /// `end - start`.
  TimeUs get duration => end - start;

  /// A copy with the given fields replaced.
  CueWord copyWith({GraphemeRange? range, TimeUs? start, TimeUs? end, bool? estimated}) =>
      CueWord(range ?? this.range, start ?? this.start, end ?? this.end, estimated: estimated ?? this.estimated);

  @override
  bool operator ==(Object other) =>
      other is CueWord && other.range == range && other.start == start && other.end == end && other.estimated == estimated;

  @override
  int get hashCode => Object.hash(range, start, end, estimated);

  @override
  String toString() => 'CueWord($range $start..$end${estimated ? ' est' : ''})';
}

/// The emotion labels of D-58 (owner-confirmed set).
enum EmotionLabel {
  /// No emotion (no emoji, no style).
  neutral,

  /// Joy.
  joy,

  /// Excitement.
  excitement,

  /// Affection.
  affection,

  /// Sadness.
  sadness,

  /// Anger.
  anger,

  /// Fear.
  fear,

  /// Surprise.
  surprise,

  /// Disgust.
  disgust,

  /// Sarcasm.
  sarcasm,
}

/// Where an emotion label came from.
enum EmotionSource {
  /// Inferred from the cue text.
  text,

  /// Inferred from the voice.
  voice,

  /// Chosen by the user.
  manual,
}

/// Smallest and largest [CueEmotion.intensity].
const int minEmotionIntensity = 1, maxEmotionIntensity = 3;

/// A cue's emotion (D-58).
@immutable
final class CueEmotion {
  /// Creates an emotion.
  const CueEmotion({required this.label, this.intensity = 1, this.confidence = 1, this.source = EmotionSource.manual});

  /// Label.
  final EmotionLabel label;

  /// 1..3.
  final int intensity;

  /// [0, 1]; below 0.5 the label counts as neutral for emoji and style (D-58).
  final double confidence;

  /// Source.
  final EmotionSource source;

  /// The label that drives emoji and style: [label], or neutral below confidence 0.5.
  EmotionLabel get effectiveLabel => confidence < 0.5 ? EmotionLabel.neutral : label;

  /// A copy with the given fields replaced.
  CueEmotion copyWith({EmotionLabel? label, int? intensity, double? confidence, EmotionSource? source}) => CueEmotion(
        label: label ?? this.label,
        intensity: intensity ?? this.intensity,
        confidence: confidence ?? this.confidence,
        source: source ?? this.source,
      );

  @override
  bool operator ==(Object other) =>
      other is CueEmotion &&
      other.label == label &&
      other.intensity == intensity &&
      other.confidence == confidence &&
      other.source == source;

  @override
  int get hashCode => Object.hash(label, intensity, confidence, source);
}

/// Prefix of [SpeakerId]s.
const String speakerIdPrefix = 'sp_';

/// Most speakers per subtitle track (I11).
const int maxSpeakersPerTrack = 32;

/// Id of a speaker of a subtitle track (`sp_…`, D-59).
extension type const SpeakerId(String value) implements String {}

/// Mints speaker ids from an [IdGenerator]: `sp_` plus the generator's 12 base62 characters.
/// `IdKind` has no speaker kind, so the characters of an item id are reused.
extension SpeakerIdGenerator on IdGenerator {
  /// A new [SpeakerId].
  SpeakerId speakerId() => SpeakerId('$speakerIdPrefix${next(IdKind.item).substring(IdKind.item.prefix.length)}');
}

/// A speaker of a subtitle track (D-59).
@immutable
final class Speaker {
  /// Creates a speaker.
  const Speaker({required this.id, required this.name, this.colorIndex = 0});

  /// Id, unique on the track.
  final SpeakerId id;

  /// Display name ("Speaker 1" or a name spoken in the captions).
  final String name;

  /// Index into the speaker colour palette (≥ 0; the UI wraps it).
  final int colorIndex;

  /// A copy with the given fields replaced.
  Speaker copyWith({String? name, int? colorIndex}) =>
      Speaker(id: id, name: name ?? this.name, colorIndex: colorIndex ?? this.colorIndex);

  @override
  bool operator ==(Object other) =>
      other is Speaker && other.id == id && other.name == name && other.colorIndex == colorIndex;

  @override
  int get hashCode => Object.hash(id, name, colorIndex);
}

// ---------------------------------------------------------------------------------------------
// Track additions.
// ---------------------------------------------------------------------------------------------

/// Karaoke reveal mode (D-68).
enum KaraokeMode {
  /// No karaoke.
  off,

  /// Each word lights up whole at its start.
  progressive,

  /// The highlight fills each word across its duration.
  fill,
}

/// Karaoke settings of a subtitle track (D-68).
@immutable
final class KaraokeSettings {
  /// Creates settings; the default is off with a yellow highlight.
  const KaraokeSettings({this.mode = KaraokeMode.off, this.highlight = defaultHighlight});

  /// Karaoke off.
  static const KaraokeSettings off = KaraokeSettings();

  /// The default highlight: yellow text.
  static const CueStyleOverride defaultHighlight = CueStyleOverride(color: 0xFFFFD400);

  /// Mode.
  final KaraokeMode mode;

  /// Highlight style. Rendering uses only its colour, glyph background and outline colour, so the
  /// highlight layout has the base layout's metrics (D-68).
  final CueStyleOverride highlight;

  /// Whether karaoke is on.
  bool get isOn => mode != KaraokeMode.off;

  /// A copy with the given fields replaced.
  KaraokeSettings copyWith({KaraokeMode? mode, CueStyleOverride? highlight}) =>
      KaraokeSettings(mode: mode ?? this.mode, highlight: highlight ?? this.highlight);

  @override
  bool operator ==(Object other) => other is KaraokeSettings && other.mode == mode && other.highlight == highlight;

  @override
  int get hashCode => Object.hash(mode, highlight);
}

/// Text direction of a subtitle track (D-56).
enum SubtitleDirection {
  /// From the first strong character of each cue.
  auto,

  /// Left to right.
  ltr,

  /// Right to left.
  rtl,
}

/// How speakers are shown (D-59).
enum SpeakerDisplay {
  /// Not shown.
  none,

  /// "ANNA: " prefix.
  prefix,

  /// Speaker colour.
  color,

  /// Prefix and colour.
  prefixAndColor;

  /// Whether a name prefix is shown.
  bool get showsPrefix => this == prefix || this == prefixAndColor;

  /// Whether the speaker colour is applied.
  bool get showsColor => this == color || this == prefixAndColor;
}

/// Most characters of a [SubtitlePresetRef.id].
const int maxPresetIdLength = 64;

/// The preset whose values were copied into a track (D-62). Projects never depend on the preset
/// file; the reference only lets the UI show "Modified".
@immutable
final class SubtitlePresetRef {
  /// Creates a reference.
  const SubtitlePresetRef({required this.id, this.builtIn = false, this.revision = 1});

  /// Preset id: 1–[maxPresetIdLength] characters from `[A-Za-z0-9_.:-]`.
  final String id;

  /// Whether the preset is one of the built-ins (D-62).
  final bool builtIn;

  /// Preset revision when applied (≥ 0).
  final int revision;

  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_.:\-]+$');

  /// Whether the reference is well-formed (I11).
  bool get isWellFormed =>
      id.isNotEmpty && id.length <= maxPresetIdLength && _idPattern.hasMatch(id) && revision >= 0;

  /// A copy with the given fields replaced.
  SubtitlePresetRef copyWith({String? id, bool? builtIn, int? revision}) =>
      SubtitlePresetRef(id: id ?? this.id, builtIn: builtIn ?? this.builtIn, revision: revision ?? this.revision);

  @override
  bool operator ==(Object other) =>
      other is SubtitlePresetRef && other.id == id && other.builtIn == builtIn && other.revision == revision;

  @override
  int get hashCode => Object.hash(id, builtIn, revision);
}

// ---------------------------------------------------------------------------------------------
// Provenance additions.
// ---------------------------------------------------------------------------------------------

/// Most [AiEditRecord]s kept in a track's provenance.
const int maxAiEditRecords = 50;

/// How a translated track was made (D-57).
@immutable
final class TranslationProvenance {
  /// Creates translation provenance.
  const TranslationProvenance({
    required this.sourceTrack,
    this.sourceLanguage,
    required this.targetLanguage,
    required this.provider,
    required this.model,
    required this.contract,
  });

  /// The track translated. It may since have been deleted: kept as history, never dereferenced.
  final TrackId sourceTrack;

  /// BCP-47 language of the source, if known.
  final String? sourceLanguage;

  /// BCP-47 language of the translation.
  final String targetLanguage;

  /// AI provider id.
  final String provider;

  /// Model id.
  final String model;

  /// Prompt contract id (D-51).
  final String contract;

  /// A copy with the given fields replaced; pass `sourceLanguage: null` to clear it.
  TranslationProvenance copyWith({
    TrackId? sourceTrack,
    Object? sourceLanguage = _keep,
    String? targetLanguage,
    String? provider,
    String? model,
    String? contract,
  }) =>
      TranslationProvenance(
        sourceTrack: sourceTrack ?? this.sourceTrack,
        sourceLanguage: identical(sourceLanguage, _keep) ? this.sourceLanguage : sourceLanguage as String?,
        targetLanguage: targetLanguage ?? this.targetLanguage,
        provider: provider ?? this.provider,
        model: model ?? this.model,
        contract: contract ?? this.contract,
      );

  @override
  bool operator ==(Object other) =>
      other is TranslationProvenance &&
      other.sourceTrack == sourceTrack &&
      other.sourceLanguage == sourceLanguage &&
      other.targetLanguage == targetLanguage &&
      other.provider == provider &&
      other.model == model &&
      other.contract == contract;

  @override
  int get hashCode => Object.hash(sourceTrack, sourceLanguage, targetLanguage, provider, model, contract);
}

/// One accepted group of AI suggestions on a track (D-64).
@immutable
final class AiEditRecord {
  /// Creates a record.
  const AiEditRecord({
    required this.action,
    required this.provider,
    required this.model,
    required this.contract,
    required this.at,
    this.accepted = 0,
    this.rejected = 0,
  });

  /// Action id (e.g. `cleanup`, `emotion`).
  final String action;

  /// AI provider id.
  final String provider;

  /// Model id.
  final String model;

  /// Prompt contract id (D-51).
  final String contract;

  /// When the edits were accepted (UTC).
  final DateTime at;

  /// Suggestions accepted.
  final int accepted;

  /// Suggestions rejected.
  final int rejected;

  /// A copy with the given fields replaced.
  AiEditRecord copyWith({
    String? action,
    String? provider,
    String? model,
    String? contract,
    DateTime? at,
    int? accepted,
    int? rejected,
  }) =>
      AiEditRecord(
        action: action ?? this.action,
        provider: provider ?? this.provider,
        model: model ?? this.model,
        contract: contract ?? this.contract,
        at: at ?? this.at,
        accepted: accepted ?? this.accepted,
        rejected: rejected ?? this.rejected,
      );

  @override
  bool operator ==(Object other) =>
      other is AiEditRecord &&
      other.action == action &&
      other.provider == provider &&
      other.model == model &&
      other.contract == contract &&
      other.at == at &&
      other.accepted == accepted &&
      other.rejected == rejected;

  @override
  int get hashCode => Object.hash(action, provider, model, contract, at, accepted, rejected);
}
