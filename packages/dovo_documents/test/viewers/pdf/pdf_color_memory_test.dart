// Added colours of the PDF tool bars: newest first, capped, kept in a file, broken files ignored;
// the signature ink last chosen is kept with them.

import 'dart:io';

import 'package:dovo_documents/viewers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pdf-colors'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('adding puts the colour first, moves a repeat to the front and keeps at most the limit', () {
    final m = PdfColorMemory();
    m
      ..add(0xFF112233)
      ..add(0xFF445566)
      ..add(0x00112233);
    expect(m.colors, [0xFF112233, 0xFF445566], reason: 'opaque, and a repeat moves to the front');
    for (var i = 0; i < 20; i++) {
      m.add(0xFF000000 + i);
    }
    expect(m.colors, hasLength(PdfColorMemory.limit));
    expect(m.colors.first, 0xFF000013);
  });

  test('the colours are there next time', () async {
    final file = File('${dir.path}/pdf_colors.json');
    PdfColorMemory(file: file).add(0xFF1E6FE5);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final next = PdfColorMemory(file: file);
    await next.load();
    expect(next.colors, [0xFF1E6FE5]);
  });

  test('the signature ink is there next time, next to the colours', () async {
    final file = File('${dir.path}/pdf_colors.json');
    final m = PdfColorMemory(file: file);
    await m.load();
    m
      ..add(0xFF1E6FE5)
      ..signInk = 0xFF1A237E;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final next = PdfColorMemory(file: file);
    await next.load();
    expect(next.signInk, 0xFF1A237E);
    expect(next.colors, [0xFF1E6FE5]);

    next.signInk = null;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final again = PdfColorMemory(file: file);
    await again.load();
    expect(again.signInk, isNull, reason: 'back to each signature as it was saved');
  });

  test('a file from before the ink was kept still gives its colours', () async {
    final file = File('${dir.path}/pdf_colors.json')..writeAsStringSync('[4280184805]');
    final m = PdfColorMemory(file: file);
    await m.load();
    expect(m.colors, [0xFF1E6FE5]);
    expect(m.signInk, isNull);
  });

  test('a missing or broken file is an empty memory', () async {
    final missing = PdfColorMemory(file: File('${dir.path}/none.json'));
    await missing.load();
    expect(missing.colors, isEmpty);
    final broken = File('${dir.path}/broken.json')..writeAsStringSync('{not json');
    final m = PdfColorMemory(file: broken);
    await m.load();
    expect(m.colors, isEmpty);
  });
}
