import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Uint8List _makeZip(
  List<({String name, List<int> data, bool deflate})> files,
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
    const flags = 0x0800;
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
    cd.setUint32(42, localOffset, Endian.little);

    cdRecords.add([...cd.buffer.asUint8List(), ...nameBytes]);
  }

  final cdOffset = localChunks.length;
  final cdBytes = [for (final r in cdRecords) ...r];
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

final class _FakeMergePort implements VideoMergePort {
  List<String>? lastInputs;
  bool cancelCalled = false;
  Completer<void>? gate;

  @override
  Future<VideoMergeResult> mergeToMp4(
    List<String> inputPathOrUris,
    String outputPath, {
    void Function(double progress)? onProgress,
  }) async {
    lastInputs = inputPathOrUris;
    if (gate != null) {
      await gate!.future;
      if (cancelCalled) {
        return const VideoMergeResult.failed(cancelled: true);
      }
    }
    await File(outputPath).writeAsBytes(utf8.encode('merged-mp4-bytes'));
    return VideoMergeResult.done(outputPath);
  }

  @override
  Future<void> cancelMerge() async {
    cancelCalled = true;
    if (gate != null && !gate!.isCompleted) {
      gate!.complete();
    }
  }
}

void main() {
  test('ZipStreamProxy serves HTTP Range requests for stored entries without extracting', () async {
    final payload = List<int>.generate(4096, (i) => i & 0xff);
    final zip = _makeZip([
      (name: 'part1.mp4', data: payload, deflate: false),
    ]);
    final source = MemoryZipByteSource(zip);
    final info = await ZipInspector.inspect(source, archiveName: 'pack.zip');
    final refs = await ZipStreamProxy.instance.registerMediaSequence(
      source,
      info.orderedVideos,
      archiveTitle: 'pack.zip',
      groupKey: 'test_proxy',
      ownSource: true,
    );
    addTearDown(() => ZipStreamProxy.instance.releaseGroup('test_proxy'));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final req = await client.getUrl(Uri.parse(refs.single.pathOrUri));
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
    final res = await req.close();
    expect(res.statusCode, HttpStatus.partialContent);
    expect(res.headers.value(HttpHeaders.contentRangeHeader), 'bytes 100-199/4096');
    final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    expect(body, payload.sublist(100, 200));
  });

  test('ZipExtractor extracts stored & deflated entries, deduplicates, and deletes archive', () async {
    final tmp = await Directory.systemTemp.createTemp('dovo_zip_ext_test_');
    addTearDown(() => tmp.delete(recursive: true));

    final store = await LibraryStore.open(
      root: p.join(tmp.path, 'lib'),
      background: false,
    );
    addTearDown(store.close);
    final imports = ImportService(store: store);
    addTearDown(imports.dispose);

    final archiveFile = File(p.join(tmp.path, 'mixed.zip'));
    final videoBytes = utf8.encode('fake-mp4-payload-12345');
    final pdfBytes = utf8.encode('%PDF-1.4\n1 0 obj\n<<>>\nendobj\n');
    await archiveFile.writeAsBytes(
      _makeZip([
        (name: 'clip.mp4', data: videoBytes, deflate: false),
        (name: 'doc.pdf', data: pdfBytes, deflate: true),
      ]),
    );

    final source1 = LocalFileZipByteSource(archiveFile);
    final info = await ZipInspector.inspect(source1, archiveName: 'mixed.zip');

    // First extract keeping archive so we can verify dedup on second run.
    final first = await ZipExtractor.extractToLibrary(
      source: source1,
      entries: info.entries,
      imports: imports,
      deleteArchiveAfter: false,
      localArchiveFile: archiveFile,
    );
    await source1.close();

    expect(first.ok, isTrue);
    expect(first.importedEntries.length, 2);
    expect(first.deletedArchive, isFalse);
    expect(archiveFile.existsSync(), isTrue);

    // Second extract with deleteArchiveAfter = true: zero duplicate library rows,
    // archive gets deleted.
    final source2 = LocalFileZipByteSource(archiveFile);
    final second = await ZipExtractor.extractToLibrary(
      source: source2,
      entries: info.entries,
      imports: imports,
      deleteArchiveAfter: true,
      localArchiveFile: archiveFile,
    );
    await source2.close();

    expect(second.importedEntries, isEmpty);
    expect(second.dedupedEntries.length, 2);
    expect(second.deletedArchive, isTrue);
    expect(archiveFile.existsSync(), isFalse);
    expect(store.reader.allEntries().length, 2);
  });

  test('ZipExtractor merges stored videos via proxy URIs into one library MP4', () async {
    final tmp = await Directory.systemTemp.createTemp('dovo_zip_merge_test_');
    addTearDown(() => tmp.delete(recursive: true));

    final store = await LibraryStore.open(
      root: p.join(tmp.path, 'lib'),
      background: false,
    );
    addTearDown(store.close);
    final imports = ImportService(store: store);
    addTearDown(imports.dispose);

    final archiveFile = File(p.join(tmp.path, 'clips.zip'));
    await archiveFile.writeAsBytes(
      _makeZip([
        (name: 'part1.mp4', data: utf8.encode('clip-one'), deflate: false),
        (name: 'part2.mp4', data: utf8.encode('clip-two'), deflate: false),
      ]),
    );

    final mergePort = _FakeMergePort();
    final source = LocalFileZipByteSource(archiveFile);
    final info = await ZipInspector.inspect(source, archiveName: 'clips.zip');

    final outcome = await ZipExtractor.mergeVideosToLibrary(
      source: source,
      videos: info.orderedVideos,
      archiveTitle: 'clips.zip',
      imports: imports,
      mergePort: mergePort,
      deleteArchiveAfter: true,
      localArchiveFile: archiveFile,
    );
    await source.close();

    expect(outcome.error, isNull);
    expect(outcome.mergedEntry, isNotNull);
    expect(outcome.mergedEntry!.displayName, 'clips (Merged).mp4');
    expect(outcome.deletedArchive, isTrue);
    expect(mergePort.lastInputs, hasLength(2));
    expect(mergePort.lastInputs!.first, startsWith('http://127.0.0.1:'));
  });

  test('ZipStreamProxy.registerMergedStream serves .dovomerge manifest with remote non-history MediaRef',
      () async {
    final zip = _makeZip([
      (name: 'Season/Ep02.mkv', data: utf8.encode('video-two'), deflate: false),
      (name: 'Season/Ep01.mkv', data: utf8.encode('video-one'), deflate: false),
    ]);
    final source = MemoryZipByteSource(zip);
    final info = await ZipInspector.inspect(source, archiveName: 'Show.zip');
    var released = 0;
    final ref = await ZipStreamProxy.instance.registerMergedStream(
      source,
      info.orderedVideos,
      archiveTitle: 'Show.zip',
      groupKey: 'merged_test',
      ownSource: true,
      onRelease: () => released++,
    );

    expect(ref.isRemote, isTrue);
    expect(ref.recordHistory, isFalse);
    expect(ref.pathOrUri, endsWith('.dovomerge'));

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(Uri.parse(ref.pathOrUri));
    final res = await req.close();
    expect(res.statusCode, HttpStatus.ok);
    final body = await utf8.decodeStream(res);
    final manifest = jsonDecode(body) as Map<String, dynamic>;
    final items = (manifest['items'] as List).cast<Map<String, dynamic>>();
    expect(items.map((e) => e['title']), ['Ep01', 'Ep02']);
    expect(items.every((e) => (e['url'] as String).startsWith('http://127.0.0.1:')), isTrue);

    await ZipStreamProxy.instance.releaseGroup('merged_test');
    expect(released, 1);

    final reqAfter = await client.getUrl(Uri.parse(ref.pathOrUri));
    final resAfter = await reqAfter.close();
    expect(resAfter.statusCode, HttpStatus.notFound);
    await resAfter.drain<void>();
  });

  test('ZipExtractor.mergeVideosToLibrary cancels mid-merge without deleting archive or importing',
      () async {
    final tmp = await Directory.systemTemp.createTemp('dovo_zip_cancel_');
    addTearDown(() => tmp.delete(recursive: true));

    final store = await LibraryStore.open(
      root: p.join(tmp.path, 'lib'),
      background: false,
    );
    addTearDown(store.close);
    final imports = ImportService(store: store);
    addTearDown(imports.dispose);

    final archiveFile = File(p.join(tmp.path, 'clips.zip'));
    await archiveFile.writeAsBytes(
      _makeZip([
        (name: 'ep1.mp4', data: utf8.encode('clip-one'), deflate: false),
        (name: 'ep2.mp4', data: utf8.encode('clip-two'), deflate: false),
      ]),
    );

    final mergePort = _FakeMergePort()..gate = Completer<void>();
    var cancelled = false;
    final source = LocalFileZipByteSource(archiveFile);
    final info = await ZipInspector.inspect(source, archiveName: 'clips.zip');

    final future = ZipExtractor.mergeVideosToLibrary(
      source: source,
      videos: info.orderedVideos,
      archiveTitle: 'clips.zip',
      imports: imports,
      mergePort: mergePort,
      deleteArchiveAfter: true,
      localArchiveFile: archiveFile,
      isCancelled: () => cancelled,
    );

    await Future<void>.delayed(const Duration(milliseconds: 50));
    cancelled = true;
    await mergePort.cancelMerge();

    final outcome = await future;
    await source.close();

    expect(outcome.cancelled, isTrue);
    expect(outcome.mergedEntry, isNull);
    expect(outcome.deletedArchive, isFalse);
    expect(outcome.error, isNull);
    expect(archiveFile.existsSync(), isTrue);
    expect(store.reader.allEntries(), isEmpty);
  });

  test('ZipStreamProxy.registerMergedStream resolves header offsets lazily on first GET (zero upfront reads)',
      () async {
    final tmp = await Directory.systemTemp.createTemp('dovo_lazy_proxy_');
    addTearDown(() async {
      await ZipStreamProxy.instance.dispose();
      await tmp.delete(recursive: true);
    });

    final ep1 = utf8.encode('EPISODE_ONE_DATA');
    final ep2 = utf8.encode('EPISODE_TWO_DATA');
    final archiveFile = File(p.join(tmp.path, 'lazy.zip'));
    archiveFile.writeAsBytesSync(
      _makeZip([
        (name: 'S01E01.mkv', data: ep1, deflate: false),
        (name: 'S01E02.mkv', data: ep2, deflate: false),
      ]),
    );

    final inner = LocalFileZipByteSource(archiveFile);
    final counting = _CountingZipSource(inner);
    final info = await ZipInspector.inspect(counting, archiveName: 'lazy.zip');
    counting.rangeReads = 0;

    final merged = await ZipStreamProxy.instance.registerMergedStream(
      counting,
      info.orderedVideos,
      archiveTitle: 'lazy.zip',
      groupKey: 'lazy_group',
      ownSource: true,
    );

    // Registering N episodes for merged playback performs 0 upfront Range reads.
    expect(counting.rangeReads, 0);
    expect(merged.pathOrUri, endsWith('.dovomerge'));

    final client = HttpClient();
    addTearDown(client.close);
    final mReq = await client.getUrl(Uri.parse(merged.pathOrUri));
    final mRes = await mReq.close();
    final manifest = jsonDecode(await mRes.transform(utf8.decoder).join()) as Map<String, dynamic>;
    final ep1Url = (manifest['items'] as List).first['url'] as String;

    final eReq = await client.getUrl(Uri.parse(ep1Url));
    final eRes = await eReq.close();
    final body = await eRes.fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
    expect(body, ep1);
    expect(counting.rangeReads, greaterThan(0));
  });
}

final class _CountingZipSource extends ZipByteSource {
  _CountingZipSource(this._inner);
  final ZipByteSource _inner;
  int rangeReads = 0;

  @override
  Future<int> get length => _inner.length;

  @override
  Future<Uint8List> readRange(int offset, int byteCount) {
    rangeReads++;
    return _inner.readRange(offset, byteCount);
  }

  @override
  Stream<Uint8List> streamRange(
    int offset,
    int byteCount, {
    int chunkSize = 256 * 1024,
  }) {
    rangeReads++;
    return _inner.streamRange(offset, byteCount, chunkSize: chunkSize);
  }

  @override
  Future<void> close() => _inner.close();
}
