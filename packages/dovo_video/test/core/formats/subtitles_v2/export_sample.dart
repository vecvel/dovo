// AIS-07: the rich cue set behind the export fixtures (test/core/fixtures/subtitles_v2/export_*).

import 'package:dovo_video/core/formats.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';

CueSpan _s(int s, int e, CueStyleOverride st) => CueSpan(GraphemeRange(s, e), st);
CueWord _w(int s, int e, int t0Ms, int t1Ms) => CueWord(GraphemeRange(s, e), t0Ms * 1000, t1Ms * 1000);

/// The option sets with an export fixture each, by file-name stem.
const Map<String, SubtitleFileOptions> exportOptionSets = {
  'v1': SubtitleFileOptions.v1,
  'styling': SubtitleFileOptions(speakerNames: false, rtlMarks: false),
  'speakers': SubtitleFileOptions(keepStyling: false, speakerNames: true, rtlMarks: false),
  'karaoke': SubtitleFileOptions(keepStyling: false, speakerNames: false, karaokeTimings: true, rtlMarks: false),
  'rtl': SubtitleFileOptions(keepStyling: false, speakerNames: false, rtlMarks: true),
  'all': SubtitleFileOptions.all,
};

/// Styles, speakers, karaoke words, RTL, emoji and characters that need escaping.
final List<RichSubtitleCue> exportSample = [
  RichSubtitleCue(1000000, 3000000, 'Bold italic under red',
      spans: [
        _s(0, 4, const CueStyleOverride(bold: true)),
        _s(5, 11, const CueStyleOverride(italic: true, strike: true)),
        _s(12, 17, const CueStyleOverride(underline: true)),
        _s(18, 21, const CueStyleOverride(color: 0xFFFF0000, highlight: Opt.value(0x80000000))),
      ],
      words: [_w(0, 4, 0, 400), _w(5, 11, 400, 900), _w(12, 17, 1000, 1500), _w(18, 21, 1500, 2000)],
      speaker: 'Anna'),
  RichSubtitleCue(3500000, 5000000, 'Two <lines> & "more"\nsecond --> line',
      spans: [_s(0, 25, const CueStyleOverride(bold: true)), _s(25, 31, const CueStyleOverride(color: 0xFF00FF00))],
      speaker: 'Bob Smith'),
  const RichSubtitleCue(5000000, 6500000, 'שלום עולם\nhello',
      spans: [CueSpan(GraphemeRange(5, 9), CueStyleOverride(italic: true))], speaker: 'דנה'),
  RichSubtitleCue(7000000, 9000000, 'I love this 😍 👨‍👩‍👧‍👦',
      spans: [_s(12, 13, const CueStyleOverride(highlight: Opt.value(0xFFFFFF00)))],
      words: [_w(0, 1, 0, 300), _w(2, 6, 300, 800), _w(7, 11, 800, 1200), _w(12, 13, 1200, 1600), _w(14, 15, 1700, 1900)]),
  const RichSubtitleCue(10000000, 11000000, 'plain AT&T &amp; {\\an8}'),
];
