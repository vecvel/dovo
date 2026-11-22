// OWNER: AIS-23
//
// Builds minimal, valid sfnt fonts in code (and controlled breakages of them) for the inspector
// and font library tests. Every glyph is empty; the cmap maps each requested code point to its own
// glyph (glyph 0 is .notdef). The committed fixtures in test/fixtures/fonts/ are outputs of
// [standardFixtures]; `fixtures_test.dart` checks they still match.

import 'dart:convert';
import 'dart:typed_data';

/// One name record (platform 3 encoding 1 is written as UTF-16BE; platform 1 as Latin-1).
final class NameRecord {
  /// Creates a record.
  const NameRecord(this.nameId, this.value, {this.platform = 3, this.encoding = 1, this.language = 0x0409});

  /// nameID.
  final int nameId;

  /// Text.
  final String value;

  /// platformID.
  final int platform;

  /// encodingID.
  final int encoding;

  /// languageID.
  final int language;
}

/// Font outline kind.
enum BuiltOutlines {
  /// glyf + loca.
  trueType,

  /// `CFF ` (a placeholder table; the inspector does not parse CFF).
  cff,
}

/// A recipe for a minimal font.
final class SfntRecipe {
  /// Creates a recipe.
  const SfntRecipe({
    this.family = 'Danaview Test',
    this.style = 'Regular',
    this.names,
    this.weight = 400,
    this.fsType = 0,
    this.italic = false,
    this.boldMacStyle = false,
    this.outlines = BuiltOutlines.trueType,
    this.ranges = const [(0x20, 0x7E)],
    this.cmapFormat = 4,
    this.cmapPlatform = (3, 1),
    this.os2 = true,
    this.omit = const {},
    this.magic,
    this.headMagic = 0x5F0F3CF5,
    this.numGlyphsOverride,
    this.longMetricsOverride,
    this.extraTables = const {},
    this.duplicateTag,
  });

  /// Family (nameID 1) unless [names] is given.
  final String family;

  /// Style (nameID 2) unless [names] is given.
  final String style;

  /// Explicit name records (replace family/style).
  final List<NameRecord>? names;

  /// OS/2 usWeightClass.
  final int weight;

  /// OS/2 fsType.
  final int fsType;

  /// OS/2 fsSelection italic and head macStyle italic.
  final bool italic;

  /// head.macStyle bold.
  final bool boldMacStyle;

  /// Outline kind.
  final BuiltOutlines outlines;

  /// Code point ranges (inclusive) mapped to consecutive glyphs from 1.
  final List<(int, int)> ranges;

  /// cmap subtable format: 4 or 12 (0 writes a Mac Roman format 0 subtable only).
  final int cmapFormat;

  /// cmap (platformID, encodingID).
  final (int, int) cmapPlatform;

  /// Whether to write OS/2.
  final bool os2;

  /// Table tags to leave out.
  final Set<String> omit;

  /// sfntVersion override (default 0x00010000 or `OTTO`).
  final int? magic;

  /// head.magicNumber.
  final int headMagic;

  /// maxp.numGlyphs override.
  final int? numGlyphsOverride;

  /// hhea.numberOfHMetrics override.
  final int? longMetricsOverride;

  /// Additional raw tables.
  final Map<String, Uint8List> extraTables;

  /// Writes this tag twice in the directory.
  final String? duplicateTag;

  /// A copy with changes.
  SfntRecipe copyWith({
    String? family,
    String? style,
    List<NameRecord>? names,
    int? weight,
    int? fsType,
    bool? italic,
    BuiltOutlines? outlines,
    List<(int, int)>? ranges,
    int? cmapFormat,
    (int, int)? cmapPlatform,
    bool? os2,
    Set<String>? omit,
    int? magic,
    int? headMagic,
    int? numGlyphsOverride,
    int? longMetricsOverride,
    String? duplicateTag,
  }) =>
      SfntRecipe(
        family: family ?? this.family,
        style: style ?? this.style,
        names: names ?? this.names,
        weight: weight ?? this.weight,
        fsType: fsType ?? this.fsType,
        italic: italic ?? this.italic,
        boldMacStyle: boldMacStyle,
        outlines: outlines ?? this.outlines,
        ranges: ranges ?? this.ranges,
        cmapFormat: cmapFormat ?? this.cmapFormat,
        cmapPlatform: cmapPlatform ?? this.cmapPlatform,
        os2: os2 ?? this.os2,
        omit: omit ?? this.omit,
        magic: magic ?? this.magic,
        headMagic: headMagic ?? this.headMagic,
        numGlyphsOverride: numGlyphsOverride ?? this.numGlyphsOverride,
        longMetricsOverride: longMetricsOverride ?? this.longMetricsOverride,
        extraTables: extraTables,
        duplicateTag: duplicateTag ?? this.duplicateTag,
      );
}

final class _W {
  final BytesBuilder b = BytesBuilder();
  void u8(int v) => b.addByte(v & 0xFF);
  void u16(int v) => b..addByte((v >> 8) & 0xFF)..addByte(v & 0xFF);
  void u32(int v) => this
    ..u16((v >> 16) & 0xFFFF)
    ..u16(v & 0xFFFF);
  void bytes(List<int> v) => b.add(v);
  void zeros(int n) => b.add(Uint8List(n));
  Uint8List get out => b.toBytes();
}

/// Builds the font described by [r].
Uint8List buildSfnt(SfntRecipe r) {
  final glyphs = 1 + r.ranges.fold<int>(0, (n, x) => n + x.$2 - x.$1 + 1);
  final numGlyphs = r.numGlyphsOverride ?? glyphs;
  final tables = <String, Uint8List>{
    'cmap': _cmap(r),
    'head': _head(r),
    'hhea': _hhea(r.longMetricsOverride ?? 1),
    'hmtx': Uint8List(4 + 2 * (glyphs - 1)),
    'maxp': _maxp(numGlyphs),
    'name': _name(r),
    if (r.os2) 'OS/2': _os2(r),
    if (r.outlines == BuiltOutlines.trueType) ...{
      'glyf': Uint8List(4),
      'loca': Uint8List(2 * (glyphs + 1)),
    } else
      'CFF ': Uint8List.fromList(utf8.encode('CFF-placeholder')),
    ...r.extraTables,
  }..removeWhere((tag, _) => r.omit.contains(tag));

  final tags = tables.keys.toList()..sort();
  final entries = [...tags, if (r.duplicateTag != null) r.duplicateTag!];
  final n = entries.length;
  var entrySelector = 0;
  while ((1 << (entrySelector + 1)) <= n) {
    entrySelector++;
  }
  final searchRange = (1 << entrySelector) * 16;
  final header = _W()
    ..u32(r.magic ?? (r.outlines == BuiltOutlines.cff ? 0x4F54544F : 0x00010000))
    ..u16(n)
    ..u16(searchRange)
    ..u16(entrySelector)
    ..u16(n * 16 - searchRange);
  var offset = 12 + 16 * n;
  final body = _W();
  final offsets = <String, int>{};
  for (final tag in tags) {
    offsets[tag] = offset;
    final t = tables[tag]!;
    body.bytes(t);
    final pad = (4 - t.length % 4) % 4;
    body.zeros(pad);
    offset += t.length + pad;
  }
  for (final tag in entries) {
    final t = tables[tag]!;
    header
      ..bytes(ascii.encode(tag))
      ..u32(tableChecksum(t))
      ..u32(offsets[tag]!)
      ..u32(t.length);
  }
  final font = Uint8List.fromList([...header.out, ...body.out]);
  // head.checkSumAdjustment.
  final headAt = offsets['head'];
  if (headAt != null) {
    final adj = (0xB1B0AFBA - tableChecksum(font)) & 0xFFFFFFFF;
    ByteData.sublistView(font).setUint32(headAt + 8, adj);
  }
  return font;
}

/// The sfnt checksum of [t] (zero-padded to 4 bytes).
int tableChecksum(Uint8List t) {
  var sum = 0;
  for (var i = 0; i < t.length; i += 4) {
    var v = 0;
    for (var k = 0; k < 4; k++) {
      v = (v << 8) | (i + k < t.length ? t[i + k] : 0);
    }
    sum = (sum + v) & 0xFFFFFFFF;
  }
  return sum;
}

/// Offset and length of table [tag] in [font].
(int, int) tableLocation(Uint8List font, String tag) {
  final d = ByteData.sublistView(font);
  final n = d.getUint16(4);
  for (var i = 0; i < n; i++) {
    final at = 12 + 16 * i;
    if (ascii.decode(font.sublist(at, at + 4)) == tag) return (d.getUint32(at + 8), d.getUint32(at + 12));
  }
  throw StateError('no $tag');
}

Uint8List _head(SfntRecipe r) => (_W()
      ..u32(0x00010000) // version
      ..u32(0x00010000) // fontRevision
      ..u32(0) // checkSumAdjustment (patched)
      ..u32(r.headMagic)
      ..u16(0x000B) // flags
      ..u16(1000) // unitsPerEm
      ..zeros(16) // created, modified
      ..u16(0)
      ..u16(0)
      ..u16(1000)
      ..u16(1000) // bbox
      ..u16((r.boldMacStyle ? 1 : 0) | (r.italic ? 2 : 0)) // macStyle
      ..u16(8) // lowestRecPPEM
      ..u16(2) // fontDirectionHint
      ..u16(0) // indexToLocFormat: short
      ..u16(0)) // glyphDataFormat
    .out;

Uint8List _hhea(int longMetrics) => (_W()
      ..u32(0x00010000)
      ..u16(800)
      ..u16(0xFF38) // descender -200
      ..u16(0)
      ..u16(1000) // advanceWidthMax
      ..zeros(22)
      ..u16(longMetrics))
    .out;

Uint8List _maxp(int numGlyphs) => (_W()
      ..u32(0x00005000) // version 0.5
      ..u16(numGlyphs))
    .out;

Uint8List _os2(SfntRecipe r) => (_W()
      ..u16(4) // version
      ..u16(500) // xAvgCharWidth
      ..u16(r.weight)
      ..u16(5) // usWidthClass
      ..u16(r.fsType)
      ..zeros(52) // subscript … achVendID (offsets 10..61)
      ..u16(r.italic ? 0x0001 : 0x0040) // fsSelection
      ..u16(0x20)
      ..u16(0xFFFF)
      ..zeros(34)) // typo metrics … usMaxContext
    .out;

Uint8List _name(SfntRecipe r) {
  final records = r.names ?? [NameRecord(1, r.family), NameRecord(2, r.style)];
  final storage = _W();
  final recs = _W();
  for (final rec in records) {
    final data = rec.platform == 1
        ? latin1.encode(rec.value)
        : [for (final u in rec.value.codeUnits) ...[u >> 8, u & 0xFF]];
    recs
      ..u16(rec.platform)
      ..u16(rec.encoding)
      ..u16(rec.language)
      ..u16(rec.nameId)
      ..u16(data.length)
      ..u16(storage.b.length);
    storage.bytes(data);
  }
  return (_W()
        ..u16(0)
        ..u16(records.length)
        ..u16(6 + 12 * records.length)
        ..bytes(recs.out)
        ..bytes(storage.out))
      .out;
}

Uint8List _cmap(SfntRecipe r) {
  final Uint8List sub;
  final int platform, encoding;
  if (r.cmapFormat == 0) {
    (platform, encoding) = (1, 0);
    final w = _W()
      ..u16(0)
      ..u16(262)
      ..u16(0);
    final map = Uint8List(256);
    var g = 1;
    for (final (a, b) in r.ranges) {
      for (var c = a; c <= b && c < 256; c++) {
        map[c] = g++ & 0xFF;
      }
    }
    w.bytes(map);
    sub = w.out;
  } else {
    (platform, encoding) = r.cmapPlatform;
    sub = r.cmapFormat == 12 ? _format12(r.ranges) : _format4(r.ranges);
  }
  return (_W()
        ..u16(0)
        ..u16(1)
        ..u16(platform)
        ..u16(encoding)
        ..u32(12)
        ..bytes(sub))
      .out;
}

Uint8List _format4(List<(int, int)> ranges) {
  final segs = <(int, int, int)>[]; // start, end, delta
  var g = 1;
  for (final (a, b) in ranges) {
    if (a > 0xFFFE) break;
    final end = b > 0xFFFE ? 0xFFFE : b;
    segs.add((a, end, (g - a) & 0xFFFF));
    g += b - a + 1;
  }
  segs.add((0xFFFF, 0xFFFF, 1));
  final segX2 = segs.length * 2;
  var es = 0;
  while ((1 << (es + 1)) <= segs.length) {
    es++;
  }
  final searchRange = 2 * (1 << es);
  final w = _W()
    ..u16(4)
    ..u16(16 + 4 * segX2)
    ..u16(0)
    ..u16(segX2)
    ..u16(searchRange)
    ..u16(es)
    ..u16(segX2 - searchRange);
  for (final s in segs) {
    w.u16(s.$2);
  }
  w.u16(0);
  for (final s in segs) {
    w.u16(s.$1);
  }
  for (final s in segs) {
    w.u16(s.$3);
  }
  for (final _ in segs) {
    w.u16(0);
  }
  return w.out;
}

Uint8List _format12(List<(int, int)> ranges) {
  final w = _W()
    ..u16(12)
    ..u16(0)
    ..u32(16 + 12 * ranges.length)
    ..u32(0)
    ..u32(ranges.length);
  var g = 1;
  for (final (a, b) in ranges) {
    w
      ..u32(a)
      ..u32(b)
      ..u32(g);
    g += b - a + 1;
  }
  return w.out;
}

/// The committed fixtures (file name → recipe) of test/fixtures/fonts/.
const Map<String, SfntRecipe> standardFixtures = {
  'minimal.ttf': SfntRecipe(family: 'Danaview Minimal', style: 'Regular'),
  'minimal-bold-italic.otf': SfntRecipe(
    family: 'Danaview Minimal',
    style: 'Bold Italic',
    weight: 700,
    italic: true,
    outlines: BuiltOutlines.cff,
    cmapFormat: 12,
    cmapPlatform: (3, 10),
  ),
  'restricted.ttf': SfntRecipe(family: 'Danaview Restricted', fsType: 0x0002),
  'arabic-latin.ttf': SfntRecipe(family: 'Danaview Arabic', ranges: [(0x20, 0x7E), (0x600, 0x6FF)]),
};
