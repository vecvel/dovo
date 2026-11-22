// OWNER: S4-FIX
//
// FIX-S4Q-4: Compress keeps a copy only when it saves at least 5 % and at least 4 KB of the file
// (no spec threshold; the fixer's rule). Below that the run ends "not smaller": nothing is saved
// and the temporary file is deleted, as for a larger result. S4-Q's case: an 11,041-byte text PDF
// whose result was 14 B smaller used to be saved as a second file.

import 'dart:io';
import 'dart:typed_data';

import 'package:danaview_documents/danaview_documents.dart';
import 'package:danaview_pdf/danaview_pdf.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../card/doc_harness.dart';
import 'compress_fakes.dart';

void main() {
  test('the rule: at least 5 % and at least 4 KB', () {
    expect(pdfCompressMinSavingFraction, 0.05);
    expect(pdfCompressMinSavingBytes, 4096);
    // S4-Q's small text PDF: 14 B.
    expect(pdfCompressSavingWorthKeeping(11041, 11027), isFalse);
    // Larger or equal.
    expect(pdfCompressSavingWorthKeeping(11041, 11041), isFalse);
    expect(pdfCompressSavingWorthKeeping(11041, 13000), isFalse);
    // 5 % of a 20 KB file is 1 KB, but 3.5 KB is under 4 KB.
    expect(pdfCompressSavingWorthKeeping(20480, 16896), isFalse);
    expect(pdfCompressSavingWorthKeeping(20480, 16384), isTrue, reason: 'exactly 4 KB (20 %)');
    // 4 KB of a 200 KB file is only 2 %.
    expect(pdfCompressSavingWorthKeeping(204800, 200704), isFalse);
    expect(pdfCompressSavingWorthKeeping(204800, 194560), isTrue, reason: 'exactly 5 % (10 KB)');
    expect(pdfCompressSavingWorthKeeping(204800, 194561), isFalse, reason: 'a byte under 5 %');
    // S4-Q's scan at Medium: 2,173,927 B → 837,403 B.
    expect(pdfCompressSavingWorthKeeping(2173927, 837403), isTrue);
  });

  group('the controller saves only a meaningful saving', () {
    late Directory dir;

    setUp(() => dir = docTempDir());

    Future<(PdfCompressController, List<String>)> run(int before, int after) async {
      final source = File('${dir.path}/Notes.pdf')..writeAsBytesSync(Uint8List(before));
      final saved = <String>[];
      final controller = PdfCompressController(
        engine: FakeCompressEngine(sizes: {PdfCompressPreset.high: after, PdfCompressPreset.medium: after, PdfCompressPreset.small: after}),
        path: source.path,
        displayName: 'Notes.pdf',
        tempDirectory: '${dir.path}/tmp',
        save: (temp, name) async {
          saved.add(name);
          return name;
        },
      );
      addTearDown(controller.dispose);
      await controller.load();
      await controller.run();
      return (controller, saved);
    }

    List<FileSystemEntity> temps() {
      final t = Directory('${dir.path}/tmp');
      return t.existsSync() ? t.listSync() : const [];
    }

    test('14 B smaller than 11 KB: not smaller, nothing saved, no temporary file', () async {
      final (c, saved) = await run(11041, 11027);
      expect(c.phase, PdfCompressPhase.notSmaller);
      expect(c.beforeBytes, 11041);
      expect(c.afterBytes, 11027);
      expect(saved, isEmpty);
      expect(temps(), isEmpty);
    });

    test('3 % of 300 KB (9 KB): not smaller', () async {
      final (c, saved) = await run(307200, 297984);
      expect(c.phase, PdfCompressPhase.notSmaller);
      expect(saved, isEmpty);
    });

    test('3.5 KB of 20 KB (17 %): not smaller', () async {
      final (c, saved) = await run(20480, 16896);
      expect(c.phase, PdfCompressPhase.notSmaller);
      expect(saved, isEmpty);
    });

    test('a meaningful saving is saved as a new file', () async {
      final (c, saved) = await run(307200, 153600);
      expect(c.phase, PdfCompressPhase.done);
      expect(saved, ['Notes (compressed).pdf']);
      expect(c.savedName, 'Notes (compressed).pdf');
      expect(temps(), isEmpty);
    });
  });
}
