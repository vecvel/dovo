import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _buildTestZip(
  List<({String name, List<int> data, bool deflate, bool encrypted})> files,
) {
  final localChunks = <int>[];
  final cdRecords = <List<int>>[];

  for (final file in files) {
    final nameBytes = utf8.encode(file.name);
    final rawPayload = Uint8List.fromList(file.data);
    final payload = file.deflate
        ? Uint8List.fromList(ZLibEncoder(raw: true).convert(rawPayload))
        : rawPayload;
    final method = file.deflate ? 8 : 0;
    final flags = 0x0800 | (file.encrypted ? 0x0001 : 0);
    final localOffset = localChunks.length;
    final crc = _crc32(rawPayload);

    final lfh = ByteData(30);
    lfh.setUint32(0, 0x04034b50, Endian.little);
    lfh.setUint16(4, 20, Endian.little);
    lfh.setUint16(6, flags, Endian.little);
    lfh.setUint16(8, method, Endian.little);
    lfh.setUint32(14, crc, Endian.little);
    lfh.setUint32(18, payload.length, Endian.little);
    lfh.setUint32(22, rawPayload.length, Endian.little);
    lfh.setUint16(26, nameBytes.length, Endian.little);
    lfh.setUint16(28, 0, Endian.little);

    localChunks
      ..addAll(lfh.buffer.asUint8List())
      ..addAll(nameBytes)
      ..addAll(payload);

    final cd = ByteData(46);
    cd.setUint32(0, 0x02014b50, Endian.little);
    cd.setUint16(4, 20, Endian.little);
    cd.setUint16(6, 20, Endian.little);
    cd.setUint16(8, flags, Endian.little);
    cd.setUint16(10, method, Endian.little);
    cd.setUint32(16, crc, Endian.little);
    cd.setUint32(20, payload.length, Endian.little);
    cd.setUint32(24, rawPayload.length, Endian.little);
    cd.setUint16(28, nameBytes.length, Endian.little);
    cd.setUint16(30, 0, Endian.little);
    cd.setUint16(32, 0, Endian.little);
    cd.setUint32(42, localOffset, Endian.little);

    final cdRecord = <int>[
      ...cd.buffer.asUint8List(),
      ...nameBytes,
    ];
    cdRecords.add(cdRecord);
  }

  final cdOffset = localChunks.length;
  final cdBytes = <int>[for (final r in cdRecords) ...r];
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(8, cdRecords.length, Endian.little);
  eocd.setUint16(10, cdRecords.length, Endian.little);
  eocd.setUint32(12, cdBytes.length, Endian.little);
  eocd.setUint32(16, cdOffset, Endian.little);

  return Uint8List.fromList([
    ...localChunks,
    ...cdBytes,
    ...eocd.buffer.asUint8List(),
  ]);
}

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      final mask = -(crc & 1);
      crc = (crc >>> 1) ^ (0xedb88320 & mask);
    }
  }
  return (~crc) & 0xffffffff;
}

void main() {
  test('inspects video-only ZIP with natural sort and skips __MACOSX', () async {
    final zipBytes = _buildTestZip([
      (name: '__MACOSX/._ep10.mp4', data: [1, 2, 3], deflate: false, encrypted: false),
      (name: 'Season/ep10.mp4', data: utf8.encode('video-10'), deflate: false, encrypted: false),
      (name: 'Season/ep2.mp4', data: utf8.encode('video-2'), deflate: false, encrypted: false),
    ]);

    final source = MemoryZipByteSource(zipBytes);
    addTearDown(source.close);
    final info = await ZipInspector.inspect(source, archiveName: 'Season.zip');

    expect(info.onlyVideos, isTrue);
    expect(info.allVideosStored, isTrue);
    expect(info.hasEncrypted, isFalse);
    expect(info.entries.length, 2);
    expect(info.orderedVideos.map((e) => e.fileName), ['ep2.mp4', 'ep10.mp4']);

    final dataOffset = await ZipInspector.resolveDataOffset(
      source,
      info.orderedVideos.first,
    );
    final bytes = await source.readRange(
      dataOffset,
      info.orderedVideos.first.compressedSize,
    );
    expect(utf8.decode(bytes), 'video-2');
  });

  test('classifies mixed ZIP entries via HTTP Range without downloading whole file', () async {
    final zipBytes = _buildTestZip([
      (name: 'clip.mov', data: List<int>.filled(32 * 1024, 0x41), deflate: false, encrypted: false),
      (name: 'cover.jpg', data: List<int>.filled(32, 0x42), deflate: true, encrypted: false),
      (name: 'notes.pdf', data: List<int>.filled(48, 0x43), deflate: true, encrypted: false),
      (name: 'song.mp3', data: List<int>.filled(24, 0x44), deflate: false, encrypted: false),
    ]);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var totalSent = 0;

    server.listen((req) async {
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final parts = rangeHeader.substring(6).split('-');
        final start = int.parse(parts[0]);
        final end = int.parse(parts[1]);
        final slice = zipBytes.sublist(start, end + 1);
        totalSent += slice.length;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${zipBytes.length}',
        );
        req.response.headers.contentLength = slice.length;
        req.response.add(slice);
      } else {
        totalSent += zipBytes.length;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentLength = zipBytes.length;
        req.response.add(zipBytes);
      }
      await req.response.close();
    });

    final source = HttpRangeZipByteSource(
      Uri.parse('http://127.0.0.1:${server.port}/bundle.zip'),
    );
    addTearDown(source.close);

    final inspection = await ZipInspector.inspect(
      source,
      archiveName: 'bundle.zip',
    );
    expect(inspection.onlyVideos, isFalse);
    expect(inspection.videos.single.kind, FileKind.video);
    expect(inspection.photos.single.kind, FileKind.photo);
    expect(inspection.documents.single.kind, FileKind.document);
    expect(inspection.audio.single.kind, FileKind.audio);
    expect(totalSent, lessThanOrEqualTo(zipBytes.length));
  });

  test('inspects ZIP when EOCD is followed by trailing zero padding', () async {
    final baseZip = _buildTestZip([
      (name: 'ep01.mkv', data: utf8.encode('mkv-stream'), deflate: false, encrypted: false),
    ]);
    final paddedZip = Uint8List.fromList([...baseZip, 0, 0, 0, 0]);
    final source = MemoryZipByteSource(paddedZip);
    addTearDown(source.close);

    final inspection = await ZipInspector.inspect(source, archiveName: 'padded.zip');
    expect(inspection.onlyVideos, isTrue);
    expect(inspection.allVideosStored, isTrue);
    expect(inspection.orderedVideos.single.fileName, 'ep01.mkv');
  });
}
