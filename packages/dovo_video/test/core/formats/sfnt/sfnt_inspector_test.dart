// OWNER: AIS-23
//
// The sfnt inspector (D-61): accepts the good fixtures (hand-built and one OFL font) with the
// right metadata, and rejects collections, web fonts, truncated files, bad checksums, missing
// tables and malformed tables with specific errors. Never throws.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
// Imported directly (not through formats.dart) so this test does not depend on unrelated files of
// the barrel.
import 'package:dovo_video/src/core/formats/sfnt_inspector.dart';
import 'package:test/test.dart';

import 'support/sfnt_builder.dart';

Uint8List fixture(String name) => File(p.join('test', 'core', 'fixtures', 'fonts', name)).readAsBytesSync();

SfntInfo accepted(Uint8List bytes) {
  final r = inspectSfnt(bytes);
  expect(r, isA<SfntAccepted>(), reason: '$r');
  return (r as SfntAccepted).info;
}

SfntError rejected(Uint8List bytes) {
  final r = inspectSfnt(bytes);
  expect(r, isA<SfntRejected>(), reason: 'accepted unexpectedly');
  return (r as SfntRejected).error;
}

Uint8List withMagic(String magic, [int length = 64]) {
  final b = Uint8List(length);
  b.setAll(0, ascii.encode(magic));
  return b;
}

void main() {
  group('accepts', () {
    test('minimal.ttf: TrueType, Latin, regular', () {
      final info = accepted(fixture('minimal.ttf'));
      expect(info.family, 'Dovo Minimal');
      expect(info.style, 'Regular');
      expect(info.weightClass, 400);
      expect(info.italic, isFalse);
      expect(info.scripts, {FontScript.latin});
      expect(info.fsType, 0);
      expect(info.embeddingRestricted, isFalse);
      expect(info.glyphCount, 96);
      expect(info.outlines, SfntOutlines.trueType);
      expect(info.fileExtension, 'ttf');
    });

    test('minimal-bold-italic.otf: CFF, format 12 cmap, weight 700, italic', () {
      final info = accepted(fixture('minimal-bold-italic.otf'));
      expect(info.style, 'Bold Italic');
      expect(info.weightClass, 700);
      expect(info.italic, isTrue);
      expect(info.outlines, SfntOutlines.cff);
      expect(info.fileExtension, 'otf');
      expect(info.scripts, {FontScript.latin});
    });

    test('restricted.ttf: fsType restricted licence', () {
      final info = accepted(fixture('restricted.ttf'));
      expect(info.fsType, 0x0002);
      expect(info.restrictedLicense, isTrue);
      expect(info.embeddingRestricted, isTrue);
    });

    test('arabic-latin.ttf: two scripts', () {
      expect(accepted(fixture('arabic-latin.ttf')).scripts, {FontScript.latin, FontScript.arabic});
    });

    test('the OFL fixture (Bebas Neue)', () {
      final info = accepted(fixture('BebasNeue-Regular.ttf'));
      expect(info.family, 'Bebas Neue');
      expect(info.style, 'Regular');
      expect(info.outlines, SfntOutlines.trueType);
      expect(info.scripts, contains(FontScript.latin));
      expect(info.glyphCount, greaterThan(100));
    });

    test('Apple `true` magic is a TrueType font', () {
      expect(accepted(buildSfnt(const SfntRecipe(magic: 0x74727565))).outlines, SfntOutlines.trueType);
    });

    test('no OS/2: weight from head.macStyle, fsType 0', () {
      final regular = accepted(buildSfnt(const SfntRecipe(os2: false)));
      expect(regular.weightClass, 400);
      expect(regular.fsType, 0);
      final bold = accepted(buildSfnt(const SfntRecipe(os2: false, boldMacStyle: true, italic: true)));
      expect(bold.weightClass, 700);
      expect(bold.italic, isTrue);
    });

    test('bitmap-only embedding counts as restricted', () {
      final info = accepted(buildSfnt(const SfntRecipe(fsType: 0x0200)));
      expect(info.bitmapEmbeddingOnly, isTrue);
      expect(info.restrictedLicense, isFalse);
      expect(info.embeddingRestricted, isTrue);
      expect(accepted(buildSfnt(const SfntRecipe(fsType: 0x0008))).embeddingRestricted, isFalse, reason: 'editable');
    });

    test('weight class 0 reads as 400', () {
      expect(accepted(buildSfnt(const SfntRecipe(weight: 0))).weightClass, 400);
    });
  });

  group('names', () {
    test('typographic family/subfamily (16/17) win over 1/2', () {
      final info = accepted(buildSfnt(const SfntRecipe(names: [
        NameRecord(1, 'Family Semibold'),
        NameRecord(2, 'Regular'),
        NameRecord(16, 'Family'),
        NameRecord(17, 'Semibold'),
      ])));
      expect(info.family, 'Family');
      expect(info.style, 'Semibold');
    });

    test('Windows en-US, then Mac English, then other Windows languages', () {
      final info = accepted(buildSfnt(const SfntRecipe(names: [
        NameRecord(1, 'Deutsch', language: 0x0407),
        NameRecord(1, 'Mac Name', platform: 1, encoding: 0, language: 0),
        NameRecord(2, 'Kursiv', language: 0x0407),
      ])));
      expect(info.family, 'Mac Name');
      expect(info.style, 'Kursiv');
      final win = accepted(buildSfnt(const SfntRecipe(names: [
        NameRecord(1, 'Mac Name', platform: 1, encoding: 0, language: 0),
        NameRecord(1, 'Windows Name'),
      ])));
      expect(win.family, 'Windows Name');
    });

    test('a missing style reads as Regular; names are cleaned', () {
      final info = accepted(buildSfnt(const SfntRecipe(names: [NameRecord(1, '  My\u0000  Font\n ')])));
      expect(info.family, 'My Font');
      expect(info.style, 'Regular');
    });

    test('very long names are cut', () {
      final info = accepted(buildSfnt(SfntRecipe(names: [NameRecord(1, 'x' * 400)])));
      expect(info.family.length, maxFontNameLength);
    });
  });

  group('scripts', () {
    test('a script needs its core letters, not a single code point', () {
      final info = accepted(buildSfnt(const SfntRecipe(ranges: [(0x41, 0x5A), (0x5D0, 0x5D5)])));
      expect(info.scripts, isEmpty, reason: 'only capitals, and 6 Hebrew letters');
    });

    test('format 12 coverage beyond the BMP and CJK', () {
      final info = accepted(buildSfnt(const SfntRecipe(
        cmapFormat: 12,
        cmapPlatform: (3, 10),
        ranges: [(0x20, 0x7E), (0x3041, 0x3096), (0x30A1, 0x30FA), (0x4E00, 0x5400), (0x1F600, 0x1F64F)],
      )));
      expect(info.scripts, {FontScript.latin, FontScript.kana, FontScript.han});
    });

    test('Indic, Thai and Hangul ranges', () {
      final info = accepted(buildSfnt(const SfntRecipe(ranges: [(0x900, 0x97F), (0xE00, 0xE7F), (0xAC00, 0xB000)])));
      expect(info.scripts, {FontScript.devanagari, FontScript.thai, FontScript.hangul});
    });

    test('a Unicode-platform (0, 3) format 4 cmap is used', () {
      expect(accepted(buildSfnt(const SfntRecipe(cmapPlatform: (0, 3)))).scripts, {FontScript.latin});
    });

    test('a symbol (3, 0) cmap is accepted with no scripts', () {
      expect(accepted(buildSfnt(const SfntRecipe(cmapPlatform: (3, 0), ranges: [(0xF020, 0xF0FF)]))).scripts, isEmpty);
    });
  });

  group('rejects', () {
    test('TrueType collections', () {
      expect(rejected(withMagic('ttcf')), const SfntError(SfntErrorCode.fontCollection));
    });

    test('WOFF and WOFF2', () {
      expect(rejected(withMagic('wOFF')), const SfntError(SfntErrorCode.woff));
      expect(rejected(withMagic('wOF2')), const SfntError(SfntErrorCode.woff2));
    });

    test('files that are not fonts', () {
      expect(rejected(Uint8List(0)).code, SfntErrorCode.notSfnt);
      expect(rejected(Uint8List.fromList(utf8.encode('<html>not a font</html>'))).code, SfntErrorCode.notSfnt);
      expect(rejected(withMagic('typ1')).code, SfntErrorCode.notSfnt);
      expect(rejected(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0, 0, 0, 0, 0])).code, SfntErrorCode.notSfnt);
    });

    test('a font of any size is accepted (no size limit)', () {
      final good = fixture('minimal.ttf');
      final big = Uint8List(31 * 1024 * 1024)..setAll(0, good);
      expect(inspectSfnt(big), isA<SfntAccepted>());
    });

    test('truncated files: header, directory and tables', () {
      final good = fixture('minimal.ttf');
      expect(rejected(good.sublist(0, 3)).code, SfntErrorCode.truncated);
      expect(rejected(good.sublist(0, 8)).code, SfntErrorCode.truncated);
      expect(rejected(good.sublist(0, 40)).code, SfntErrorCode.truncated, reason: 'directory cut');
      final cut = rejected(good.sublist(0, good.length - 40));
      expect(cut.code, SfntErrorCode.truncated);
      expect(cut.table, isNotNull, reason: 'names the table that runs past the end');
      final otf = fixture('minimal-bold-italic.otf');
      expect(rejected(otf.sublist(0, otf.length ~/ 2)).code, SfntErrorCode.truncated);
    });

    test('a bad table checksum names the table', () {
      for (final tag in ['name', 'cmap', 'OS/2', 'glyf', 'hhea']) {
        final bytes = Uint8List.fromList(fixture('minimal.ttf'));
        final (offset, _) = tableLocation(bytes, tag);
        bytes[offset + 1] ^= 0x5A;
        expect(rejected(bytes), SfntError(SfntErrorCode.badChecksum, tag), reason: tag);
      }
    });

    test('a bad checksum in the OFL font', () {
      final bytes = Uint8List.fromList(fixture('BebasNeue-Regular.ttf'));
      final (offset, length) = tableLocation(bytes, 'glyf');
      bytes[offset + length ~/ 2] ^= 0xFF;
      expect(rejected(bytes), const SfntError(SfntErrorCode.badChecksum, 'glyf'));
    });

    test('each missing required table is named', () {
      for (final tag in ['cmap', 'head', 'name', 'hhea', 'hmtx', 'maxp']) {
        expect(rejected(buildSfnt(SfntRecipe(omit: {tag}))), SfntError(SfntErrorCode.missingTable, tag), reason: tag);
      }
    });

    test('missing outlines: no glyf/loca/CFF, glyf without loca, loca without glyf', () {
      expect(rejected(buildSfnt(const SfntRecipe(omit: {'glyf', 'loca'}))), const SfntError(SfntErrorCode.missingTable, 'glyf'));
      expect(rejected(buildSfnt(const SfntRecipe(omit: {'loca'}))), const SfntError(SfntErrorCode.missingTable, 'loca'));
      expect(rejected(buildSfnt(const SfntRecipe(omit: {'glyf'}))), const SfntError(SfntErrorCode.missingTable, 'glyf'));
      expect(rejected(buildSfnt(const SfntRecipe(outlines: BuiltOutlines.cff, omit: {'CFF '}))),
          const SfntError(SfntErrorCode.missingTable, 'glyf'));
    });

    test('a malformed table directory', () {
      expect(rejected(buildSfnt(const SfntRecipe(duplicateTag: 'name'))).code, SfntErrorCode.badTableDirectory);
      final noTables = Uint8List.fromList(fixture('minimal.ttf'));
      ByteData.sublistView(noTables).setUint16(4, 0);
      expect(rejected(noTables).code, SfntErrorCode.badTableDirectory);
    });

    test('malformed fixed tables', () {
      expect(rejected(buildSfnt(const SfntRecipe(headMagic: 0x12345678))), const SfntError(SfntErrorCode.badTable, 'head'));
      expect(rejected(buildSfnt(const SfntRecipe(numGlyphsOverride: 0))), const SfntError(SfntErrorCode.badTable, 'maxp'));
      expect(rejected(buildSfnt(const SfntRecipe(longMetricsOverride: 500))), const SfntError(SfntErrorCode.badTable, 'hhea'));
      expect(rejected(buildSfnt(const SfntRecipe(numGlyphsOverride: 400))), const SfntError(SfntErrorCode.badTable, 'hmtx'));
    });

    test('no usable family name', () {
      expect(rejected(buildSfnt(const SfntRecipe(names: [NameRecord(2, 'Regular')]))), const SfntError(SfntErrorCode.missingFamilyName));
      expect(rejected(buildSfnt(const SfntRecipe(names: [NameRecord(1, '   ')]))), const SfntError(SfntErrorCode.missingFamilyName));
      expect(rejected(buildSfnt(const SfntRecipe(names: [NameRecord(1, 'Other platform', platform: 2, encoding: 0)]))),
          const SfntError(SfntErrorCode.missingFamilyName));
    });

    test('no Unicode cmap subtable', () {
      expect(rejected(buildSfnt(const SfntRecipe(cmapFormat: 0))), const SfntError(SfntErrorCode.noUnicodeCmap));
    });

    test('errors never carry font names', () {
      final bytes = Uint8List.fromList(fixture('minimal.ttf'));
      final (offset, _) = tableLocation(bytes, 'name');
      bytes[offset + 1] ^= 1;
      expect(inspectSfnt(bytes).toString(), isNot(contains('Dovo')));
    });
  });

  test('never throws on mutated or truncated input', () {
    final seeds = [fixture('minimal.ttf'), fixture('minimal-bold-italic.otf'), fixture('BebasNeue-Regular.ttf')];
    final rnd = Random(23);
    for (var i = 0; i < 1500; i++) {
      final base = seeds[i % seeds.length];
      final bytes = Uint8List.fromList(base.sublist(0, rnd.nextInt(4) == 0 ? rnd.nextInt(base.length) : base.length));
      if (bytes.length > 12) {
        // Mutate the header/directory or the first tables, where the structure lives.
        for (var k = 0; k < 1 + rnd.nextInt(6); k++) {
          bytes[rnd.nextInt(min(bytes.length, 600))] = rnd.nextInt(256);
        }
      }
      expect(() => inspectSfnt(bytes), returnsNormally);
    }
  });

  test('SfntInfo JSON round trip; malformed JSON is null', () {
    final info = accepted(fixture('arabic-latin.ttf'));
    expect(SfntInfo.tryFromJson(jsonDecode(jsonEncode(info.toJson()))), info);
    final otf = accepted(fixture('minimal-bold-italic.otf'));
    expect(SfntInfo.tryFromJson(jsonDecode(jsonEncode(otf.toJson()))), otf);
    expect(SfntInfo.tryFromJson(null), isNull);
    expect(SfntInfo.tryFromJson({...info.toJson(), 'weight': 0}), isNull);
    expect(SfntInfo.tryFromJson({...info.toJson(), 'outlines': 'bitmap'}), isNull);
    expect(SfntInfo.tryFromJson({...info.toJson(), 'family': ' '}), isNull);
    final unknownScript = SfntInfo.tryFromJson({
      ...info.toJson(),
      'scripts': ['latin', 'klingon'],
    });
    expect(unknownScript!.scripts, {FontScript.latin});
  });
}
