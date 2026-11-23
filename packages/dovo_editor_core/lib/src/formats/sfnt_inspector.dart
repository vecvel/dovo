// OWNER: AIS-23
//
// sfnt (TrueType / OpenType) inspector for imported fonts (AI_STUDIO_PLAN D-61). Pure Dart: it
// reads bytes only, never a path, and never throws for bad input. Every problem is returned as data
// ([SfntRejected] with an [SfntError]), so the import flow (AIS-25) can show the matching copy.
//
// Checks, in order (the first failure wins):
//   1. size: at most [maxFontFileBytes] (30 MB);
//   2. magic: `0x00010000`, `OTTO` or `true`; `ttcf` (collections), `wOFF` and `wOF2` are rejected
//      with their own codes; anything else is not an sfnt;
//   3. the table directory and every table lie inside the file (no duplicate tags);
//   4. every table checksum matches, except `head`'s: Apple's own shipping fonts and several
//      common tools write a `head` checksum that matches no formula (checked on macOS 27 system
//      fonts), and `head` is validated field by field in step 6 instead;
//   5. the required tables exist: `cmap`, `head`, `name`, `hhea`, `hmtx`, `maxp`, and outlines
//      (`glyf` + `loca`, or `CFF ` / `CFF2`);
//   6. `head` (magic number), `maxp` (glyph count), `hhea`/`hmtx` (metric counts) and `loca`
//      (length for the glyph count) are consistent;
//   7. family and style names from `name` (typographic names 16/17 first, then 1/2; English
//      first: Windows en-US, Mac English, Unicode platform, other Windows, other Mac);
//   8. a Unicode `cmap` subtable (format 4 or 12) whose coverage gives the supported scripts;
//   9. `OS/2` (optional, as in some Apple fonts): weight class, `fsType` embedding bits, italic.
// The whole-file `checkSumAdjustment` is not checked: trailing padding written by many tools breaks
// it without harming the font. The final check of D-61, a successful `ui.loadFontFromList`, needs
// Flutter and is done by the import flow (AIS-25) through `FontLibraryStore.importFile(canLoad:)`.
//
// Privacy (rule 30): errors carry only codes and table tags, never names or bytes of the font.

import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Largest font file accepted (D-61).
const int maxFontFileBytes = 30 * 1024 * 1024;

/// Most characters kept of a family or style name.
const int maxFontNameLength = 128;

/// The glyph outline technology of a font.
enum SfntOutlines {
  /// `glyf` + `loca` (TrueType).
  trueType,

  /// `CFF ` (OpenType PostScript outlines).
  cff,

  /// `CFF2` (OpenType variable PostScript outlines).
  cff2,
}

/// Scripts a font can be filtered by (U16 script chips). A script counts as supported when the
/// font's `cmap` maps enough of the script's core letters (see [SfntInfo.scripts]).
enum FontScript {
  /// Basic Latin letters.
  latin,

  /// Greek.
  greek,

  /// Cyrillic.
  cyrillic,

  /// Armenian.
  armenian,

  /// Hebrew.
  hebrew,

  /// Arabic.
  arabic,

  /// Devanagari.
  devanagari,

  /// Bengali.
  bengali,

  /// Gurmukhi.
  gurmukhi,

  /// Gujarati.
  gujarati,

  /// Oriya.
  oriya,

  /// Tamil.
  tamil,

  /// Telugu.
  telugu,

  /// Kannada.
  kannada,

  /// Malayalam.
  malayalam,

  /// Sinhala.
  sinhala,

  /// Thai.
  thai,

  /// Lao.
  lao,

  /// Tibetan.
  tibetan,

  /// Myanmar.
  myanmar,

  /// Georgian.
  georgian,

  /// Ethiopic.
  ethiopic,

  /// Khmer.
  khmer,

  /// Hangul syllables.
  hangul,

  /// Hiragana and katakana.
  kana,

  /// CJK unified ideographs.
  han,
}

/// Why a file was rejected.
enum SfntErrorCode {
  /// Larger than [maxFontFileBytes].
  tooLarge,

  /// The file ends before its header, table directory or a table ([SfntError.table] names it).
  truncated,

  /// A TrueType/OpenType collection (`ttcf`); only single faces are supported.
  fontCollection,

  /// A WOFF web font.
  woff,

  /// A WOFF2 web font.
  woff2,

  /// Not an sfnt font at all.
  notSfnt,

  /// The table directory is malformed (no tables, too many, duplicates).
  badTableDirectory,

  /// A table's checksum does not match ([SfntError.table] names it).
  badChecksum,

  /// A required table is missing ([SfntError.table] names it).
  missingTable,

  /// A table's contents are malformed ([SfntError.table] names it).
  badTable,

  /// The `name` table has no usable family name.
  missingFamilyName,

  /// No Unicode `cmap` subtable of a supported format (4 or 12).
  noUnicodeCmap,
}

/// A rejection reason: a code and, where it applies, the four-character table tag.
@immutable
final class SfntError {
  /// Creates an error.
  const SfntError(this.code, [this.table]);

  /// What is wrong.
  final SfntErrorCode code;

  /// The table concerned (`'head'`, `'CFF '`, …), if any.
  final String? table;

  @override
  bool operator ==(Object other) => other is SfntError && other.code == code && other.table == table;

  @override
  int get hashCode => Object.hash(code, table);

  @override
  String toString() => 'SfntError(${code.name}${table == null ? '' : ' $table'})';
}

/// What the inspector learned about an accepted font.
@immutable
final class SfntInfo {
  /// Creates info. [scripts] is stored as an unmodifiable set.
  SfntInfo({
    required this.family,
    required this.style,
    required this.weightClass,
    required this.italic,
    required Set<FontScript> scripts,
    required this.fsType,
    required this.glyphCount,
    required this.outlines,
  }) : scripts = Set.unmodifiable(scripts);

  /// Family name (typographic family when present).
  final String family;

  /// Style name ("Regular", "Bold Italic", …).
  final String style;

  /// `OS/2.usWeightClass`, 1..1000 (400 when unknown, 700 for a bold `head.macStyle` without OS/2).
  final int weightClass;

  /// Italic or oblique.
  final bool italic;

  /// Supported scripts.
  final Set<FontScript> scripts;

  /// `OS/2.fsType` embedding bits (0 when there is no `OS/2`).
  final int fsType;

  /// `maxp.numGlyphs`.
  final int glyphCount;

  /// Outline technology.
  final SfntOutlines outlines;

  /// `fsType` bit 1: Restricted License embedding.
  bool get restrictedLicense => fsType & 0x0002 != 0;

  /// `fsType` bit 9: bitmap embedding only.
  bool get bitmapEmbeddingOnly => fsType & 0x0200 != 0;

  /// Whether the licence restricts embedding (D-61's stronger reminder line).
  bool get embeddingRestricted => restrictedLicense || bitmapEmbeddingOnly;

  /// The file extension the font is stored under: `otf` for PostScript outlines, else `ttf`.
  String get fileExtension => outlines == SfntOutlines.trueType ? 'ttf' : 'otf';

  /// JSON form (font library index).
  Map<String, Object?> toJson() => {
        'family': family,
        'style': style,
        'weight': weightClass,
        'italic': italic,
        'scripts': [for (final s in FontScript.values) if (scripts.contains(s)) s.name],
        'fsType': fsType,
        'glyphs': glyphCount,
        'outlines': outlines.name,
      };

  /// Parses [toJson]'s output; null when it is malformed. Unknown script names are skipped.
  static SfntInfo? tryFromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final family = json['family'], style = json['style'], weight = json['weight'], italic = json['italic'];
    final scripts = json['scripts'], fsType = json['fsType'], glyphs = json['glyphs'], outlines = json['outlines'];
    if (family is! String || family.trim().isEmpty || style is! String) return null;
    if (weight is! int || weight < 1 || weight > 1000 || italic is! bool) return null;
    if (scripts is! List<Object?> || fsType is! int || fsType < 0 || fsType > 0xFFFF) return null;
    if (glyphs is! int || glyphs < 1 || glyphs > 0xFFFF || outlines is! String) return null;
    final kind = SfntOutlines.values.where((o) => o.name == outlines).firstOrNull;
    if (kind == null) return null;
    return SfntInfo(
      family: _cleanName(family),
      style: _cleanName(style).isEmpty ? 'Regular' : _cleanName(style),
      weightClass: weight,
      italic: italic,
      scripts: {
        for (final s in scripts)
          if (s is String) ...FontScript.values.where((v) => v.name == s),
      },
      fsType: fsType,
      glyphCount: glyphs,
      outlines: kind,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SfntInfo &&
      other.family == family &&
      other.style == style &&
      other.weightClass == weightClass &&
      other.italic == italic &&
      other.scripts.length == scripts.length &&
      other.scripts.containsAll(scripts) &&
      other.fsType == fsType &&
      other.glyphCount == glyphCount &&
      other.outlines == outlines;

  @override
  int get hashCode => Object.hash(family, style, weightClass, italic, Object.hashAllUnordered(scripts), fsType, glyphCount, outlines);
}

/// The result of [inspectSfnt].
@immutable
sealed class SfntInspection {
  const SfntInspection();
}

/// The font passed every check.
final class SfntAccepted extends SfntInspection {
  /// Creates the result.
  const SfntAccepted(this.info);

  /// What was learned.
  final SfntInfo info;

  @override
  bool operator ==(Object other) => other is SfntAccepted && other.info == info;

  @override
  int get hashCode => info.hashCode;
}

/// The font was rejected.
final class SfntRejected extends SfntInspection {
  /// Creates the result.
  const SfntRejected(this.error);

  /// Why.
  final SfntError error;

  @override
  bool operator ==(Object other) => other is SfntRejected && other.error == error;

  @override
  int get hashCode => error.hashCode;

  @override
  String toString() => 'SfntRejected($error)';
}

/// Inspects the bytes of a font file (see the file header). Never throws.
SfntInspection inspectSfnt(Uint8List bytes) {
  try {
    return SfntAccepted(_Inspector(bytes).run());
  } on _Fail catch (f) {
    return SfntRejected(f.error);
  } on RangeError {
    // Defensive: every read is bounds-checked first, so this means a table the checks missed.
    return const SfntRejected(SfntError(SfntErrorCode.truncated));
  }
}

// ---------------------------------------------------------------------------------------------

final class _Fail implements Exception {
  _Fail(SfntErrorCode code, [String? table]) : error = SfntError(code, table);
  final SfntError error;
}

final class _Table {
  _Table(this.tag, this.checksum, this.offset, this.length);
  final String tag;
  final int checksum, offset, length;
}

const int _maxTables = 1024;

final class _Inspector {
  _Inspector(this.bytes) : data = ByteData.sublistView(bytes);

  final Uint8List bytes;
  final ByteData data;
  final Map<String, _Table> tables = {};

  SfntInfo run() {
    if (bytes.length > maxFontFileBytes) throw _Fail(SfntErrorCode.tooLarge);
    if (bytes.length < 4) throw _Fail(bytes.isEmpty ? SfntErrorCode.notSfnt : SfntErrorCode.truncated);
    final magic = data.getUint32(0);
    switch (magic) {
      case 0x00010000 || 0x4F54544F /* OTTO */ || 0x74727565 /* true */ :
        break;
      case 0x74746366: // ttcf
        throw _Fail(SfntErrorCode.fontCollection);
      case 0x774F4646: // wOFF
        throw _Fail(SfntErrorCode.woff);
      case 0x774F4632: // wOF2
        throw _Fail(SfntErrorCode.woff2);
      default:
        throw _Fail(SfntErrorCode.notSfnt);
    }
    _readDirectory();
    _verifyChecksums();
    for (final tag in const ['cmap', 'head', 'name', 'hhea', 'hmtx', 'maxp']) {
      if (!tables.containsKey(tag)) throw _Fail(SfntErrorCode.missingTable, tag);
    }
    final SfntOutlines outlines;
    if (tables.containsKey('glyf') || tables.containsKey('loca')) {
      if (!tables.containsKey('glyf')) throw _Fail(SfntErrorCode.missingTable, 'glyf');
      if (!tables.containsKey('loca')) throw _Fail(SfntErrorCode.missingTable, 'loca');
      outlines = SfntOutlines.trueType;
    } else if (tables.containsKey('CFF ')) {
      outlines = SfntOutlines.cff;
    } else if (tables.containsKey('CFF2')) {
      outlines = SfntOutlines.cff2;
    } else {
      throw _Fail(SfntErrorCode.missingTable, 'glyf');
    }

    final head = _head();
    final glyphCount = _maxp();
    _metrics(glyphCount);
    if (outlines == SfntOutlines.trueType) _loca(glyphCount, head.longLoca);
    final names = _names();
    final coverage = _cmap(glyphCount);
    final os2 = _os2();

    final weight = os2?.weight ?? (head.bold ? 700 : 400);
    return SfntInfo(
      family: names.family,
      style: names.style,
      weightClass: weight,
      italic: (os2?.italic ?? false) || head.italic,
      scripts: _scriptsOf(coverage),
      fsType: os2?.fsType ?? 0,
      glyphCount: glyphCount,
      outlines: outlines,
    );
  }

  // ----------------------------------------------------------------- directory and checksums

  void _readDirectory() {
    if (bytes.length < 12) throw _Fail(SfntErrorCode.truncated);
    final numTables = data.getUint16(4);
    if (numTables == 0 || numTables > _maxTables) throw _Fail(SfntErrorCode.badTableDirectory);
    if (12 + 16 * numTables > bytes.length) throw _Fail(SfntErrorCode.truncated);
    for (var i = 0; i < numTables; i++) {
      final at = 12 + 16 * i;
      final tag = String.fromCharCodes(bytes, at, at + 4);
      final checksum = data.getUint32(at + 4);
      final offset = data.getUint32(at + 8);
      final length = data.getUint32(at + 12);
      if (tables.containsKey(tag)) throw _Fail(SfntErrorCode.badTableDirectory, _printable(tag));
      if (offset + length > bytes.length) throw _Fail(SfntErrorCode.truncated, _printable(tag));
      if (length > 0 && offset < 12 + 16 * numTables) throw _Fail(SfntErrorCode.badTableDirectory, _printable(tag));
      tables[tag] = _Table(tag, checksum, offset, length);
    }
  }

  void _verifyChecksums() {
    for (final t in tables.values) {
      if (t.tag == 'head') continue; // see the file header, step 4
      var sum = 0;
      final end = t.offset + t.length;
      var i = t.offset;
      for (; i + 4 <= end; i += 4) {
        sum = (sum + data.getUint32(i)) & 0xFFFFFFFF;
      }
      if (i < end) {
        var last = 0;
        for (var k = 0; k < 4; k++) {
          last = (last << 8) | (i + k < end ? bytes[i + k] : 0);
        }
        sum = (sum + last) & 0xFFFFFFFF;
      }
      if (sum != t.checksum) throw _Fail(SfntErrorCode.badChecksum, _printable(t.tag));
    }
  }

  // ----------------------------------------------------------------- fixed tables

  ({bool longLoca, bool bold, bool italic}) _head() {
    final t = tables['head']!;
    if (t.length < 54 || data.getUint32(t.offset + 12) != 0x5F0F3CF5) throw _Fail(SfntErrorCode.badTable, 'head');
    final macStyle = data.getUint16(t.offset + 44);
    final locFormat = data.getInt16(t.offset + 50);
    if (locFormat != 0 && locFormat != 1) throw _Fail(SfntErrorCode.badTable, 'head');
    return (longLoca: locFormat == 1, bold: macStyle & 1 != 0, italic: macStyle & 2 != 0);
  }

  int _maxp() {
    final t = tables['maxp']!;
    if (t.length < 6) throw _Fail(SfntErrorCode.badTable, 'maxp');
    final n = data.getUint16(t.offset + 4);
    if (n == 0) throw _Fail(SfntErrorCode.badTable, 'maxp');
    return n;
  }

  void _metrics(int glyphCount) {
    final hhea = tables['hhea']!;
    if (hhea.length < 36) throw _Fail(SfntErrorCode.badTable, 'hhea');
    final longMetrics = data.getUint16(hhea.offset + 34);
    if (longMetrics == 0 || longMetrics > glyphCount) throw _Fail(SfntErrorCode.badTable, 'hhea');
    final hmtx = tables['hmtx']!;
    if (hmtx.length < 4 * longMetrics + 2 * (glyphCount - longMetrics)) throw _Fail(SfntErrorCode.badTable, 'hmtx');
  }

  void _loca(int glyphCount, bool longLoca) {
    final loca = tables['loca']!;
    if (loca.length < (glyphCount + 1) * (longLoca ? 4 : 2)) throw _Fail(SfntErrorCode.badTable, 'loca');
  }

  ({int weight, int fsType, bool italic})? _os2() {
    final t = tables['OS/2'];
    if (t == null) return null;
    if (t.length < 10) throw _Fail(SfntErrorCode.badTable, 'OS/2');
    var weight = data.getUint16(t.offset + 4);
    if (weight == 0) weight = 400;
    if (weight > 1000) weight = 1000;
    final fsType = data.getUint16(t.offset + 8);
    var italic = false;
    if (t.length >= 64) {
      final fsSelection = data.getUint16(t.offset + 62);
      italic = fsSelection & 0x0001 != 0 || fsSelection & 0x0200 != 0;
    }
    return (weight: weight, fsType: fsType, italic: italic);
  }

  // ----------------------------------------------------------------- name

  ({String family, String style}) _names() {
    final t = tables['name']!;
    if (t.length < 6) throw _Fail(SfntErrorCode.badTable, 'name');
    final count = data.getUint16(t.offset + 2);
    final storage = t.offset + data.getUint16(t.offset + 4);
    if (6 + 12 * count > t.length) throw _Fail(SfntErrorCode.badTable, 'name');
    final end = t.offset + t.length;
    // nameID -> (rank, value); a lower rank wins.
    final best = <int, (int, String)>{};
    for (var i = 0; i < count; i++) {
      final r = t.offset + 6 + 12 * i;
      final platform = data.getUint16(r);
      final encoding = data.getUint16(r + 2);
      final language = data.getUint16(r + 4);
      final nameId = data.getUint16(r + 6);
      if (nameId != 1 && nameId != 2 && nameId != 16 && nameId != 17) continue;
      final length = data.getUint16(r + 8);
      final start = storage + data.getUint16(r + 10);
      if (start + length > end) throw _Fail(SfntErrorCode.badTable, 'name');
      final int rank;
      final String value;
      if (platform == 3 && (encoding == 0 || encoding == 1 || encoding == 10)) {
        rank = language == 0x0409 ? 0 : 3;
        value = _utf16be(start, length);
      } else if (platform == 0) {
        rank = 2;
        value = _utf16be(start, length);
      } else if (platform == 1 && encoding == 0) {
        rank = language == 0 ? 1 : 4;
        value = String.fromCharCodes(bytes, start, start + length);
      } else {
        continue;
      }
      final clean = _cleanName(value);
      if (clean.isEmpty) continue;
      final prev = best[nameId];
      if (prev == null || rank < prev.$1) best[nameId] = (rank, clean);
    }
    final family = best[16]?.$2 ?? best[1]?.$2;
    if (family == null) throw _Fail(SfntErrorCode.missingFamilyName);
    final style = best[16] != null ? (best[17]?.$2 ?? best[2]?.$2) : best[2]?.$2;
    return (family: family, style: style ?? 'Regular');
  }

  String _utf16be(int start, int length) {
    final units = <int>[];
    for (var i = start; i + 1 < start + length; i += 2) {
      units.add(data.getUint16(i));
    }
    return String.fromCharCodes(units);
  }

  // ----------------------------------------------------------------- cmap

  /// Covered code point ranges (inclusive, sorted, merged).
  List<(int, int)> _cmap(int glyphCount) {
    final t = tables['cmap']!;
    if (t.length < 4) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final n = data.getUint16(t.offset + 2);
    if (4 + 8 * n > t.length) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final candidates = <(int rank, int offset)>[];
    for (var i = 0; i < n; i++) {
      final r = t.offset + 4 + 8 * i;
      final platform = data.getUint16(r);
      final encoding = data.getUint16(r + 2);
      final sub = data.getUint32(r + 4);
      if (sub + 2 > t.length) throw _Fail(SfntErrorCode.badTable, 'cmap');
      final format = data.getUint16(t.offset + sub);
      final rank = switch ((platform, encoding, format)) {
        (3, 10, 12) => 0,
        (0, 4 || 6, 12) => 1,
        (0, _, 12) => 2,
        (3, 1, 4) => 3,
        (0, _, 4) => 4,
        (3, 0, 4) => 5, // symbol
        _ => -1,
      };
      if (rank >= 0) candidates.add((rank, t.offset + sub));
    }
    if (candidates.isEmpty) throw _Fail(SfntErrorCode.noUnicodeCmap);
    candidates.sort((a, b) => a.$1.compareTo(b.$1));
    final at = candidates.first.$2;
    final end = t.offset + t.length;
    final ranges = data.getUint16(at) == 12 ? _format12(at, end, glyphCount) : _format4(at, end, glyphCount);
    return _merge(ranges);
  }

  List<(int, int)> _format4(int at, int tableEnd, int glyphCount) {
    if (at + 14 > tableEnd) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final length = data.getUint16(at + 2);
    final end = at + length;
    final segX2 = data.getUint16(at + 6);
    if (segX2 == 0 || segX2.isOdd || end > tableEnd || at + 16 + 4 * segX2 > end) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final seg = segX2 ~/ 2;
    final ends = at + 14, starts = ends + segX2 + 2, deltas = starts + segX2, rangeOffsets = deltas + segX2;
    final out = <(int, int)>[];
    for (var s = 0; s < seg; s++) {
      final last = data.getUint16(ends + 2 * s);
      final first = data.getUint16(starts + 2 * s);
      final delta = data.getUint16(deltas + 2 * s);
      final roAt = rangeOffsets + 2 * s;
      final ro = data.getUint16(roAt);
      if (first > last) continue;
      int? runStart;
      for (var c = first; c <= last; c++) {
        var g = 0;
        if (c != 0xFFFF) {
          if (ro == 0) {
            g = (c + delta) & 0xFFFF;
          } else {
            final gAt = roAt + ro + 2 * (c - first);
            if (gAt + 2 > end) throw _Fail(SfntErrorCode.badTable, 'cmap');
            g = data.getUint16(gAt);
            if (g != 0) g = (g + delta) & 0xFFFF;
          }
        }
        final ok = g != 0 && g < glyphCount;
        if (ok) {
          runStart ??= c;
        } else if (runStart != null) {
          out.add((runStart, c - 1));
          runStart = null;
        }
      }
      if (runStart != null) out.add((runStart, last));
    }
    return out;
  }

  List<(int, int)> _format12(int at, int tableEnd, int glyphCount) {
    if (at + 16 > tableEnd) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final length = data.getUint32(at + 4);
    final groups = data.getUint32(at + 12);
    if (at + length > tableEnd || 16 + 12 * groups > length) throw _Fail(SfntErrorCode.badTable, 'cmap');
    final out = <(int, int)>[];
    for (var i = 0; i < groups; i++) {
      final g = at + 16 + 12 * i;
      var first = data.getUint32(g);
      var last = data.getUint32(g + 4);
      var glyph = data.getUint32(g + 8);
      if (first > last || first > 0x10FFFF) continue;
      if (last > 0x10FFFF) last = 0x10FFFF;
      if (glyph == 0) {
        first++;
        glyph = 1;
      }
      if (first > last || glyph >= glyphCount) continue;
      final lastValid = glyph + (last - first) < glyphCount ? last : first + (glyphCount - 1 - glyph);
      out.add((first, lastValid));
    }
    return out;
  }

  static List<(int, int)> _merge(List<(int, int)> ranges) {
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(int, int)>[];
    for (final r in ranges) {
      if (out.isNotEmpty && r.$1 <= out.last.$2 + 1) {
        if (r.$2 > out.last.$2) out[out.length - 1] = (out.last.$1, r.$2);
      } else {
        out.add(r);
      }
    }
    return out;
  }
}

// ---------------------------------------------------------------------------------------------
// Scripts: core letter ranges and the count that must be covered.

const Map<FontScript, (List<(int, int)>, int)> _scriptCores = {
  FontScript.latin: ([(0x41, 0x5A), (0x61, 0x7A)], 52),
  FontScript.greek: ([(0x391, 0x3A9), (0x3B1, 0x3C9)], 40),
  FontScript.cyrillic: ([(0x410, 0x44F)], 60),
  FontScript.armenian: ([(0x531, 0x556), (0x561, 0x586)], 60),
  FontScript.hebrew: ([(0x5D0, 0x5EA)], 27),
  FontScript.arabic: ([(0x621, 0x64A)], 36),
  FontScript.devanagari: ([(0x905, 0x939)], 40),
  FontScript.bengali: ([(0x985, 0x9B9)], 30),
  FontScript.gurmukhi: ([(0xA05, 0xA39)], 25),
  FontScript.gujarati: ([(0xA85, 0xAB9)], 30),
  FontScript.oriya: ([(0xB05, 0xB39)], 30),
  FontScript.tamil: ([(0xB85, 0xBB9)], 18),
  FontScript.telugu: ([(0xC05, 0xC39)], 30),
  FontScript.kannada: ([(0xC85, 0xCB9)], 30),
  FontScript.malayalam: ([(0xD05, 0xD39)], 30),
  FontScript.sinhala: ([(0xD85, 0xDC6)], 30),
  FontScript.thai: ([(0xE01, 0xE2E)], 40),
  FontScript.lao: ([(0xE81, 0xEAE)], 20),
  FontScript.tibetan: ([(0xF40, 0xF6C)], 30),
  FontScript.myanmar: ([(0x1000, 0x102A)], 30),
  FontScript.georgian: ([(0x10D0, 0x10F0)], 30),
  FontScript.ethiopic: ([(0x1200, 0x137C)], 200),
  FontScript.khmer: ([(0x1780, 0x17B3)], 30),
  FontScript.hangul: ([(0xAC00, 0xD7A3)], 1000),
  FontScript.kana: ([(0x3041, 0x3096), (0x30A1, 0x30FA)], 100),
  FontScript.han: ([(0x4E00, 0x9FFF)], 1000),
};

Set<FontScript> _scriptsOf(List<(int, int)> coverage) {
  final out = <FontScript>{};
  for (final MapEntry(key: script, value: (cores, need)) in _scriptCores.entries) {
    var covered = 0;
    for (final (a, b) in cores) {
      for (final (c, d) in coverage) {
        if (d < a) continue;
        if (c > b) break;
        final lo = c > a ? c : a, hi = d < b ? d : b;
        if (hi >= lo) covered += hi - lo + 1;
      }
    }
    if (covered >= need) out.add(script);
  }
  return out;
}

// ---------------------------------------------------------------------------------------------

/// Removes control characters and collapses whitespace; at most [maxFontNameLength] characters.
String _cleanName(String raw) {
  final b = StringBuffer();
  var space = false;
  var count = 0;
  for (final r in raw.runes) {
    if (r < 0x20 || r == 0x7F || (r >= 0x80 && r < 0xA0) || r == 0xFFFD || r == 0xFEFF) {
      continue;
    }
    if (r == 0x20 || r == 0xA0 || r == 0x3000) {
      space = b.isNotEmpty;
      continue;
    }
    if (space) {
      b.write(' ');
      count++;
      space = false;
    }
    if (count >= maxFontNameLength) break;
    b.writeCharCode(r);
    count++;
  }
  return b.toString();
}

/// A tag safe to show in diagnostics (non-printable bytes as `?`).
String _printable(String tag) => String.fromCharCodes(tag.codeUnits.map((c) => c >= 0x20 && c < 0x7F ? c : 0x3F));
