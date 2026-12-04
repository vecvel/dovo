// OWNER: AIS-23
//
// Subtitle style presets (AI_STUDIO_PLAN D-62): the values a preset carries, the five versioned
// built-ins, user presets and their JSON form (the entries of `subtitle_presets.json`, written by
// `FilePresetStore`).
//
// Applying a preset copies its values into the track and records `presetRef {id, builtIn,
// revision}` (the `ApplySubtitlePreset` command, AIS-05, takes [SubtitlePresetValues] and
// [SubtitlePreset.ref]). Projects therefore never depend on the presets file. The track shows
// "Modified" when [SubtitlePresetValues.of] the track differs from the referenced preset's values.
//
// Built-in revisions: bump a built-in's `revision` whenever its values change, so tracks that
// applied an older revision keep their values and can show that a newer version exists.
//
// JSON (preset entries; every field written, colours `"#RRGGBBAA"`, enums by name):
//   {"id":"up_…","name":"…","rev":1,"updated":"2026-…Z",
//    "values":{"style":{…},"karaoke":{"mode":"off","highlight":{…}},"position":"bottom"|"top"|{"y":0.62},
//              "speakerDisplay":"none","emotionStyles":false}}
// Decoding is strict about shapes and clamps numbers into the model's ranges; an entry that does
// not decode is dropped by the store (never the whole file). Pure Dart.

import 'package:characters/characters.dart';
import 'package:meta/meta.dart';

import 'package:dovo_render/plan.dart';

import 'cue_rich.dart';
import 'subtitle.dart';
import 'text_style.dart';

/// Most user presets kept in `subtitle_presets.json` (D-62).
const int maxUserSubtitlePresets = 100;

/// Most characters (graphemes) of a preset name.
const int maxSubtitlePresetNameLength = 60;

/// The name trimmed, with control characters removed and inner whitespace collapsed; null when it
/// is empty or longer than [maxSubtitlePresetNameLength] graphemes.
String? normalizeSubtitlePresetName(String raw) {
  final cleaned = raw
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F-\u009F  ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (cleaned.isEmpty || cleaned.characters.length > maxSubtitlePresetNameLength) return null;
  return cleaned;
}

/// The track values a preset holds (D-62): style, karaoke, position, speaker display and emotion
/// styles.
@immutable
final class SubtitlePresetValues {
  /// Creates values; the defaults are a new track's.
  const SubtitlePresetValues({
    this.style = const SubtitleStyle(),
    this.karaoke = KaraokeSettings.off,
    this.position = SubtitlePosition.bottom,
    this.speakerDisplay = SpeakerDisplay.none,
    this.emotionStyles = false,
  });

  /// The values of [track].
  factory SubtitlePresetValues.of(SubtitleTrackData track) => SubtitlePresetValues(
        style: track.style,
        karaoke: track.karaoke,
        position: track.position,
        speakerDisplay: track.speakerDisplay,
        emotionStyles: track.emotionStyles,
      );

  /// Cue style.
  final SubtitleStyle style;

  /// Karaoke settings.
  final KaraokeSettings karaoke;

  /// Vertical placement.
  final SubtitlePosition position;

  /// How speakers are shown.
  final SpeakerDisplay speakerDisplay;

  /// Whether emotion labels style the cues.
  final bool emotionStyles;

  /// [track] with these values copied in and [presetRef] recorded (other fields unchanged).
  SubtitleTrackData applyTo(SubtitleTrackData track, {SubtitlePresetRef? presetRef}) => track.copyWith(
        style: style,
        karaoke: karaoke,
        position: position,
        speakerDisplay: speakerDisplay,
        emotionStyles: emotionStyles,
        presetRef: presetRef,
      );

  /// Whether [track] carries exactly these values (the "Modified" chip is its negation).
  bool matches(SubtitleTrackData track) => SubtitlePresetValues.of(track) == this;

  /// JSON form (see the file header).
  Map<String, Object?> toJson() => {
        'style': _styleJson(style),
        'karaoke': {'mode': karaoke.mode.name, 'highlight': _overrideJson(karaoke.highlight)},
        'position': switch (position) {
          TopSubtitlePosition() => 'top',
          CustomSubtitlePosition(:final yFraction) => {'y': yFraction},
          BottomSubtitlePosition() => 'bottom',
        },
        'speakerDisplay': speakerDisplay.name,
        'emotionStyles': emotionStyles,
      };

  /// Parses [toJson]'s output; null when it is malformed.
  static SubtitlePresetValues? tryFromJson(Object? json) {
    try {
      final j = _map(json);
      final k = _map(j['karaoke']);
      final pos = j['position'];
      final SubtitlePosition position;
      if (pos == 'bottom') {
        position = SubtitlePosition.bottom;
      } else if (pos == 'top') {
        position = SubtitlePosition.top;
      } else {
        position = CustomSubtitlePosition(_num(_map(pos)['y'], 0, 1));
      }
      return SubtitlePresetValues(
        style: _styleFrom(_map(j['style'])),
        karaoke: KaraokeSettings(mode: _enum(KaraokeMode.values, k['mode']), highlight: _overrideFrom(_map(k['highlight']))),
        position: position,
        speakerDisplay: _enum(SpeakerDisplay.values, j['speakerDisplay']),
        emotionStyles: _bool(j['emotionStyles']),
      );
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is SubtitlePresetValues &&
      other.style == style &&
      other.karaoke == karaoke &&
      other.position == position &&
      other.speakerDisplay == speakerDisplay &&
      other.emotionStyles == emotionStyles;

  @override
  int get hashCode => Object.hash(style, karaoke, position, speakerDisplay, emotionStyles);
}

/// A subtitle style preset: a built-in (in code) or a user preset (in `subtitle_presets.json`).
@immutable
final class SubtitlePreset {
  /// Creates a preset.
  const SubtitlePreset({
    required this.id,
    required this.name,
    required this.values,
    this.builtIn = false,
    this.revision = 1,
    this.updatedAt,
  });

  /// Id: `builtin.<name>` for built-ins, `up_` + 12 base62 characters for user presets; always a
  /// well-formed [SubtitlePresetRef.id].
  final String id;

  /// Display name (user text for user presets; never logged).
  final String name;

  /// The values applied to a track.
  final SubtitlePresetValues values;

  /// Whether this is one of the built-ins.
  final bool builtIn;

  /// Revision, bumped whenever the values change (≥ 1).
  final int revision;

  /// When a user preset was last saved (UTC); null for built-ins.
  final DateTime? updatedAt;

  /// The reference a track records when this preset is applied.
  SubtitlePresetRef get ref => SubtitlePresetRef(id: id, builtIn: builtIn, revision: revision);

  /// Whether [track] references this preset but its values have diverged ("Modified").
  bool isModifiedOn(SubtitleTrackData track) => track.presetRef?.id == id && !values.matches(track);

  /// A copy with the given fields replaced.
  SubtitlePreset copyWith({String? name, SubtitlePresetValues? values, int? revision, DateTime? updatedAt}) => SubtitlePreset(
        id: id,
        name: name ?? this.name,
        values: values ?? this.values,
        builtIn: builtIn,
        revision: revision ?? this.revision,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  /// JSON form of a user preset (see the file header).
  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'rev': revision,
        if (updatedAt != null) 'updated': updatedAt!.toUtc().toIso8601String(),
        'values': values.toJson(),
      };

  /// Parses a user preset entry; null when it is malformed (bad id, name, revision or values).
  static SubtitlePreset? tryFromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final id = json['id'], name = json['name'], rev = json['rev'], updated = json['updated'];
    if (id is! String || !isUserSubtitlePresetId(id) || name is! String || rev is! int || rev < 1) return null;
    final cleanName = normalizeSubtitlePresetName(name);
    if (cleanName == null) return null;
    DateTime? at;
    if (updated != null) {
      if (updated is! String) return null;
      at = DateTime.tryParse(updated)?.toUtc();
      if (at == null) return null;
    }
    final values = SubtitlePresetValues.tryFromJson(json['values']);
    if (values == null) return null;
    return SubtitlePreset(id: id, name: cleanName, values: values, revision: rev, updatedAt: at);
  }

  @override
  bool operator ==(Object other) =>
      other is SubtitlePreset &&
      other.id == id &&
      other.name == name &&
      other.values == values &&
      other.builtIn == builtIn &&
      other.revision == revision &&
      other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(id, name, values, builtIn, revision, updatedAt);
}

final RegExp _userIdPattern = RegExp(r'^up_[0-9A-Za-z]{12}$');

/// Whether [id] has the user-preset form `up_` + 12 base62 characters.
bool isUserSubtitlePresetId(String id) => _userIdPattern.hasMatch(id);

/// The five built-in presets of D-62.
abstract final class BuiltInSubtitlePresets {
  /// YouTube classic: Figtree 42 pt white on a black box at 75 %, bottom.
  static const SubtitlePreset youtubeClassic = SubtitlePreset(
    id: 'builtin.youtubeClassic',
    name: 'YouTube classic',
    builtIn: true,
    revision: 1,
    values: SubtitlePresetValues(
      style: SubtitleStyle(fontFamily: 'figtree', fontSizePt: 42, background: BoxStyle(color: 0xFF000000, opacity: 0.75)),
    ),
  );

  /// TikTok bold: Montserrat Bold 56 pt white, 6 pt black outline, no box, one line, 80 % wide,
  /// custom placement at 0.62.
  static const SubtitlePreset tiktokBold = SubtitlePreset(
    id: 'builtin.tiktokBold',
    name: 'TikTok bold',
    builtIn: true,
    revision: 1,
    values: SubtitlePresetValues(
      style: SubtitleStyle(
        fontFamily: 'montserrat',
        fontSizePt: 56,
        bold: true,
        background: null,
        outline: StrokeStyle(color: 0xFF000000, widthPt: 6),
        maxLines: 1,
        maxWidth: 0.8,
      ),
      position: CustomSubtitlePosition(0.62),
    ),
  );

  /// Karaoke: Figtree Bold 48 pt white with an outline, progressive mode, yellow highlight, bottom.
  static const SubtitlePreset karaoke = SubtitlePreset(
    id: 'builtin.karaoke',
    name: 'Karaoke',
    builtIn: true,
    revision: 1,
    values: SubtitlePresetValues(
      style: SubtitleStyle(
        fontFamily: 'figtree',
        fontSizePt: 48,
        bold: true,
        background: null,
        outline: StrokeStyle(color: 0xFF000000, widthPt: 3),
      ),
      karaoke: KaraokeSettings(mode: KaraokeMode.progressive, highlight: KaraokeSettings.defaultHighlight),
    ),
  );

  /// Cinema: Lora 40 pt off-white with a soft shadow, no box, bottom.
  static const SubtitlePreset cinema = SubtitlePreset(
    id: 'builtin.cinema',
    name: 'Cinema',
    builtIn: true,
    revision: 1,
    values: SubtitlePresetValues(
      style: SubtitleStyle(
        fontFamily: 'lora',
        fontSizePt: 40,
        color: 0xFFF5F0E6,
        background: null,
        shadow: ShadowStyle(color: 0xFF000000, opacity: 0.6, blurPt: 8, distancePt: 2),
      ),
    ),
  );

  /// Minimal: Inter 38 pt white with a 30 % shadow, no box, bottom.
  static const SubtitlePreset minimal = SubtitlePreset(
    id: 'builtin.minimal',
    name: 'Minimal',
    builtIn: true,
    revision: 1,
    values: SubtitlePresetValues(
      style: SubtitleStyle(
        fontFamily: 'inter',
        fontSizePt: 38,
        background: null,
        shadow: ShadowStyle(color: 0xFF000000, opacity: 0.3, blurPt: 6, distancePt: 2),
      ),
    ),
  );

  /// Every built-in, in display order.
  static const List<SubtitlePreset> all = [youtubeClassic, tiktokBold, karaoke, cinema, minimal];

  /// The built-in with [id], or null.
  static SubtitlePreset? byId(String id) {
    for (final p in all) {
      if (p.id == id) return p;
    }
    return null;
  }
}

// ---------------------------------------------------------------------------------------------
// JSON helpers.

Map<String, Object?> _styleJson(SubtitleStyle s) => {
      'font': s.fontFamily,
      'size': s.fontSizePt,
      'bold': s.bold,
      'italic': s.italic,
      'color': _color(s.color),
      'box': s.background == null ? null : _boxJson(s.background!),
      'outline': s.outline == null ? null : _strokeJson(s.outline!),
      'shadow': s.shadow == null ? null : _shadowJson(s.shadow!),
      'maxLines': s.maxLines,
      'maxWidth': s.maxWidth,
      'align': s.align.name,
      'underline': s.underline,
      'letterSpacing': s.letterSpacing,
      'lineHeight': s.lineHeight,
    };

SubtitleStyle _styleFrom(Map<String, Object?> j) => SubtitleStyle(
      fontFamily: _font(j['font']),
      fontSizePt: _num(j['size'], 8, 200),
      bold: _bool(j['bold']),
      italic: _bool(j['italic']),
      color: _colorFrom(j['color']),
      background: j['box'] == null ? null : _boxFrom(_map(j['box'])),
      outline: j['outline'] == null ? null : _strokeFrom(_map(j['outline'])),
      shadow: j['shadow'] == null ? null : _shadowFrom(_map(j['shadow'])),
      maxLines: _int(j['maxLines'], 1, 3),
      maxWidth: _num(j['maxWidth'], 0.1, 1),
      align: _enum(TextAlignH.values, j['align']),
      underline: _bool(j['underline']),
      letterSpacing: _num(j['letterSpacing'], SubtitleStyle.minLetterSpacing, SubtitleStyle.maxLetterSpacing),
      lineHeight: _num(j['lineHeight'], SubtitleStyle.minLineHeight, SubtitleStyle.maxLineHeight),
    );

Map<String, Object?> _boxJson(BoxStyle b) =>
    {'color': _color(b.color), 'opacity': b.opacity, 'padding': b.paddingPt, 'radius': b.cornerRadiusPt};

BoxStyle _boxFrom(Map<String, Object?> j) => BoxStyle(
      color: _colorFrom(j['color']),
      opacity: _num(j['opacity'], 0, 1),
      paddingPt: _num(j['padding'], 0, 100),
      cornerRadiusPt: _num(j['radius'], 0, 100),
    );

Map<String, Object?> _strokeJson(StrokeStyle s) => {'color': _color(s.color), 'width': s.widthPt};

StrokeStyle _strokeFrom(Map<String, Object?> j) => StrokeStyle(color: _colorFrom(j['color']), widthPt: _num(j['width'], 0, 20));

Map<String, Object?> _shadowJson(ShadowStyle s) => {
      'color': _color(s.color),
      'opacity': s.opacity,
      'blur': s.blurPt,
      'distance': s.distancePt,
      'angle': s.angleDeg,
    };

ShadowStyle _shadowFrom(Map<String, Object?> j) => ShadowStyle(
      color: _colorFrom(j['color']),
      opacity: _num(j['opacity'], 0, 1),
      blurPt: _num(j['blur'], 0, 40),
      distancePt: _num(j['distance'], 0, 40),
      angleDeg: _num(j['angle'], -360, 360),
    );

/// Override fields: absent = inherit; for highlight/outline/shadow `null` = off.
Map<String, Object?> _overrideJson(CueStyleOverride o) => {
      if (o.fontFamily != null) 'font': o.fontFamily,
      if (o.sizeScale != null) 'sizeScale': o.sizeScale,
      if (o.bold != null) 'bold': o.bold,
      if (o.italic != null) 'italic': o.italic,
      if (o.underline != null) 'underline': o.underline,
      if (o.strike != null) 'strike': o.strike,
      if (o.color != null) 'color': _color(o.color!),
      if (!o.highlight.isInherit) 'highlight': o.highlight.isOff ? null : _color(o.highlight.valueOrNull!),
      if (!o.outline.isInherit) 'outline': o.outline.isOff ? null : _strokeJson(o.outline.valueOrNull!),
      if (!o.shadow.isInherit) 'shadow': o.shadow.isOff ? null : _shadowJson(o.shadow.valueOrNull!),
    };

CueStyleOverride _overrideFrom(Map<String, Object?> j) {
  Opt<T> opt<T extends Object>(String key, T Function(Object v) parse) {
    if (!j.containsKey(key)) return Opt<T>.inherit();
    final v = j[key];
    return v == null ? Opt<T>.off() : Opt<T>.value(parse(v));
  }

  bool? optBool(String key) => j.containsKey(key) ? _bool(j[key]) : null;
  return CueStyleOverride(
    fontFamily: j.containsKey('font') ? _font(j['font']) : null,
    sizeScale: j.containsKey('sizeScale') ? _num(j['sizeScale'], minCueSizeScale, maxCueSizeScale) : null,
    bold: optBool('bold'),
    italic: optBool('italic'),
    underline: optBool('underline'),
    strike: optBool('strike'),
    color: j.containsKey('color') ? _colorFrom(j['color']) : null,
    highlight: opt<int>('highlight', _colorFrom),
    outline: opt<StrokeStyle>('outline', (v) => _strokeFrom(_map(v))),
    shadow: opt<ShadowStyle>('shadow', (v) => _shadowFrom(_map(v))),
  );
}

Map<String, Object?> _map(Object? v) {
  if (v is Map<String, Object?>) return v;
  throw const FormatException('object expected');
}

bool _bool(Object? v) {
  if (v is bool) return v;
  throw const FormatException('bool expected');
}

String _font(Object? v) {
  if (v is String && v.trim().isNotEmpty && v.length <= 128) return v;
  throw const FormatException('font id expected');
}

double _num(Object? v, double min, double max) {
  if (v is! num || !v.isFinite) throw const FormatException('number expected');
  return v.toDouble().clamp(min, max).toDouble();
}

int _int(Object? v, int min, int max) {
  if (v is! int) throw const FormatException('integer expected');
  return v.clamp(min, max);
}

T _enum<T extends Enum>(List<T> values, Object? v) {
  for (final e in values) {
    if (e.name == v) return e;
  }
  throw const FormatException('enum value expected');
}

/// ARGB → `#RRGGBBAA`.
String _color(int argb) {
  String h(int v) => (v & 0xFF).toRadixString(16).padLeft(2, '0').toUpperCase();
  return '#${h(argb >> 16)}${h(argb >> 8)}${h(argb)}${h(argb >> 24)}';
}

final RegExp _colorPattern = RegExp(r'^#[0-9A-Fa-f]{8}$');

/// `#RRGGBBAA` → ARGB.
int _colorFrom(Object? v) {
  if (v is! String || !_colorPattern.hasMatch(v)) throw const FormatException('colour expected');
  final rgba = int.parse(v.substring(1), radix: 16);
  return ((rgba & 0xFF) << 24) | (rgba >> 8);
}
