// OWNER: AIS-22
//
// Font-file tables for tool/fetch_fonts.dart (AI_STUDIO_PLAN AIS-22, D-60): the scripts a font
// supports, read from its Unicode `cmap`, for the generated `bundledFontScripts` table that
// FontCatalog v2 (danaview_editor) carries per entry.
//
// The rule is the one of danaview_editor_core's `inspectSfnt` (AIS-23, D-61): a script counts as
// supported when the font maps at least the given number of the script's core letters. Script
// names are `FontScript` enum names. This package is assets-only and cannot depend on the core
// package, so the rule is repeated here;
// danaview_editor/test/text/font_catalog_v2/font_catalog_v2_test.dart checks that the generated
// table equals `inspectSfnt(...).scripts` for every bundled file, so the two cannot drift.

import 'dart:typed_data';

/// Core letters per script (`FontScript` name -> inclusive code point ranges, count needed).
const Map<String, (List<(int, int)>, int)> scriptCores = {
  'latin': ([(0x41, 0x5A), (0x61, 0x7A)], 52),
  'greek': ([(0x391, 0x3A9), (0x3B1, 0x3C9)], 40),
  'cyrillic': ([(0x410, 0x44F)], 60),
  'armenian': ([(0x531, 0x556), (0x561, 0x586)], 60),
  'hebrew': ([(0x5D0, 0x5EA)], 27),
  'arabic': ([(0x621, 0x64A)], 36),
  'devanagari': ([(0x905, 0x939)], 40),
  'bengali': ([(0x985, 0x9B9)], 30),
  'gurmukhi': ([(0xA05, 0xA39)], 25),
  'gujarati': ([(0xA85, 0xAB9)], 30),
  'oriya': ([(0xB05, 0xB39)], 30),
  'tamil': ([(0xB85, 0xBB9)], 18),
  'telugu': ([(0xC05, 0xC39)], 30),
  'kannada': ([(0xC85, 0xCB9)], 30),
  'malayalam': ([(0xD05, 0xD39)], 30),
  'sinhala': ([(0xD85, 0xDC6)], 30),
  'thai': ([(0xE01, 0xE2E)], 40),
  'lao': ([(0xE81, 0xEAE)], 20),
  'tibetan': ([(0xF40, 0xF6C)], 30),
  'myanmar': ([(0x1000, 0x102A)], 30),
  'georgian': ([(0x10D0, 0x10F0)], 30),
  'ethiopic': ([(0x1200, 0x137C)], 200),
  'khmer': ([(0x1780, 0x17B3)], 30),
  'hangul': ([(0xAC00, 0xD7A3)], 1000),
  'kana': ([(0x3041, 0x3096), (0x30A1, 0x30FA)], 100),
  'han': ([(0x4E00, 0x9FFF)], 1000),
};

/// The scripts (in [scriptCores] order) a TrueType/OpenType font supports.
List<String> scriptsOf(Uint8List bytes) {
  final coverage = unicodeCoverage(bytes);
  return [
    for (final MapEntry(key: script, value: (cores, need)) in scriptCores.entries)
      if (_covered(coverage, cores) >= need) script,
  ];
}

int _covered(Set<int> coverage, List<(int, int)> cores) {
  var n = 0;
  for (final (a, b) in cores) {
    for (var c = a; c <= b; c++) {
      if (coverage.contains(c)) n++;
    }
  }
  return n;
}

/// The code points the font's best Unicode `cmap` subtable (format 12 or 4) maps to a real glyph.
Set<int> unicodeCoverage(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final numTables = data.getUint16(4);
  int? cmap;
  int glyphCount = 0xFFFF;
  for (var i = 0; i < numTables; i++) {
    final rec = 12 + 16 * i;
    final tag = String.fromCharCodes(bytes, rec, rec + 4);
    if (tag == 'cmap') cmap = data.getUint32(rec + 8);
    if (tag == 'maxp') glyphCount = data.getUint16(data.getUint32(rec + 8) + 4);
  }
  if (cmap == null) return const {};
  final n = data.getUint16(cmap + 2);
  int? best;
  var bestRank = 99;
  for (var i = 0; i < n; i++) {
    final r = cmap + 4 + 8 * i;
    final platform = data.getUint16(r), encoding = data.getUint16(r + 2);
    final sub = cmap + data.getUint32(r + 4);
    final format = data.getUint16(sub);
    final rank = switch ((platform, encoding, format)) {
      (3, 10, 12) => 0,
      (0, 4 || 6, 12) => 1,
      (0, _, 12) => 2,
      (3, 1, 4) => 3,
      (0, _, 4) => 4,
      (3, 0, 4) => 5,
      _ => -1,
    };
    if (rank >= 0 && rank < bestRank) {
      bestRank = rank;
      best = sub;
    }
  }
  if (best == null) return const {};
  final out = <int>{};
  if (data.getUint16(best) == 12) {
    final groups = data.getUint32(best + 12);
    for (var i = 0; i < groups; i++) {
      final g = best + 16 + 12 * i;
      final first = data.getUint32(g), last = data.getUint32(g + 4), glyph = data.getUint32(g + 8);
      for (var c = first; c <= last && c <= 0x10FFFF; c++) {
        final id = glyph + (c - first);
        if (id != 0 && id < glyphCount) out.add(c);
      }
    }
    return out;
  }
  final segX2 = data.getUint16(best + 6);
  final ends = best + 14, starts = ends + segX2 + 2, deltas = starts + segX2, rangeOffsets = deltas + segX2;
  for (var s = 0; s < segX2 ~/ 2; s++) {
    final last = data.getUint16(ends + 2 * s), first = data.getUint16(starts + 2 * s);
    final delta = data.getUint16(deltas + 2 * s);
    final roAt = rangeOffsets + 2 * s;
    final ro = data.getUint16(roAt);
    for (var c = first; c <= last && c != 0xFFFF; c++) {
      var g = 0;
      if (ro == 0) {
        g = (c + delta) & 0xFFFF;
      } else {
        g = data.getUint16(roAt + ro + 2 * (c - first));
        if (g != 0) g = (g + delta) & 0xFFFF;
      }
      if (g != 0 && g < glyphCount) out.add(c);
    }
  }
  return out;
}
