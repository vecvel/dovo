// OWNER: CORE-20
// EXTENDED: AIS-07 (codec v2: rich cues, SubtitleFileOptions, AI_STUDIO_PLAN D-54)
//
// SRT / WebVTT codec facade (ARCH §10.1). Pure functions; callers run `parse` in Isolate.run.
//
// v1 API: [SubtitleCueData] (microsecond times, plain text with balanced <i>/<b> markup and '\n'
// line breaks), [SubtitleCodec.parse] → `cues`, [SubtitleCodec.serialize]. Unchanged byte for byte.
//
// v2 API (AIS-07, D-54): [RichSubtitleCue] (plain text, grapheme style spans, word timings and a
// speaker name). `parse` also fills `richCues`: `<b> <i> <u>`, `<font color>`, VTT `<c.x>` classes
// resolved from `STYLE` blocks (colour and background only, plus the WebVTT default colour
// classes), `<v Name>` voices, VTT timestamp tags (→ words), the SRT `NAME: ` prefix when at least
// 80% of the cues carry one, and U+200E/U+200F stripped. [SubtitleCodec.serializeRich] writes them
// per [SubtitleFileOptions]; with every option off the bytes equal v1's.
//
// Karaoke timestamps: a tag before a word gives its start; a tag followed by only whitespace (up to
// the next tag or the end) ends the word before it. Words are the whitespace-trimmed text between
// tags; the last word ends at the cue end. Text before the first tag is a word from the cue start.
//
// Mapping to timeline items (frame rounding, >= 1 frame duration) is the caller's job on insert.
// Privacy (rule 30): nothing here logs, and toString of the rich types prints no text.

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:meta/meta.dart';

import '../eval/cue_text_ops.dart' show VttStyleClasses, normalizeCueSpans, parseMarkupColor;
import '../eval/text_layout_spec.dart' show TextDirectionHint, resolveTextDirection;
import '../model/cue_rich.dart';
import '../plan/export_settings.dart';
import '../time/time.dart';
import 'srt.dart';
import 'text_decoding.dart';
import 'vtt.dart';

export '../plan/export_settings.dart' show SubtitleFileOptions;

/// A subtitle file format.
enum SubtitleFormat {
  /// SubRip.
  srt('srt'),

  /// WebVTT.
  vtt('vtt');

  const SubtitleFormat(this.extension);

  /// File extension without the dot.
  final String extension;
}

/// Why a cue (or the file) was not imported.
enum SubtitleIssueKind {
  /// A WebVTT file does not start with `WEBVTT`; nothing is imported.
  missingHeader,

  /// A line containing `-->` has an unreadable timestamp.
  invalidTiming,

  /// The end time is before the start time.
  endBeforeStart,

  /// The cue has no text once markup is removed.
  emptyText,

  /// Text outside any cue (no timing line).
  strayText,

  /// A WebVTT block that is not a note/style/region has no timing line.
  noTiming,
}

/// A problem found while parsing; the remaining cues still import.
@immutable
final class SubtitleIssue {
  /// Creates an issue at 1-based [line].
  const SubtitleIssue(this.line, this.kind);

  /// 1-based line number in the decoded text.
  final int line;

  /// What went wrong.
  final SubtitleIssueKind kind;

  @override
  bool operator ==(Object other) => other is SubtitleIssue && other.line == line && other.kind == kind;

  @override
  int get hashCode => Object.hash(line, kind);

  @override
  String toString() => 'Line $line: ${kind.name}';
}

/// One subtitle cue as read from or written to a file.
@immutable
final class SubtitleCueData {
  /// Creates a cue; [text] uses '\n' between lines and may contain balanced `<i>`/`<b>`.
  const SubtitleCueData(this.startUs, this.endUs, this.text);

  /// Start time in microseconds.
  final TimeUs startUs;

  /// End time in microseconds.
  final TimeUs endUs;

  /// Cue text.
  final String text;

  @override
  bool operator ==(Object other) =>
      other is SubtitleCueData && other.startUs == startUs && other.endUs == endUs && other.text == text;

  @override
  int get hashCode => Object.hash(startUs, endUs, text);

  @override
  String toString() => 'SubtitleCueData($startUs..$endUs, ${jsonEncode(text)})';
}

const Object _keepField = Object();

/// One subtitle cue with its rich fields (AIS-07, D-54): plain text (no markup, no direction
/// marks, '\n' between lines), style spans over its graphemes, word timings relative to the
/// start and an optional speaker name.
@immutable
final class RichSubtitleCue {
  /// Creates a cue. The lists must not be mutated.
  const RichSubtitleCue(this.startUs, this.endUs, this.text, {this.spans = const [], this.words = const [], this.speaker});

  /// A v1 cue: its balanced `<i>`/`<b>` markup becomes spans; other text stays literal.
  factory RichSubtitleCue.fromV1(SubtitleCueData cue) {
    final (plain, spans) = _parseV1Markup(cue.text);
    return RichSubtitleCue(cue.startUs, cue.endUs, plain, spans: spans);
  }

  /// Start time in microseconds.
  final TimeUs startUs;

  /// End time in microseconds.
  final TimeUs endUs;

  /// Plain text.
  final String text;

  /// Style runs (normalized, I10).
  final List<CueSpan> spans;

  /// Word timings relative to [startUs].
  final List<CueWord> words;

  /// Speaker name, or null.
  final String? speaker;

  /// The cue in v1 form: bold and italic as `<b>`/`<i>` markup, everything else dropped.
  SubtitleCueData toV1() => SubtitleCueData(startUs, endUs, _emitV1Markup(text, spans));

  /// A copy with the given fields replaced; pass `speaker: null` to remove the speaker.
  RichSubtitleCue copyWith({
    TimeUs? startUs,
    TimeUs? endUs,
    String? text,
    List<CueSpan>? spans,
    List<CueWord>? words,
    Object? speaker = _keepField,
  }) =>
      RichSubtitleCue(
        startUs ?? this.startUs,
        endUs ?? this.endUs,
        text ?? this.text,
        spans: spans ?? this.spans,
        words: words ?? this.words,
        speaker: identical(speaker, _keepField) ? this.speaker : speaker as String?,
      );

  @override
  bool operator ==(Object other) =>
      other is RichSubtitleCue &&
      other.startUs == startUs &&
      other.endUs == endUs &&
      other.text == text &&
      other.speaker == speaker &&
      _listEq(other.spans, spans) &&
      _listEq(other.words, words);

  @override
  int get hashCode => Object.hash(startUs, endUs, text, speaker, Object.hashAll(spans), Object.hashAll(words));

  @override
  String toString() => 'RichSubtitleCue($startUs..$endUs, ${text.length} chars, ${spans.length} spans, '
      '${words.length} words${speaker == null ? '' : ', speaker'})';
}

bool _listEq<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Result of [SubtitleCodec.parse].
@immutable
final class SubtitleParseResult {
  /// Creates a result.
  const SubtitleParseResult({
    required this.format,
    required this.cues,
    required this.issues,
    required this.strippedTags,
    required this.ignoredSettings,
    required this.detectedEncoding,
    required this.hadBom,
    this.richCues = const [],
  });

  /// The format that was parsed.
  final SubtitleFormat format;

  /// Valid cues in file order.
  final List<SubtitleCueData> cues;

  /// Problems, with line numbers.
  final List<SubtitleIssue> issues;

  /// Number of tags and `{\an8}`-style overrides that were removed.
  final int strippedTags;

  /// Number of cues whose WebVTT settings / SRT coordinates were ignored.
  final int ignoredSettings;

  /// The text encoding that was detected.
  final TextEncoding detectedEncoding;

  /// Whether the file started with a byte order mark.
  final bool hadBom;

  /// The cues read with the v2 mapping (D-54), in file order: one per entry of [cues] except a
  /// cue whose text is only direction marks.
  final List<RichSubtitleCue> richCues;

  /// Distinct speaker names of [richCues] in order of appearance.
  List<String> get speakerNames {
    final seen = <String>{};
    return [
      for (final c in richCues)
        if (c.speaker != null && seen.add(c.speaker!)) c.speaker!,
    ];
  }

  /// Number of [richCues] with style spans.
  int get styledCueCount => richCues.where((c) => c.spans.isNotEmpty).length;

  /// Number of [richCues] with word timings.
  int get timedCueCount => richCues.where((c) => c.words.isNotEmpty).length;
}

/// SRT and WebVTT reader/writer.
abstract final class SubtitleCodec {
  /// Parses [bytes]. A `WEBVTT` header always selects WebVTT; otherwise [hint] (for example from
  /// the file extension) decides, defaulting to SRT. A WebVTT hint without the header yields a
  /// [SubtitleIssueKind.missingHeader] issue and no cues.
  static SubtitleParseResult parse(Uint8List bytes, {SubtitleFormat? hint}) {
    final d = decodeText(bytes);
    final lines = splitLines(d.text);
    final hasHeader = isVttHeader(lines.isEmpty ? '' : lines[0]);
    final format = hasHeader ? SubtitleFormat.vtt : (hint ?? SubtitleFormat.srt);
    final acc = ParseAccumulator();
    if (format == SubtitleFormat.vtt) {
      parseVtt(lines, acc);
    } else {
      parseSrt(lines, acc);
      applySpeakerPrefixes(acc.rich);
    }
    return SubtitleParseResult(
      format: format,
      cues: acc.cues,
      issues: acc.issues,
      strippedTags: acc.strippedTags,
      ignoredSettings: acc.ignoredSettings,
      detectedEncoding: d.encoding,
      hadBom: d.hadBom,
      richCues: List.unmodifiable(acc.rich.map(finishRichCue)),
    );
  }

  /// Serializes rich [cues] per [options] (D-54); [offset] and [bom] as [serialize]. Automatic
  /// options resolve from the cues: speaker names on when a cue has a speaker, RTL marks on when
  /// more than half of the cues start with a right-to-left character. With every option off the
  /// output equals [serialize] of the cues' v1 form ([RichSubtitleCue.toV1]).
  static Uint8List serializeRich(
    List<RichSubtitleCue> cues,
    SubtitleFormat format, {
    SubtitleFileOptions options = const SubtitleFileOptions(),
    TimeUs offset = 0,
    bool bom = false,
  }) {
    final o = options.isResolved
        ? options
        : options.resolvedFor(
            showsSpeakerNames: cues.any((c) => c.speaker != null && c.speaker!.trim().isNotEmpty),
            rtl: () {
              var r = 0;
              for (final c in cues) {
                if (resolveTextDirection(c.text) == TextDirectionHint.rtl) r++;
              }
              return r * 2 > cues.length;
            }(),
          );
    final text = switch (format) {
      SubtitleFormat.srt => writeSrtRich(cues, offset, o),
      SubtitleFormat.vtt => writeVttRich(cues, offset, o),
    };
    final body = utf8.encode(text);
    if (!bom) return Uint8List.fromList(body);
    return Uint8List.fromList([0xEF, 0xBB, 0xBF, ...body]);
  }

  /// Serializes [cues]; every time is shifted by [offset] (cues ending at or before zero are
  /// dropped, negative starts clamp to zero) and rounded half-up to whole milliseconds. SRT is
  /// numbered from 1 with CRLF, WebVTT uses LF; UTF-8, with a BOM only when [bom] is true.
  /// Cues with no text are skipped; `-->` inside text becomes `->`.
  static Uint8List serialize(
    List<SubtitleCueData> cues,
    SubtitleFormat format, {
    TimeUs offset = 0,
    bool bom = false,
  }) {
    final text = switch (format) {
      SubtitleFormat.srt => writeSrt(cues, offset),
      SubtitleFormat.vtt => writeVtt(cues, offset),
    };
    final body = utf8.encode(text);
    if (!bom) return Uint8List.fromList(body);
    return Uint8List.fromList([0xEF, 0xBB, 0xBF, ...body]);
  }

  /// Suggested export file name `<project>.<bcp47>.srt|vtt`; unsafe characters become `_`.
  static String suggestedFileName(String projectName, String bcp47, SubtitleFormat format) {
    var base = projectName.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    while (base.endsWith('.')) {
      base = base.substring(0, base.length - 1).trimRight();
    }
    if (base.isEmpty) base = 'subtitles';
    final lang = RegExp(r'^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$').hasMatch(bcp47) ? bcp47 : 'und';
    return '$base.$lang.${format.extension}';
  }
}

// ---------------------------------------------------------------------------------------------
// Shared internals (used by srt.dart and vtt.dart).
// ---------------------------------------------------------------------------------------------

/// Mutable parse state shared by the SRT and WebVTT readers.
final class ParseAccumulator {
  /// Cues read so far.
  final List<SubtitleCueData> cues = [];

  /// Issues found so far.
  final List<SubtitleIssue> issues = [];

  /// Count of stripped tags/overrides.
  int strippedTags = 0;

  /// Count of cues with ignored settings.
  int ignoredSettings = 0;

  /// Rich cues read so far (v2 mapping), finished by [finishRichCue].
  final List<RichCueBuild> rich = [];

  /// WebVTT `STYLE` rules of the file.
  final List<VttCssRule> css = [];
}

/// Splits on CRLF, CR or LF.
List<String> splitLines(String s) {
  final out = <String>[];
  final n = s.length;
  var start = 0;
  for (var i = 0; i < n; i++) {
    final c = s.codeUnitAt(i);
    if (c == 10 || c == 13) {
      out.add(s.substring(start, i));
      if (c == 13 && i + 1 < n && s.codeUnitAt(i + 1) == 10) i++;
      start = i + 1;
    }
  }
  if (start < n) out.add(s.substring(start));
  return out;
}

/// Whether [line] is a WebVTT file header.
bool isVttHeader(String line) => line.startsWith('WEBVTT') && (line.length == 6 || line[6] == ' ' || line[6] == '\t');

/// Whether [s] is empty or only whitespace.
bool isBlank(String s) => s.trim().isEmpty;

const String _ts = r'(?:(\d{1,6}):)?(\d{1,2}):(\d{1,2})[,.](\d{1,3})';
final RegExp _timingRe = RegExp('^\\s*$_ts\\s*-->\\s*$_ts(.*)\$');

/// Result of parsing a timing line.
final class Timing {
  /// Creates a timing.
  const Timing(this.startUs, this.endUs, this.hasSettings);

  /// Start.
  final TimeUs startUs;

  /// End.
  final TimeUs endUs;

  /// Whether trailing settings/coordinates were present (and ignored).
  final bool hasSettings;
}

/// Parses `start --> end [settings]`, or null when malformed.
Timing? parseTiming(String line) {
  final m = _timingRe.firstMatch(line);
  if (m == null) return null;
  final a = _stamp(m, 1);
  final b = _stamp(m, 5);
  if (a == null || b == null) return null;
  final rest = m.group(9) ?? '';
  return Timing(a, b, rest.trim().isNotEmpty);
}

int? _stamp(RegExpMatch m, int g) {
  final h = m.group(g) == null ? 0 : int.parse(m.group(g)!);
  final mi = int.parse(m.group(g + 1)!);
  final s = int.parse(m.group(g + 2)!);
  final fr = m.group(g + 3)!;
  if (mi > 59 || s > 59) return null;
  var ms = int.parse(fr);
  for (var i = fr.length; i < 3; i++) {
    ms *= 10;
  }
  return (((h * 60 + mi) * 60 + s) * 1000 + ms) * 1000;
}

const Map<String, String> _entities = {
  'amp': '&',
  'lt': '<',
  'gt': '>',
  'quot': '"',
  'apos': "'",
  'nbsp': ' ',
  'lrm': '‎',
  'rlm': '‏',
};

final RegExp _entityLike = RegExp(r'&(?:#\d+|#[xX][0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]*);');

/// Cleans raw cue [lines]: strips tags and `{\...}` overrides (keeping balanced `<i>`/`<b>`),
/// decodes entities, trims each line and drops blank lines. Returns '' for an empty cue.
String cleanCueText(List<String> lines, ParseAccumulator acc) {
  final raw = lines.length == 1 ? lines[0] : lines.join('\n');
  final buf = StringBuffer();
  final stack = <String>[];
  final n = raw.length;
  var i = 0;
  while (i < n) {
    final c = raw.codeUnitAt(i);
    if (c == 0x3C) {
      final j = raw.indexOf('>', i + 1);
      final k = raw.indexOf('<', i + 1);
      if (j > 0 && (k < 0 || k > j)) {
        _tag(raw.substring(i + 1, j), buf, stack, acc);
        i = j + 1;
        continue;
      }
    } else if (c == 0x7B && i + 1 < n && raw.codeUnitAt(i + 1) == 0x5C) {
      final j = raw.indexOf('}', i + 2);
      if (j > 0) {
        acc.strippedTags++;
        i = j + 1;
        continue;
      }
    } else if (c == 0x26) {
      final semi = raw.indexOf(';', i + 1);
      if (semi > 0 && semi - i <= 10) {
        final dec = _decodeEntity(raw.substring(i + 1, semi));
        if (dec != null) {
          buf.write(dec);
          i = semi + 1;
          continue;
        }
      }
    }
    buf.writeCharCode(c);
    i++;
  }
  for (var s = stack.length - 1; s >= 0; s--) {
    buf.write('</${stack[s]}>');
  }
  final out = <String>[];
  for (final l in buf.toString().split('\n')) {
    final t = l.trim();
    if (t.isNotEmpty) out.add(t);
  }
  return _hasContent(out) ? out.join('\n') : '';
}

final RegExp _markupOnly = RegExp(r'</?[ib]>');

bool _hasContent(List<String> lines) {
  for (final l in lines) {
    if (l.replaceAll(_markupOnly, '').trim().isNotEmpty) return true;
  }
  return false;
}

String? _decodeEntity(String body) {
  if (body.isEmpty) return null;
  if (body.codeUnitAt(0) == 0x23) {
    final hex = body.length > 1 && (body[1] == 'x' || body[1] == 'X');
    final cp = int.tryParse(body.substring(hex ? 2 : 1), radix: hex ? 16 : 10);
    if (cp == null || cp <= 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return null;
    return String.fromCharCode(cp);
  }
  return _entities[body];
}

void _tag(String tag, StringBuffer buf, List<String> stack, ParseAccumulator acc) {
  final closing = tag.startsWith('/');
  var p = closing ? 1 : 0;
  final start = p;
  while (p < tag.length) {
    final c = tag.codeUnitAt(p);
    if (c == 0x20 || c == 0x09 || c == 0x2E || c == 0x2F || c == 0x0A) break;
    p++;
  }
  final name = tag.substring(start, p).toLowerCase();
  if (name != 'i' && name != 'b') {
    acc.strippedTags++;
    return;
  }
  if (!closing) {
    stack.add(name);
    buf.write('<$name>');
    return;
  }
  final at = stack.lastIndexOf(name);
  if (at < 0) {
    acc.strippedTags++;
    return;
  }
  final above = stack.sublist(at + 1);
  for (var s = above.length - 1; s >= 0; s--) {
    buf.write('</${above[s]}>');
  }
  buf.write('</$name>');
  stack.length = at;
  for (final a in above) {
    stack.add(a);
    buf.write('<$a>');
  }
}

/// Prepares model text for writing: collapses blank lines, replaces `-->`, balances `<i>`/`<b>`
/// markup and escapes literal characters per [vtt] rules. Returns '' for text with no content.
String escapeCueText(String text, {required bool vtt}) {
  final buf = StringBuffer();
  final stack = <String>[];
  var i = 0;
  final n = text.length;
  while (i < n) {
    final c = text.codeUnitAt(i);
    if (c == 0x3C) {
      final m = _markup(text, i);
      if (m != null) {
        final (closing, name) = m;
        if (!closing) {
          stack.add(name);
          buf.write('<$name>');
        } else {
          final at = stack.lastIndexOf(name);
          if (at >= 0) {
            final above = stack.sublist(at + 1);
            for (var s = above.length - 1; s >= 0; s--) {
              buf.write('</${above[s]}>');
            }
            buf.write('</$name>');
            stack.length = at;
            for (final a in above) {
              stack.add(a);
              buf.write('<$a>');
            }
          }
        }
        i += closing ? 4 : 3;
        continue;
      }
      buf.write('&lt;');
    } else if (c == 0x3E) {
      buf.write(vtt ? '&gt;' : '>');
    } else if (c == 0x26) {
      if (vtt) {
        buf.write('&amp;');
      } else {
        final m = _entityLike.matchAsPrefix(text, i);
        buf.write(m != null ? '&amp;' : '&');
      }
    } else if (c == 0x2D && text.startsWith('-->', i)) {
      buf.write('->');
      i += 3;
      continue;
    } else {
      buf.writeCharCode(c);
    }
    i++;
  }
  for (var s = stack.length - 1; s >= 0; s--) {
    buf.write('</${stack[s]}>');
  }
  final lines = <String>[];
  for (final l in buf.toString().split(RegExp(r'\r\n|\r|\n'))) {
    final t = l.trim();
    if (t.isNotEmpty) lines.add(t);
  }
  return _hasContent(lines) ? lines.join('\n') : '';
}

(bool, String)? _markup(String s, int i) {
  if (s.startsWith('<i>', i)) return (false, 'i');
  if (s.startsWith('<b>', i)) return (false, 'b');
  if (s.startsWith('</i>', i)) return (true, 'i');
  if (s.startsWith('</b>', i)) return (true, 'b');
  return null;
}

/// Formats [us] (already shifted, >= 0) as `HH:MM:SS<sep>mmm`, rounding half-up to ms.
String formatStamp(TimeUs us, String sep) {
  final ms = (us + 500) ~/ 1000;
  final h = ms ~/ 3600000;
  final m = (ms ~/ 60000) % 60;
  final s = (ms ~/ 1000) % 60;
  final f = ms % 1000;
  String p2(int v) => v < 10 ? '0$v' : '$v';
  final fr = f < 10 ? '00$f' : (f < 100 ? '0$f' : '$f');
  return '${p2(h)}:${p2(m)}:${p2(s)}$sep$fr';
}

// ---------------------------------------------------------------------------------------------
// v2 (AIS-07, D-54): shared internals of the rich reader and writer.
// ---------------------------------------------------------------------------------------------

/// A style run over UTF-16 offsets `[start, end)` of a cue being read.
typedef StyleRun = (int start, int end, CueStyleOverride style);

/// A karaoke timestamp at a UTF-16 offset, relative to the cue start.
typedef TimeMark = (int offset, TimeUs time);

/// A cue being read with the v2 mapping (UTF-16 offsets until [finishRichCue]).
final class RichCueBuild {
  /// Creates a build.
  RichCueBuild(this.startUs, this.endUs, this.text, this.runs, this.marks, this.speaker);

  /// Start.
  final TimeUs startUs;

  /// End.
  final TimeUs endUs;

  /// Plain text, lines trimmed, blank lines dropped.
  String text;

  /// Style runs.
  List<StyleRun> runs;

  /// Timestamp tags.
  List<TimeMark> marks;

  /// Speaker name.
  String? speaker;
}

/// A WebVTT `::cue(.a.b) { color: …; background-color: … }` rule (colour and background only).
final class VttCssRule {
  /// Creates a rule.
  const VttCssRule(this.classes, this.color, this.background);

  /// Classes the element must all carry.
  final Set<String> classes;

  /// ARGB text colour, or null.
  final int? color;

  /// ARGB background, or null.
  final int? background;
}

const int _lrm = 0x200E, _rlm = 0x200F;

/// The WebVTT default colour classes (`<c.yellow>`, `<c.bg_black>`).
const Map<String, int> _vttDefaultColors = {
  'white': 0xFFFFFFFF,
  'lime': 0xFF00FF00,
  'cyan': 0xFF00FFFF,
  'red': 0xFFFF0000,
  'yellow': 0xFFFFFF00,
  'magenta': 0xFFFF00FF,
  'blue': 0xFF0000FF,
  'black': 0xFF000000,
};

final RegExp _cssComment = RegExp(r'/\*.*?\*/', dotAll: true);
final RegExp _cssRule = RegExp(r'([^{}]+)\{([^{}]*)\}');
final RegExp _cueSelector = RegExp(r'^::cue\(\s*c?((?:\.[A-Za-z0-9_-]+)+)\s*\)$');
final RegExp _rgbFn = RegExp(r'^rgba?\(([^)]*)\)$');

/// Parses the CSS of a WebVTT `STYLE` block into [out]; unsupported rules are skipped.
void parseVttCss(String css, List<VttCssRule> out) {
  final src = css.replaceAll(_cssComment, ' ');
  for (final m in _cssRule.allMatches(src)) {
    int? color, bg;
    for (final decl in m[2]!.split(';')) {
      final colon = decl.indexOf(':');
      if (colon <= 0) continue;
      final prop = decl.substring(0, colon).trim().toLowerCase();
      final value = parseCssColor(decl.substring(colon + 1).replaceAll(RegExp(r'!important', caseSensitive: false), ''));
      if (value == null) continue;
      if (prop == 'color') {
        color = value;
      } else if (prop == 'background-color' || prop == 'background') {
        bg = value;
      }
    }
    if (color == null && bg == null) continue;
    for (final sel in m[1]!.split(',')) {
      final sm = _cueSelector.firstMatch(sel.trim());
      if (sm == null) continue;
      final classes = sm[1]!.split('.').where((c) => c.isNotEmpty).toSet();
      out.add(VttCssRule(classes, color, bg));
    }
  }
}

/// ARGB of a CSS colour: `#RGB`, `#RRGGBB`, `#RRGGBBAA`, `rgb()`/`rgba()`, `transparent` or a
/// colour name; null when unreadable.
int? parseCssColor(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return null;
  if (s == 'transparent') return 0;
  final fn = _rgbFn.firstMatch(s);
  if (fn != null) {
    final parts = fn[1]!.split(RegExp(r'[\s,/]+')).where((p) => p.isNotEmpty).toList();
    if (parts.length != 3 && parts.length != 4) return null;
    int? channel(String p) {
      if (p.endsWith('%')) {
        final v = double.tryParse(p.substring(0, p.length - 1));
        return v == null ? null : (v.clamp(0, 100) * 255 / 100).round();
      }
      return double.tryParse(p)?.clamp(0, 255).round();
    }

    final r = channel(parts[0]), g = channel(parts[1]), b = channel(parts[2]);
    if (r == null || g == null || b == null) return null;
    var a = 255;
    if (parts.length == 4) {
      final p = parts[3];
      final v = p.endsWith('%') ? double.tryParse(p.substring(0, p.length - 1)) : double.tryParse(p);
      if (v == null) return null;
      a = (p.endsWith('%') ? v.clamp(0, 100) * 255 / 100 : v.clamp(0, 1) * 255).round();
    }
    return (a << 24) | (r << 16) | (g << 8) | b;
  }
  if (s.startsWith('#')) return parseMarkupColor(s);
  // Names only: a bare hex string is not CSS.
  return RegExp(r'^[0-9a-f]+$').hasMatch(s) ? null : parseMarkupColor(s);
}

/// Collects the `STYLE` blocks of WebVTT [lines] (after the header) into [out].
void collectVttCss(List<String> lines, List<VttCssRule> out) {
  final n = lines.length;
  var i = 1;
  while (i < n) {
    if (isBlank(lines[i])) {
      i++;
      continue;
    }
    final s = i;
    while (i < n && !isBlank(lines[i])) {
      i++;
    }
    final first = lines[s];
    if (first.startsWith('STYLE') && (first.length == 5 || first[5] == ' ' || first[5] == '\t')) {
      parseVttCss(lines.sublist(s + 1, i).join('\n'), out);
    }
  }
}

final class _ColorEntry {
  _ColorEntry(this.font, this.color, this.background);
  final bool font;
  final int? color;
  final int? background;
}

final RegExp _fontColorAttr = RegExp(r'''color\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''', caseSensitive: false);
/// Microseconds of a WebVTT timestamp tag body `[hh:]mm:ss.ttt`, or null.
int? _parseStampTag(String t) {
  final fields = <int>[];
  var v = 0, digits = 0, i = 0;
  final n = t.length;
  for (; i < n; i++) {
    final c = t.codeUnitAt(i);
    if (c >= 0x30 && c <= 0x39) {
      v = v * 10 + (c - 0x30);
      if (++digits > 6) return null;
    } else if (c == 0x3A) {
      if (digits == 0 || fields.length == 2) return null;
      fields.add(v);
      v = 0;
      digits = 0;
    } else if (c == 0x2E || c == 0x2C) {
      if (digits != 2 && fields.isNotEmpty || digits == 0) return null;
      break;
    } else {
      return null;
    }
  }
  if (i >= n || fields.isEmpty || n - i - 1 != 3) return null;
  final sec = v;
  var ms = 0;
  for (var k = i + 1; k < n; k++) {
    final c = t.codeUnitAt(k);
    if (c < 0x30 || c > 0x39) return null;
    ms = ms * 10 + (c - 0x30);
  }
  final h = fields.length == 2 ? fields[0] : 0;
  final mi = fields.last;
  if (mi > 59 || sec > 59) return null;
  return (((h * 60 + mi) * 60 + sec) * 1000 + ms) * 1000;
}

const Map<int, String> _oneLetter = {0x62: 'b', 0x69: 'i', 0x75: 'u', 0x63: 'c', 0x76: 'v'};

bool _isNameEnd(int c) => c == 0x20 || c == 0x09 || c == 0x2E || c == 0x2F || c == 0x0A;

/// Reads raw cue [lines] with the v2 mapping (D-54); null when no text is left. [css] holds the
/// file's WebVTT `STYLE` rules.
RichCueBuild? richCueBuild(List<String> lines, Timing timing, List<VttCssRule> css) {
  final raw = lines.length == 1 ? lines[0] : lines.join('\n');
  final buf = StringBuffer();
  final runs = <StyleRun>[];
  final marks = <TimeMark>[];
  var bold = 0, italic = 0, underline = 0;
  final colors = <_ColorEntry>[];
  String? voice;
  var runStart = 0;
  var len = 0;

  var dirty = true;
  CueStyleOverride? cached;
  CueStyleOverride? style() {
    if (!dirty) return cached;
    dirty = false;
    int? color, bg;
    for (var k = colors.length - 1; k >= 0 && (color == null || bg == null); k--) {
      color ??= colors[k].color;
      bg ??= colors[k].background;
    }
    if (bold == 0 && italic == 0 && underline == 0 && color == null && bg == null) return cached = null;
    return cached = CueStyleOverride(
      bold: bold > 0 ? true : null,
      italic: italic > 0 ? true : null,
      underline: underline > 0 ? true : null,
      color: color,
      highlight: bg == null ? const Opt.inherit() : Opt.value(bg),
    );
  }

  void flush() {
    if (len > runStart) {
      final st = style();
      if (st != null) runs.add((runStart, len, st));
    }
    runStart = len;
    dirty = true;
  }

  void put(String s) {
    buf.write(s);
    len += s.length;
  }

  _ColorEntry classEntry(List<String> classes) {
    int? color, bg;
    for (final c in classes) {
      final d = _vttDefaultColors[c];
      if (d != null) color = d;
      if (c.startsWith('bg_')) {
        final b = _vttDefaultColors[c.substring(3)];
        if (b != null) bg = b;
      }
    }
    if (css.isNotEmpty) {
      final have = classes.toSet();
      for (final r in css) {
        if (have.containsAll(r.classes)) {
          if (r.color != null) color = r.color;
          if (r.background != null) bg = r.background;
        }
      }
    }
    return _ColorEntry(false, color, bg);
  }

  void tag(String t) {
    if (t.isEmpty) return;
    if (t.codeUnitAt(0) == 0x2F) {
      var p = 1;
      while (p < t.length && !_isNameEnd(t.codeUnitAt(p))) {
        p++;
      }
      switch (t.substring(1, p).toLowerCase()) {
        case 'b':
          flush();
          if (bold > 0) bold--;
        case 'i':
          flush();
          if (italic > 0) italic--;
        case 'u':
          flush();
          if (underline > 0) underline--;
        case 'c':
          final at = colors.lastIndexWhere((e) => !e.font);
          if (at >= 0) {
            flush();
            colors.removeAt(at);
          }
        case 'font':
          final at = colors.lastIndexWhere((e) => e.font);
          if (at >= 0) {
            flush();
            colors.removeAt(at);
          }
      }
      return;
    }
    final c0 = t.codeUnitAt(0);
    if (c0 >= 0x30 && c0 <= 0x39) {
      final us = _parseStampTag(t);
      if (us != null) marks.add((len, us - timing.startUs));
      return;
    }
    var p = 0;
    while (p < t.length && !_isNameEnd(t.codeUnitAt(p))) {
      p++;
    }
    final name = p == 1 ? _oneLetter[c0 | 0x20] ?? '' : t.substring(0, p).toLowerCase();
    switch (name) {
      case 'b':
        flush();
        bold++;
      case 'i':
        flush();
        italic++;
      case 'u':
        flush();
        underline++;
      case 'c':
        var q = p;
        while (q < t.length && t.codeUnitAt(q) != 0x20 && t.codeUnitAt(q) != 0x09) {
          q++;
        }
        final classes = t.substring(p, q).split('.').where((c) => c.isNotEmpty).toList();
        flush();
        colors.add(classEntry(classes));
      case 'font':
        final cm = _fontColorAttr.firstMatch(t.substring(p));
        flush();
        colors.add(_ColorEntry(true, cm == null ? null : parseMarkupColor(cm[1] ?? cm[2] ?? cm[3] ?? ''), null));
      case 'v':
        if (voice == null) {
          final sp = t.indexOf(_hSpace, p);
          if (sp > 0) {
            final n = _decodeEntities(t.substring(sp + 1)).replaceAll(_spaces, ' ').trim();
            if (n.isNotEmpty) voice = n;
          }
        }
    }
  }

  final n = raw.length;
  var i = 0;
  while (i < n) {
    final c = raw.codeUnitAt(i);
    if (c == 0x3C) {
      final j = raw.indexOf('>', i + 1);
      final k = raw.indexOf('<', i + 1);
      if (j > 0 && (k < 0 || k > j)) {
        tag(raw.substring(i + 1, j));
        i = j + 1;
        continue;
      }
    } else if (c == 0x7B && i + 1 < n && raw.codeUnitAt(i + 1) == 0x5C) {
      final j = raw.indexOf('}', i + 2);
      if (j > 0) {
        i = j + 1;
        continue;
      }
    } else if (c == 0x26) {
      final semi = raw.indexOf(';', i + 1);
      if (semi > 0 && semi - i <= 10) {
        final dec = _decodeEntity(raw.substring(i + 1, semi));
        if (dec != null) {
          final cp = dec.codeUnitAt(0);
          if (cp != _lrm && cp != _rlm) put(dec);
          i = semi + 1;
          continue;
        }
      }
    } else if (c == _lrm || c == _rlm) {
      i++;
      continue;
    }
    // Copy a run of ordinary characters at once.
    var e = i + 1;
    while (e < n) {
      final d = raw.codeUnitAt(e);
      if (d == 0x3C || d == 0x7B || d == 0x26 || d == _lrm || d == _rlm) break;
      e++;
    }
    put(raw.substring(i, e));
    i = e;
  }
  flush();
  final build = RichCueBuild(timing.startUs, timing.endUs, buf.toString(), runs, marks, voice);
  return _normalizeBuild(build) ? build : null;
}

final RegExp _hSpace = RegExp(r'[ \t]');
final RegExp _spaces = RegExp(r'\s+');
final RegExp _entityRef = RegExp(r'&([^;\s&]{1,9});');

String _decodeEntities(String s) {
  if (!s.contains('&')) return s;
  return s.replaceAllMapped(_entityRef, (m) => _decodeEntity(m[1]!) ?? m[0]!);
}

/// Trims every line of [b] and drops blank lines, remapping runs and marks; false when no text is
/// left.
bool _isEdgeSpace(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0B || c == 0x0C || c == 0x0D || c == 0x85 || c == 0xA0 || c == 0x1680 ||
    (c >= 0x2000 && c <= 0x200A) || c == 0x2028 || c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000 ||
    c == 0xFEFF;

bool _normalizeBuild(RichCueBuild b) {
  final text = b.text;
  final n = text.length;
  // Fast path: no line starts or ends with whitespace and none is empty.
  var clean = n > 0;
  for (var i = 0, ls = 0; clean && i <= n; i++) {
    if (i < n && text.codeUnitAt(i) != 0x0A) continue;
    if (i == ls || _isEdgeSpace(text.codeUnitAt(ls)) || _isEdgeSpace(text.codeUnitAt(i - 1))) clean = false;
    ls = i + 1;
  }
  if (clean) return true;
  final starts = <int>[], ends = <int>[], breaks = <int>[]; // kept trimmed ranges, raw line end
  var changed = false;
  var ls = 0;
  for (var i = 0; i <= n; i++) {
    if (i < n && text.codeUnitAt(i) != 0x0A) continue;
    final line = text.substring(ls, i);
    final tl = line.trimLeft();
    if (tl.isEmpty) {
      changed = true;
    } else {
      final s = ls + line.length - tl.length;
      final e = ls + line.trimRight().length;
      if (s != ls || e != i) changed = true;
      starts.add(s);
      ends.add(e);
      breaks.add(i);
    }
    ls = i + 1;
  }
  if (starts.isEmpty) return false;
  if (!changed) return true;
  // Kept pieces: [oldStart, oldEnd) → newStart.
  final pOld = <int>[], pEnd = <int>[], pNew = <int>[];
  final out = StringBuffer();
  var nl = 0;
  for (var k = 0; k < starts.length; k++) {
    if (k > 0) {
      pOld.add(breaks[k - 1]);
      pEnd.add(breaks[k - 1] + 1);
      pNew.add(nl);
      out.write('\n');
      nl++;
    }
    pOld.add(starts[k]);
    pEnd.add(ends[k]);
    pNew.add(nl);
    out.write(text.substring(starts[k], ends[k]));
    nl += ends[k] - starts[k];
  }
  int map(int off) {
    for (var p = 0; p < pOld.length; p++) {
      if (off < pOld[p]) return pNew[p];
      if (off <= pEnd[p]) return pNew[p] + (off - pOld[p]);
    }
    return nl;
  }

  b.text = out.toString();
  b.runs = [
    for (final (s, e, st) in b.runs)
      if (map(e) > map(s)) (map(s), map(e), st),
  ];
  b.marks = [for (final (o, t) in b.marks) (map(o), t)];
  return true;
}

final RegExp _speakerPrefix = RegExp(r"^(\p{L}[\p{L}\p{M}\p{N} .'’\-]{0,39}?)[ \t]*:[ \t]+(?=\S)", unicode: true);

/// The SRT speaker heuristic (D-54): when at least 80% of [cues] start with a `NAME: ` prefix,
/// the prefix of each such cue becomes its speaker (cues with a `<v>` voice keep theirs).
void applySpeakerPrefixes(List<RichCueBuild> cues) {
  if (cues.isEmpty) return;
  final matches = List<RegExpMatch?>.filled(cues.length, null);
  var count = 0;
  for (var k = 0; k < cues.length; k++) {
    final text = cues[k].text;
    final colon = text.indexOf(':');
    if (colon <= 0 || colon > 60) continue;
    final nl = text.indexOf('\n');
    if (nl >= 0 && nl < colon) continue;
    final m = _speakerPrefix.firstMatch(text);
    if (m != null) {
      matches[k] = m;
      count++;
    }
  }
  if (count == 0 || count * 5 < cues.length * 4) return;
  for (var k = 0; k < cues.length; k++) {
    final m = matches[k];
    final c = cues[k];
    if (m == null || c.speaker != null) continue;
    final cut = m.end;
    c
      ..speaker = m[1]!.trim()
      ..text = c.text.substring(cut)
      ..runs = [
        for (final (s, e, st) in c.runs)
          if (e > cut) (math.max(0, s - cut), e - cut, st),
      ]
      ..marks = [for (final (o, t) in c.marks) (math.max(0, o - cut), t)];
  }
}

/// UTF-16 offsets of the grapheme boundaries of [s] (`n + 1` entries).
Int32List graphemeBounds(String s) {
  final len = s.length;
  var simple = true;
  for (var i = 0; i < len; i++) {
    final c = s.codeUnitAt(i);
    if (c >= 0x300 || c == 0x0D) {
      simple = false;
      break;
    }
  }
  if (simple) {
    final out = Int32List(len + 1);
    for (var i = 0; i <= len; i++) {
      out[i] = i;
    }
    return out;
  }
  final offs = <int>[0];
  final it = s.characters.iterator;
  var off = 0;
  while (it.moveNext()) {
    off += it.current.length;
    offs.add(off);
  }
  return Int32List.fromList(offs);
}

int _floorG(Int32List b, int off) {
  var lo = 0, hi = b.length - 1;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (b[mid] <= off) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

int _ceilG(Int32List b, int off) {
  final f = _floorG(b, off);
  return b[f] == off ? f : f + 1;
}

bool _isWhiteGrapheme(String s, Int32List b, int i) {
  for (var k = b[i]; k < b[i + 1]; k++) {
    final c = s.codeUnitAt(k);
    if (!(c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xA0 || c == 0x3000 || c == 0x1680 ||
        (c >= 0x2000 && c <= 0x200A) ||
        c == 0x2028 ||
        c == 0x2029 ||
        c == 0x202F ||
        c == 0x205F ||
        c == 0xFEFF ||
        c == 0x0B ||
        c == 0x0C ||
        c == 0x85)) {
      return false;
    }
  }
  return true;
}

/// The [RichSubtitleCue] of a finished build: spans and words in graphemes.
RichSubtitleCue finishRichCue(RichCueBuild d) {
  if (d.runs.isEmpty && d.marks.isEmpty) return RichSubtitleCue(d.startUs, d.endUs, d.text, speaker: d.speaker);
  final text = d.text;
  final b = graphemeBounds(text);
  final spans = d.runs.isEmpty
      ? const <CueSpan>[]
      : normalizeCueSpans([
          for (final (s, e, st) in d.runs) CueSpan(GraphemeRange(_floorG(b, s), _ceilG(b, e)), st),
        ]);
  return RichSubtitleCue(d.startUs, d.endUs, text,
      spans: spans,
      words: d.marks.isEmpty ? const [] : _wordsFromMarks(text, b, d.marks, d.endUs - d.startUs),
      speaker: d.speaker);
}

List<CueWord> _wordsFromMarks(String text, Int32List b, List<TimeMark> marks, TimeUs duration) {
  final n = b.length - 1;
  final pos = <int>[], time = <TimeUs>[];
  for (final (o, t) in marks) {
    if (t < 0 || t > duration || (time.isNotEmpty && t <= time.last)) continue;
    pos.add(_floorG(b, o));
    time.add(t);
  }
  if (pos.isEmpty) return const [];
  if (time.first > 0) {
    var content = false;
    for (var g = 0; g < pos.first && !content; g++) {
      content = !_isWhiteGrapheme(text, b, g);
    }
    if (content) {
      pos.insert(0, 0);
      time.insert(0, 0);
    }
  }
  final out = <CueWord>[];
  for (var k = 0; k < pos.length; k++) {
    var s = pos[k];
    var e = k + 1 < pos.length ? pos[k + 1] : n;
    while (s < e && _isWhiteGrapheme(text, b, s)) {
      s++;
    }
    while (e > s && _isWhiteGrapheme(text, b, e - 1)) {
      e--;
    }
    final t0 = time[k], t1 = k + 1 < time.length ? time[k + 1] : duration;
    if (s < e && t0 < t1) out.add(CueWord(GraphemeRange(s, e), t0, t1));
  }
  return List.unmodifiable(out);
}

// ---------------------------------------------------------------------------------------------
// v2 writer.
// ---------------------------------------------------------------------------------------------

/// v1 markup (`<i>`, `<b>`, `</i>`, `</b>`, exact) of [text] as plain text and spans.
(String, List<CueSpan>) _parseV1Markup(String text) {
  if (!text.contains('<')) return (text, const []);
  final plain = StringBuffer();
  final runs = <(int, int, CueStyleOverride)>[];
  var bold = 0, italic = 0, runStart = 0, len = 0;
  void flush() {
    if (len > runStart && (bold > 0 || italic > 0)) {
      runs.add((runStart, len, CueStyleOverride(bold: bold > 0 ? true : null, italic: italic > 0 ? true : null)));
    }
    runStart = len;
  }

  var i = 0;
  while (i < text.length) {
    final m = text.codeUnitAt(i) == 0x3C ? _markup(text, i) : null;
    if (m != null) {
      flush();
      final (closing, name) = m;
      if (name == 'b') {
        bold = closing ? math.max(0, bold - 1) : bold + 1;
      } else {
        italic = closing ? math.max(0, italic - 1) : italic + 1;
      }
      i += closing ? 4 : 3;
      continue;
    }
    plain.writeCharCode(text.codeUnitAt(i));
    len++;
    i++;
  }
  flush();
  final s = plain.toString();
  if (runs.isEmpty) return (s, const []);
  final b = graphemeBounds(s);
  return (
    s,
    normalizeCueSpans([for (final (a, e, st) in runs) CueSpan(GraphemeRange(_floorG(b, a), _ceilG(b, e)), st)]),
  );
}

/// The tag keys of a grapheme's style in canonical order: `b`, `i`, `u`, then `font:#RRGGBB` (SRT)
/// or `c:dvN` (VTT).
List<String> _styleKeys(CueStyleOverride? st, {required bool styling, required bool vtt, VttStyleClasses? classes}) {
  if (st == null) return const [];
  final keys = <String>[
    if (st.bold == true) 'b',
    if (st.italic == true) 'i',
    if (styling && st.underline == true) 'u',
  ];
  if (styling) {
    if (!vtt && st.color != null) {
      final c = st.color!;
      keys.add('font:#${_hex2((c >> 16) & 0xFF)}${_hex2((c >> 8) & 0xFF)}${_hex2(c & 0xFF)}');
    } else if (vtt && classes != null) {
      final hl = st.highlight.valueOrNull;
      if (st.color != null || hl != null) keys.add('c:${classes.classFor(color: st.color, background: hl)}');
    }
  }
  return keys;
}

String _hex2(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();

String _openTag(String key) => key.startsWith('font:')
    ? '<font color="${key.substring(5)}">'
    : key.startsWith('c:')
        ? '<c.${key.substring(2)}>'
        : '<$key>';

String _closeTag(String key) => key.startsWith('font:') ? '</font>' : (key.startsWith('c:') ? '</c>' : '</$key>');

/// Writes the graphemes [seq] with the tags of [keysAt] properly nested: open tags stay open while
/// they still apply, and new tags open outermost-first by how far they reach (ties in canonical
/// order). [extraAt] holds verbatim tags written before position k (k = seq.length: at the end).
String _emitTagged(
  List<int> seq,
  List<List<String>> keysAt,
  Map<int, List<String>> extraAt,
  void Function(StringBuffer out, int g) writeGrapheme,
) {
  final out = StringBuffer();
  final stack = <String>[];
  final k = seq.length;
  for (var p = 0; p <= k; p++) {
    final want = p < k ? keysAt[p] : const <String>[];
    var keep = 0;
    while (keep < stack.length && want.contains(stack[keep])) {
      keep++;
    }
    while (stack.length > keep) {
      out.write(_closeTag(stack.removeLast()));
    }
    final extra = extraAt[p];
    if (extra != null) extra.forEach(out.write);
    if (p == k) break;
    if (want.length > stack.length) {
      final open = [
        for (final key in want)
          if (!stack.contains(key)) key,
      ];
      if (open.length > 1) {
        int reach(String key) {
          var j = p + 1;
          while (j < k && keysAt[j].contains(key)) {
            j++;
          }
          return j;
        }

        final r = {for (final key in open) key: reach(key)};
        open.sort((a, c) {
          final d = r[c]!.compareTo(r[a]!);
          return d != 0 ? d : want.indexOf(a).compareTo(want.indexOf(c));
        });
      }
      for (final key in open) {
        stack.add(key);
        out.write(_openTag(key));
      }
    }
    writeGrapheme(out, seq[p]);
  }
  return out.toString();
}

/// Per grapheme of [text] (n entries), the style of [spans] at it, or null.
List<CueStyleOverride?> _styleAt(int n, List<CueSpan> spans) {
  final out = List<CueStyleOverride?>.filled(n, null);
  for (final s in normalizeCueSpans(spans)) {
    for (var g = math.max(0, s.range.start); g < math.min(n, s.range.end); g++) {
      out[g] = s.style;
    }
  }
  return out;
}

/// [text] with [spans] as v1 markup (`<b>`/`<i>` only, nothing escaped).
String _emitV1Markup(String text, List<CueSpan> spans) {
  if (spans.isEmpty) return text;
  final b = graphemeBounds(text);
  final n = b.length - 1;
  final st = _styleAt(n, spans);
  final seq = List<int>.generate(n, (i) => i);
  final keys = [for (var g = 0; g < n; g++) _styleKeys(st[g], styling: false, vtt: false)];
  return _emitTagged(seq, keys, const {}, (out, g) => out.write(text.substring(b[g], b[g + 1])));
}

bool _isNewlineGrapheme(String s, Int32List b, int g) {
  final c = s.codeUnitAt(b[g]);
  return c == 0x0A || c == 0x0D;
}

/// The cue body of [c] with styling and/or karaoke tags (D-54), lines trimmed and blank lines
/// dropped; '' when no text is left. [absStart] is the shifted cue start.
String _richBody(RichSubtitleCue c, {required bool vtt, required bool styling, required bool karaoke,
    VttStyleClasses? classes, required TimeUs absStart}) {
  final text = c.text;
  final b = graphemeBounds(text);
  final n = b.length - 1;
  // Kept graphemes: trimmed non-blank lines joined by the line break that ended the previous one.
  final seq = <int>[];
  var ls = 0;
  var prevBreak = -1;
  for (var g = 0; g <= n; g++) {
    if (g < n && !_isNewlineGrapheme(text, b, g)) continue;
    var s = ls, e = g;
    while (s < e && _isWhiteGrapheme(text, b, s)) {
      s++;
    }
    while (e > s && _isWhiteGrapheme(text, b, e - 1)) {
      e--;
    }
    if (s < e) {
      if (prevBreak >= 0) seq.add(prevBreak);
      for (var k = s; k < e; k++) {
        seq.add(k);
      }
      prevBreak = g < n ? g : -1;
    }
    ls = g + 1;
  }
  if (seq.isEmpty) return '';
  final st = _styleAt(n, c.spans);
  final keys = [for (final g in seq) _styleKeys(st[g], styling: styling, vtt: vtt, classes: classes)];
  final extra = <int, List<String>>{};
  if (karaoke && absStart >= 0) {
    int at(int p) {
      var lo = 0, hi = seq.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (seq[mid] < p) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return lo;
    }

    final dur = c.endUs - c.startUs;
    final words = <CueWord>[];
    var prevG = 0, prevT = 0;
    for (final w in [...c.words]..sort((a, z) => a.range.compareTo(z.range))) {
      if (w.range.isEmpty || w.range.start < prevG || w.range.end > n) continue;
      if (w.start < prevT || w.end <= w.start || w.end > dur) continue;
      words.add(w);
      prevG = w.range.end;
      prevT = w.end;
    }
    final tags = <(int, TimeUs)>[];
    for (var k = 0; k < words.length; k++) {
      final w = words[k];
      tags.add((w.range.start, w.start));
      final next = k + 1 < words.length ? words[k + 1].start : dur;
      if (w.end != next) tags.add((w.range.end, w.end));
    }
    if (tags.length > 1 && tags.first.$2 == 0) {
      var lead = false;
      for (var g = 0; g < words.first.range.start && !lead; g++) {
        lead = !_isWhiteGrapheme(text, b, g);
      }
      if (!lead) tags.removeAt(0);
    }
    for (final (g, t) in tags) {
      (extra[at(g)] ??= []).add('<${formatStamp(absStart + t, '.')}>');
    }
  }
  return _emitTagged(seq, keys, extra, (out, g) {
    if (_isNewlineGrapheme(text, b, g)) {
      out.write('\n');
      return;
    }
    for (var o = b[g]; o < b[g + 1]; o++) {
      final ch = text.codeUnitAt(o);
      if (ch == 0x3C) {
        out.write('&lt;');
      } else if (ch == 0x26) {
        out.write(vtt || _entityLike.matchAsPrefix(text, o) != null ? '&amp;' : '&');
      } else if (ch == 0x3E && (vtt || (o >= 2 && text.startsWith('--', o - 2)))) {
        out.write('&gt;');
      } else if (ch == 0x7B && o + 1 < text.length && text.codeUnitAt(o + 1) == 0x5C) {
        out.write('&#123;');
      } else {
        out.writeCharCode(ch);
      }
    }
  });
}

final RegExp _anyTag = RegExp(r'<[^<>]*>');

bool _lineIsRtl(String line) {
  final visible = line.replaceAll(_anyTag, '').replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&');
  return resolveTextDirection(visible) == TextDirectionHint.rtl;
}

String _escapeName(String name, {required bool vtt}) {
  final s = name.replaceAll(_spaces, ' ').trim();
  final out = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c == 0x3C) {
      out.write('&lt;');
    } else if (c == 0x26) {
      out.write('&amp;');
    } else if (c == 0x3E && vtt) {
      out.write('&gt;');
    } else if (c != _lrm && c != _rlm) {
      out.writeCharCode(c);
    }
  }
  return out.toString();
}

/// The written body of rich cue [c] per resolved options [o] (D-54), or '' to skip the cue.
String richCueBody(RichSubtitleCue c, SubtitleFileOptions o,
    {required bool vtt, VttStyleClasses? classes, required TimeUs absStart}) {
  final karaoke = vtt && o.karaokeTimings && c.words.isNotEmpty;
  final body = !o.keepStyling && !karaoke
      ? escapeCueText(_emitV1Markup(c.text, c.spans), vtt: vtt)
      : _richBody(c, vtt: vtt, styling: o.keepStyling, karaoke: karaoke, classes: classes, absStart: absStart);
  if (body.isEmpty) return '';
  final rtl = o.rtlMarks ?? false;
  final name = (o.speakerNames ?? false) && c.speaker != null ? _escapeName(c.speaker!, vtt: vtt) : '';
  if (!rtl && name.isEmpty) return body;
  final lines = body.split('\n');
  if (rtl) {
    for (var k = 0; k < lines.length; k++) {
      if (_lineIsRtl(lines[k])) lines[k] = '‏${lines[k]}';
    }
  }
  if (name.isNotEmpty) {
    if (vtt) {
      lines[0] = '<v $name>${lines[0]}';
      lines[lines.length - 1] = '${lines.last}</v>';
    } else {
      final l0 = lines[0];
      lines[0] = l0.startsWith('‏') ? '‏$name: ${l0.substring(1)}' : '$name: $l0';
    }
  }
  return lines.join('\n');
}
