// VerifiedDownload against a loopback server (no network): a whole file, a resume with Range, a
// server that ignores Range, a hash mismatch, a transient 503, an unreachable host and cancel.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dovo_data/download.dart';
import 'package:test/test.dart';

/// Serves one body; can ignore Range, fail with a status a few times, or cut the body short.
final class _Server {
  _Server._(this._server, this.body);

  static Future<_Server> start(Uint8List body) async => _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), body)
    .._listen();

  final HttpServer _server;
  Uint8List body;
  bool ignoreRange = false;
  int failWith = 0;
  int failCount = 0;
  final List<String?> ranges = [];

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}/font.ttf');

  void _listen() {
    _server.listen((request) async {
      final response = request.response;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      ranges.add(range);
      if (failCount > 0) {
        failCount--;
        response.statusCode = failWith;
        await response.close();
        return;
      }
      final m = range == null || ignoreRange ? null : RegExp(r'bytes=(\d+)-').firstMatch(range);
      if (m != null) {
        final start = int.parse(m.group(1)!);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${body.length - 1}/${body.length}');
        response.contentLength = body.length - start;
        response.add(body.sublist(start));
      } else {
        response.contentLength = body.length;
        response.add(body);
      }
      await response.close();
    });
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  late Directory dir;
  late Uint8List body;
  late _Server server;

  DownloadTarget target({String? sha}) => DownloadTarget(
        url: 'https://example.invalid/font.ttf',
        bytes: body.length,
        sha256: sha ?? sha256.convert(body).toString(),
        partPath: '${dir.path}/font.ttf.part',
        sidecarPath: '${dir.path}/font.ttf.part.json',
        revision: 1,
      );

  VerifiedDownload downloader() => VerifiedDownload(config: DownloadTransferConfig(retryBackoff: const [Duration.zero], delay: (_) async {}));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('dv_download_');
    body = Uint8List.fromList(List<int>.generate(50000, (i) => (i * 31) & 0xff));
    server = await _Server.start(body);
  });

  tearDown(() async {
    await server.close();
    await dir.delete(recursive: true);
  });

  test('downloads and verifies the whole file; progress reaches the size', () async {
    final seen = <int>[];
    await downloader().fetch(target(), url: server.url, onProgress: (w, {required force}) => seen.add(w));
    expect(File(target().partPath).readAsBytesSync(), body);
    expect(seen.last, body.length);
    expect(server.ranges, [null]);
  });

  test('resumes a partial with a matching sidecar using Range', () async {
    final t = target();
    File(t.partPath).writeAsBytesSync(body.sublist(0, 20000));
    await writeStringAtomic(
      t.sidecarPath,
      PartialSidecar(url: t.url, bytes: t.bytes, sha256: t.sha256, written: 20000, updatedAt: DateTime.now(), catalogRevision: 1).encode(),
    );
    await downloader().fetch(t, url: server.url);
    expect(server.ranges, ['bytes=20000-']);
    expect(File(t.partPath).readAsBytesSync(), body);
  });

  test('a partial of another revision is discarded, never resumed', () async {
    final t = target();
    File(t.partPath).writeAsBytesSync(body.sublist(0, 20000));
    await writeStringAtomic(
      t.sidecarPath,
      PartialSidecar(url: t.url, bytes: t.bytes, sha256: t.sha256, written: 20000, updatedAt: DateTime.now(), catalogRevision: 0).encode(),
    );
    await downloader().fetch(t, url: server.url);
    expect(server.ranges, [null]);
  });

  test('a server that ignores Range restarts from zero', () async {
    server.ignoreRange = true;
    final t = target();
    File(t.partPath).writeAsBytesSync(body.sublist(0, 20000));
    await writeStringAtomic(
      t.sidecarPath,
      PartialSidecar(url: t.url, bytes: t.bytes, sha256: t.sha256, written: 20000, updatedAt: DateTime.now(), catalogRevision: 1).encode(),
    );
    await downloader().fetch(t, url: server.url);
    expect(File(t.partPath).readAsBytesSync(), body);
  });

  test('a hash mismatch deletes the partial and fails with checksumMismatch', () async {
    var corrupt = 0;
    final t = target(sha: '0' * 64);
    await expectLater(
      downloader().fetch(t, url: server.url, onCorrupt: () => corrupt++),
      throwsA(const DownloadFailure(DownloadFailureKind.checksumMismatch)),
    );
    expect(corrupt, 1);
    expect(File(t.partPath).existsSync(), isFalse);
  });

  test('a transient 503 is retried; a 404 is not', () async {
    server
      ..failWith = 503
      ..failCount = 1;
    await downloader().fetch(target(), url: server.url);
    expect(server.ranges, hasLength(2));

    await VerifiedDownload.deleteQuietly(target().partPath);
    server
      ..failWith = 404
      ..failCount = 5;
    await expectLater(downloader().fetch(target(), url: server.url), throwsA(const DownloadFailure(DownloadFailureKind.server)));
  });

  test('an unreachable host is offline', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    Object? error;
    try {
      await downloader().fetch(target(), url: Uri.parse('http://127.0.0.1:$port/x'));
    } on Object catch (e) {
      error = e;
    }
    expect(VerifiedDownload.kindOf(error!), DownloadFailureKind.offline);
  });

  test('cancel stops the fetch with DownloadCancelled', () async {
    final d = downloader()..cancel();
    await expectLater(d.fetch(target(), url: server.url), throwsA(isA<DownloadCancelled>()));
    expect(VerifiedDownload.kindOf(const DownloadCancelled()), DownloadFailureKind.cancelled);
  });

  test('sha256OfFile hashes in an isolate', () async {
    final f = File('${dir.path}/x')..writeAsBytesSync(body);
    expect(await sha256OfFile(f.path), sha256.convert(body).toString());
  });
}
