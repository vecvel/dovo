// OWNER: AIS-22
//
// tool/measure_font_budget.dart (AI_STUDIO_PLAN D-60, AIS-22): zip central-directory reading,
// per-family totals, the D-60 drop order when the 8 MB budget is exceeded, and the budget guard on
// the bundled Noto set itself.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/measure_font_budget.dart';

/// A minimal zip of [entries] (name -> (bytes, deflate?)).
Uint8List zipOf(Map<String, (List<int>, bool)> entries) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  void u16(BytesBuilder b, int v) => b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(BytesBuilder b, int v) => b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  for (final MapEntry(key: name, value: (raw, deflate)) in entries.entries) {
    final data = deflate ? ZLibCodec(raw: true).encode(raw) : raw;
    final offset = out.length;
    final nameBytes = name.codeUnits;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0);
    u16(out, deflate ? 8 : 0);
    u32(out, 0);
    u32(out, 0); // crc (not checked by the reader)
    u32(out, data.length);
    u32(out, raw.length);
    u16(out, nameBytes.length);
    u16(out, 0);
    out
      ..add(nameBytes)
      ..add(data);
    u32(central, 0x02014b50);
    u16(central, 20);
    u16(central, 20);
    u16(central, 0);
    u16(central, deflate ? 8 : 0);
    u32(central, 0);
    u32(central, 0);
    u32(central, data.length);
    u32(central, raw.length);
    u16(central, nameBytes.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, 0);
    u32(central, offset);
    central.add(nameBytes);
  }
  final cdOffset = out.length;
  final cd = central.takeBytes();
  out.add(cd);
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, entries.length);
  u16(out, entries.length);
  u32(out, cd.length);
  u32(out, cdOffset);
  u16(out, 0);
  return out.takeBytes();
}

List<int> filler(int n, [int seed = 1]) => [for (var i = 0; i < n; i++) (i * seed * 7 + i ~/ 3) & 0xFF];

void main() {
  test('zipEntries and notoFilesOfArchive read compressed sizes from the central directory', () {
    const app = 'Payload/Runner.app/Frameworks/App.framework/flutter_assets/packages';
    final zip = zipOf({
      '$app/danaview_editor_fonts/noto/notosansthai/NotoSansThai-Regular.ttf': (filler(5000), true),
      '$app/danaview_editor_fonts/noto/notosansthai/OFL.txt': (List.filled(4000, 65), true),
      '$app/danaview_editor_fonts/noto/notosansthai/': (const [], false),
      '$app/danaview_editor_fonts/fonts/inter/Inter-VF.ttf': (filler(3000), false),
      'Payload/Runner.app/Runner': (filler(100), false),
    });
    final entries = zipEntries(zip);
    expect(entries, hasLength(5));
    expect(entries.last, (name: 'Payload/Runner.app/Runner', compressedBytes: 100, rawBytes: 100));
    final noto = notoFilesOfArchive(zip);
    expect(noto.map((f) => f.path), ['noto/notosansthai/NotoSansThai-Regular.ttf', 'noto/notosansthai/OFL.txt']);
    expect(noto[1].rawBytes, 4000);
    expect(noto[1].compressedBytes, lessThan(200), reason: 'deflated entry size, not the raw one');
    expect(() => zipEntries(Uint8List(64)), throwsFormatException);
  });

  test('familyDirOf', () {
    expect(familyDirOf('noto/notosansarabic/NotoSansArabic-Bold.ttf'), 'notosansarabic');
    expect(familyDirOf('fonts/inter/Inter-VF.ttf'), isNull);
    expect(familyDirOf('noto/OFL.txt'), isNull);
  });

  group('budget and D-60 drop order', () {
    NotoFile f(String dir, int compressed) => (path: 'noto/$dir/x.ttf', rawBytes: compressed * 2, compressedBytes: compressed);

    test('within budget: nothing to drop', () {
      final r = NotoBudgetReport([f('notosansarabic', 100), f('notonaskharabic', 100)], budget: 200);
      expect(r.withinBudget, isTrue);
      expect(r.dropPlan, isEmpty);
      expect(r.format(source: 'test'), contains('within budget'));
    });

    test('over budget: Naskh first, then Sinhala, only as far as needed', () {
      final files = [f('notosansarabic', 100), f('notonaskharabic', 50), f('notosanssinhala', 40), f('notosansthai', 10)];
      expect(NotoBudgetReport(files, budget: 160).dropPlan, ['notonaskharabic']);
      expect(NotoBudgetReport(files, budget: 120).dropPlan, ['notonaskharabic', 'notosanssinhala']);
      final hopeless = NotoBudgetReport(files, budget: 10);
      expect(hopeless.withinBudget, isFalse);
      expect(hopeless.dropPlan, ['notonaskharabic', 'notosanssinhala']);
      expect(hopeless.format(source: 'test'), contains('OVER BUDGET: drop notonaskharabic, then notosanssinhala'));
      expect(hopeless.compressedByFamily, {'notosansarabic': 100, 'notonaskharabic': 50, 'notosanssinhala': 40, 'notosansthai': 10});
    });
  });

  test('the bundled Noto set fits the 8 MB budget (estimate) and has every D-60 family', () {
    final package = Directory('${Directory.current.path}/../danaview_editor_fonts');
    final files = notoFilesOfDirectory(package, packageLayout: true);
    final report = NotoBudgetReport(files);
    expect(report.compressedByFamily.keys.toSet(), {
      'notosansarabic', 'notonaskharabic', 'notosanshebrew', 'notosansdevanagari', 'notosansbengali', 'notosansgurmukhi', //
      'notosansgujarati', 'notosanstamil', 'notosanstelugu', 'notosanskannada', 'notosansmalayalam', 'notosanssinhala', 'notosansthai',
    });
    expect(files, hasLength(39), reason: 'Regular, Bold and OFL.txt per family');
    expect(report.withinBudget, isTrue, reason: report.format(source: 'package'));
    expect(report.compressedBytes, lessThan(notoBudgetBytes ~/ 4), reason: 'about 1.2 MB measured on 2026-11-22');
  });
}
