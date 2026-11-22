import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:danaview_data/danaview_data.dart';
import 'package:flutter_test/flutter_test.dart';

/// A minimal ZIP: every entry deflated except those named in [stored].
List<int> _zip(Map<String, String> files, {Set<String> stored = const {}}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  List<int> u16(int v) => [v & 0xFF, v >> 8 & 0xFF];
  List<int> u32(int v) => [v & 0xFF, v >> 8 & 0xFF, v >> 16 & 0xFF, v >> 24 & 0xFF];
  for (final MapEntry(key: name, value: text) in files.entries) {
    final raw = utf8.encode(text);
    final deflate = !stored.contains(name);
    final data = deflate ? ZLibEncoder(raw: true).convert(raw) : raw;
    final nameBytes = utf8.encode(name);
    final offset = out.length;
    out
      ..add(u32(0x04034B50))
      ..add(u16(20))
      ..add(u16(0))
      ..add(u16(deflate ? 8 : 0))
      ..add(u32(0))
      ..add(u32(0))
      ..add(u32(data.length))
      ..add(u32(raw.length))
      ..add(u16(nameBytes.length))
      ..add(u16(0))
      ..add(nameBytes)
      ..add(data);
    central
      ..add(u32(0x02014B50))
      ..add(u16(20))
      ..add(u16(20))
      ..add(u16(0))
      ..add(u16(deflate ? 8 : 0))
      ..add(u32(0))
      ..add(u32(0))
      ..add(u32(data.length))
      ..add(u32(raw.length))
      ..add(u16(nameBytes.length))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u32(0))
      ..add(u32(offset))
      ..add(nameBytes);
  }
  final dirOffset = out.length;
  final dir = central.takeBytes();
  out
    ..add(dir)
    ..add(u32(0x06054B50))
    ..add(u16(0))
    ..add(u16(0))
    ..add(u16(files.length))
    ..add(u16(files.length))
    ..add(u32(dir.length))
    ..add(u32(dirOffset))
    ..add(u16(0));
  return out.takeBytes();
}

void main() {
  late Directory dir;
  setUpAll(() => dir = Directory.systemTemp.createTempSync('danaview_document_test_'));
  tearDownAll(() => dir.deleteSync(recursive: true));

  String write(String name, List<int> bytes) {
    final file = File('${dir.path}${Platform.pathSeparator}$name')..writeAsBytesSync(bytes);
    return file.path;
  }

  const inspector = DocumentInspector();

  test('a DOCX gives its title, author, dates and page and word counts', () {
    final path = write('Report.docx', _zip({
      '[Content_Types].xml': '<Types/>',
      'docProps/core.xml': '<cp:coreProperties xmlns:dc="x" xmlns:cp="y" xmlns:dcterms="z">'
          '<dc:title>Quarterly &amp; Annual</dc:title><dc:creator>Sam Lee</dc:creator>'
          '<cp:keywords>report, q3</cp:keywords>'
          '<dcterms:created xsi:type="dcterms:W3CDTF">2026-10-01T08:00:00Z</dcterms:created>'
          '<dcterms:modified xsi:type="dcterms:W3CDTF">2026-10-02T09:30:00Z</dcterms:modified></cp:coreProperties>',
      'docProps/app.xml': '<Properties><Pages>12</Pages><Words>3456</Words><Characters>20000</Characters>'
          '<Application>Microsoft Office Word</Application><AppVersion>16.0000</AppVersion></Properties>',
    }, stored: {'[Content_Types].xml'}));
    final info = inspector.inspectSync(path);
    expect(info.type, DocumentFileType.word);
    expect(info.typeLabel, 'Word document (DOCX)');
    expect(info.title, 'Quarterly & Annual');
    expect(info.author, 'Sam Lee');
    expect(info.keywords, 'report, q3');
    expect(info.createdAt, DateTime.utc(2026, 10, 1, 8));
    expect(info.modifiedAt, DateTime.utc(2026, 10, 2, 9, 30));
    expect(info.pageCount, 12);
    expect(info.wordCount, 3456);
    expect(info.characterCount, 20000);
    expect(info.creator, 'Microsoft Office Word 16.0000');
    expect(info.warnings, isEmpty);
  });

  test('a PPTX counts slides and an XLSX its sheets', () {
    final pptx = inspector.inspectSync(write('Deck.pptx', _zip({'docProps/app.xml': '<Properties><Slides>24</Slides></Properties>'})));
    expect(pptx.type, DocumentFileType.presentation);
    expect(pptx.slideCount, 24);
    expect(pptx.pageCount, isNull);

    final xlsx = inspector.inspectSync(write('Budget.xlsx', _zip({
      'docProps/core.xml': '<cp:coreProperties><dc:title>Budget</dc:title></cp:coreProperties>',
      'xl/workbook.xml': '<workbook><sheets><sheet name="A" sheetId="1"/><sheet name="B" sheetId="2"/></sheets></workbook>',
    })));
    expect(xlsx.type, DocumentFileType.spreadsheet);
    expect(xlsx.sheetCount, 2);
    expect(xlsx.title, 'Budget');
  });

  test('an ePub gives its title, author and language', () {
    final info = inspector.inspectSync(write('Book.epub', _zip({
      'mimetype': 'application/epub+zip',
      'META-INF/container.xml': '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>',
      'OEBPS/content.opf': '<package><metadata><dc:title>The Long Road</dc:title><dc:creator opf:role="aut">A. Writer</dc:creator>'
          '<dc:language>en-GB</dc:language><dc:publisher>House</dc:publisher></metadata></package>',
    }, stored: {'mimetype'})));
    expect(info.type, DocumentFileType.epub);
    expect(info.title, 'The Long Road');
    expect(info.author, 'A. Writer');
    expect(info.language, 'en-GB');
    expect(info.creator, 'House');
  });

  test('text files are counted; a PDF gives its version and takes PDFKit details', () {
    final text = inspector.inspectSync(write('notes.md', utf8.encode('﻿# Title\n\nTwo words here.\nLast line\n')));
    expect(text.typeLabel, 'Markdown text');
    expect(text.wordCount, 7);
    expect(text.lineCount, 4);

    final pdf = inspector.inspectSync(write('scan', latin1.encode('%PDF-1.4\n%âãÏÓ\n1 0 obj\n')));
    expect(pdf.type, DocumentFileType.pdf, reason: 'recognised from its bytes');
    expect(pdf.pdfVersion, '1.4');
    final full = pdf.withPdfDetails({
      'majorVersion': 1,
      'minorVersion': 7,
      'pageCount': 3,
      'pageWidth': 842.0,
      'pageHeight': 595.0,
      'pageRotation': 90,
      'title': ' Scan ',
      'encrypted': false,
      'locked': false,
      'hasText': false,
      'annotationCount': 2,
      'creationDate': DateTime.utc(2026, 1, 2).millisecondsSinceEpoch.toDouble(),
    });
    expect(full.pdfVersion, '1.7');
    expect(full.pageCount, 3);
    expect(full.pageWidth, 595.0, reason: 'the rotation is applied');
    expect(full.pageHeight, 842.0);
    expect(full.title, 'Scan');
    expect(full.hasText, isFalse);
    expect(full.annotationCount, 2);
    expect(full.createdAt, DateTime.utc(2026, 1, 2));
  });

  test('damaged packages and legacy Office files never throw', () {
    final broken = inspector.inspectSync(write('broken.docx', [0x50, 0x4B, 3, 4, 1, 2, 3]));
    expect(broken.type, DocumentFileType.word);
    expect(broken.warnings, isNotEmpty);
    final legacy = inspector.inspectSync(write('old.doc', [0xD0, 0xCF, 0x11, 0xE0, 0, 0, 0, 0]));
    expect(legacy.typeLabel, 'Word document (DOC)');
    expect(legacy.warnings, isEmpty);
    expect(() => inspector.inspectSync('${dir.path}/missing.pdf'), throwsA(isA<MediaInspectorException>()));
  });

  test('photo details from ImageIO become plain facts; bad coordinates are dropped', () {
    final info = PhotoFileInfo.fromNative(
      {
        'uti': 'com.adobe.raw-image',
        'make': 'Apple',
        'model': 'iPhone 17 Pro',
        'width': 8064,
        'height': 6048,
        'depth': 12,
        'fNumber': 1.78,
        'exposureTime': 0.008,
        'iso': 80,
        'dateTimeOriginal': '2026:10:03 09:41:22',
        'offsetTimeOriginal': '+01:00',
        'latitude': 51.5,
        'longitude': -0.14,
        'altitude': -3.0,
        'livePhoto': false,
        'hdrTransfer': 'PQ',
      },
      path: '/x/IMG_1.DNG',
      fileName: 'IMG_1.DNG',
      sizeBytes: 1000,
    );
    expect(info.format, 'Apple ProRAW (DNG)');
    expect(info.megapixels, closeTo(48.77, 0.01));
    expect(info.takenAt, DateTime(2026, 10, 3, 9, 41, 22));
    expect(info.takenOffset, '+01:00');
    expect(info.location, const MediaLocation(latitude: 51.5, longitude: -0.14, altitude: -3));
    expect(info.livePhoto, isFalse);
    expect(info.hdr, 'HDR (PQ)');
    expect(info.toString(), isNot(contains('51.5')));

    expect(MediaLocation.of(0, 0), isNull);
    expect(MediaLocation.of(91, 10), isNull);
    expect(MediaLocation.parseIso6709('+35.6762+139.6503/')?.longitude, 139.6503);
    expect(MediaLocation.parseIso6709('nowhere'), isNull);
    expect(PhotoFileInfo.parseExifDate('0000:00:00 00:00:00'), isNull);
  });
}
