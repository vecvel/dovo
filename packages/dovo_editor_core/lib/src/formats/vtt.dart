// OWNER: CORE-20
// EXTENDED: AIS-07 (rich reading and writing, D-54: STYLE classes, voices, timestamp tags)
//
// WebVTT reader/writer (ARCH §10.1). Requires the WEBVTT header, skips NOTE/STYLE/REGION blocks,
// ignores cue settings, decodes entities, keeps balanced <i>/<b> and strips other tags.

import 'package:dovo_render/plan.dart' show SubtitleFileOptions;

import '../eval/cue_text_ops.dart' show VttStyleClasses;

import 'subtitle_codec.dart';

bool _isBlockKeyword(String line, String kw) =>
    line.startsWith(kw) && (line.length == kw.length || line[kw.length] == ' ' || line[kw.length] == '\t');

/// Reads WebVTT [lines] into [acc].
void parseVtt(List<String> lines, ParseAccumulator acc) {
  if (lines.isEmpty || !isVttHeader(lines[0])) {
    acc.issues.add(const SubtitleIssue(1, SubtitleIssueKind.missingHeader));
    return;
  }
  collectVttCss(lines, acc.css);
  final n = lines.length;
  var i = 1;
  while (i < n && !isBlank(lines[i])) {
    i++; // header block
  }
  while (i < n) {
    if (isBlank(lines[i])) {
      i++;
      continue;
    }
    final s = i;
    var e = s;
    while (e < n && !isBlank(lines[e])) {
      e++;
    }
    i = e;
    final first = lines[s];
    if (_isBlockKeyword(first, 'NOTE') || _isBlockKeyword(first, 'STYLE') || _isBlockKeyword(first, 'REGION')) {
      continue;
    }
    int t;
    if (first.contains('-->')) {
      t = s;
    } else if (s + 1 < e && lines[s + 1].contains('-->')) {
      t = s + 1;
    } else {
      acc.issues.add(SubtitleIssue(s + 1, SubtitleIssueKind.noTiming));
      continue;
    }
    final timing = parseTiming(lines[t]);
    if (timing == null) {
      acc.issues.add(SubtitleIssue(t + 1, SubtitleIssueKind.invalidTiming));
      continue;
    }
    if (timing.endUs < timing.startUs) {
      acc.issues.add(SubtitleIssue(t + 1, SubtitleIssueKind.endBeforeStart));
      continue;
    }
    final clean = cleanCueText(lines.sublist(t + 1, e), acc);
    if (clean.isEmpty) {
      acc.issues.add(SubtitleIssue(t + 1, SubtitleIssueKind.emptyText));
      continue;
    }
    if (timing.hasSettings) acc.ignoredSettings++;
    acc.cues.add(SubtitleCueData(timing.startUs, timing.endUs, clean));
    final rich = richCueBuild(lines.sublist(t + 1, e), timing, acc.css);
    if (rich != null) acc.rich.add(rich);
  }
}

/// Writes [cues] as WebVTT text (LF line endings).
String writeVtt(List<SubtitleCueData> cues, int offset) {
  final sb = StringBuffer('WEBVTT\n\n');
  for (final c in cues) {
    final end = c.endUs + offset;
    if (end <= 0 && offset != 0) continue;
    final text = escapeCueText(c.text, vtt: true);
    if (text.isEmpty) continue;
    var start = c.startUs + offset;
    if (start < 0) start = 0;
    sb
      ..write(formatStamp(start, '.'))
      ..write(' --> ')
      ..write(formatStamp(end < 0 ? 0 : end, '.'))
      ..write('\n')
      ..write(text)
      ..write('\n\n');
  }
  return sb.toString();
}

/// Writes rich [cues] as WebVTT text per resolved options [o] (D-54): a `STYLE` block declaring
/// the colour classes when styling is kept, then the cues as [writeVtt].
String writeVttRich(List<RichSubtitleCue> cues, int offset, SubtitleFileOptions o) {
  final classes = o.keepStyling ? VttStyleClasses() : null;
  final body = StringBuffer();
  for (final c in cues) {
    final end = c.endUs + offset;
    if (end <= 0 && offset != 0) continue;
    final text = richCueBody(c, o, vtt: true, classes: classes, absStart: c.startUs + offset);
    if (text.isEmpty) continue;
    var start = c.startUs + offset;
    if (start < 0) start = 0;
    body
      ..write(formatStamp(start, '.'))
      ..write(' --> ')
      ..write(formatStamp(end < 0 ? 0 : end, '.'))
      ..write('\n')
      ..write(text)
      ..write('\n\n');
  }
  final sb = StringBuffer('WEBVTT\n\n');
  if (classes != null && !classes.isEmpty) {
    sb
      ..write(classes.styleBlock)
      ..write('\n');
  }
  sb.write(body);
  return sb.toString();
}
