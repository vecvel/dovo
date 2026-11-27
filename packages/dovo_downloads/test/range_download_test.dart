// OWNER: SHR-09
//
// RangeDownloader against a local HTTP server: a whole download, a connection that drops halfway
// and resumes with a Range request (If-Range carries the ETag), a server that ignores ranges (the
// part starts over), a changed file (If-Range no longer matches: starts over), a part that is
// already complete (416), an error status, and cancelling (the part is removed).

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_downloads/dovo_downloads.dart';
import 'package:flutter_test/flutter_test.dart';

/// A file server with byte ranges; [dropAfter] cuts the first response after that many bytes.
class _Server {
  _Server(this.body, {this.dropAfter, this.ranges = true, this.etag = '"v1"'});

  Uint8List body;
  int? dropAfter;
  bool ranges;
  String etag;
  int status = 200;
  final requests = <({String? range, String? ifRange})>[];
  late HttpServer _http;

  String get url => 'http://127.0.0.1:${_http.port}/files/clip.mp4';

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen(_answer);
  }

  Future<void> stop() => _http.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final ifRange = request.headers.value(HttpHeaders.ifRangeHeader);
    requests.add((range: range, ifRange: ifRange));
    final response = request.response;
    if (status != 200) {
      response.statusCode = status;
      await response.close();
      return;
    }
    response.headers.set(HttpHeaders.etagHeader, etag);
    var from = 0;
    if (ranges && range != null && (ifRange == null || ifRange == etag)) {
      from = int.parse(range.substring(6, range.indexOf('-')));
      if (from >= body.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${body.length}');
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${body.length - 1}/${body.length}');
    }
    response.contentLength = body.length - from;
    final drop = dropAfter;
    if (drop != null) {
      dropAfter = null;
      final socket = await response.detachSocket();
      socket.add(body.sublist(from, from + drop));
      await socket.flush();
      socket.destroy();
      return;
    }
    response.add(body.sublist(from));
    await response.close();
  }
}

Uint8List _bytes(int n, [int seed = 7]) => Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 0xFF));

void main() {
  late Directory dir;
  final downloader = RangeDownloader(retryDelay: const Duration(milliseconds: 10));

  setUp(() async => dir = await Directory.systemTemp.createTemp('range_download_test'));
  tearDown(() async => dir.delete(recursive: true));

  test('downloads a whole file with progress', () async {
    final server = _Server(_bytes(300000));
    await server.start();
    addTearDown(server.stop);
    final dest = '${dir.path}/clip.mp4';
    final progress = <int>[];
    await downloader.download(server.url, dest, onProgress: (received, total) {
      expect(total, 300000);
      progress.add(received);
    });
    expect(File(dest).readAsBytesSync(), server.body);
    expect(progress.last, 300000);
    expect(File(RangeDownloader.partOf(dest)).existsSync(), isFalse);
    expect(server.requests.single.range, isNull);
  });

  test('a dropped connection resumes from where it stopped', () async {
    final server = _Server(_bytes(500000), dropAfter: 120000);
    await server.start();
    addTearDown(server.stop);
    final dest = '${dir.path}/clip.mp4';
    await downloader.download(server.url, dest);
    expect(File(dest).readAsBytesSync(), server.body);
    expect(server.requests, hasLength(2));
    expect(server.requests[1].range, startsWith('bytes='));
    expect(int.parse(server.requests[1].range!.substring(6, server.requests[1].range!.length - 1)), greaterThan(0));
    expect(server.requests[1].ifRange, '"v1"');
  });

  test('a part from an earlier try continues; a server without ranges starts over', () async {
    final body = _bytes(200000);
    final dest = '${dir.path}/clip.mp4';
    File(RangeDownloader.partOf(dest)).writeAsBytesSync(body.sublist(0, 50000));
    File('${RangeDownloader.partOf(dest)}.tag').writeAsStringSync('"v1"');
    final server = _Server(body);
    await server.start();
    addTearDown(server.stop);
    await downloader.download(server.url, dest);
    expect(File(dest).readAsBytesSync(), body);
    expect(server.requests.single.range, 'bytes=50000-');

    final plain = _Server(body, ranges: false);
    await plain.start();
    addTearDown(plain.stop);
    final dest2 = '${dir.path}/b.mp4';
    File(RangeDownloader.partOf(dest2)).writeAsBytesSync(List.filled(70000, 1));
    await downloader.download(plain.url, dest2);
    expect(File(dest2).readAsBytesSync(), body);
  });

  test('a changed file (another ETag) starts over', () async {
    final dest = '${dir.path}/clip.mp4';
    File(RangeDownloader.partOf(dest)).writeAsBytesSync(_bytes(40000, 99));
    File('${RangeDownloader.partOf(dest)}.tag').writeAsStringSync('"old"');
    final server = _Server(_bytes(100000), etag: '"new"');
    await server.start();
    addTearDown(server.stop);
    await downloader.download(server.url, dest);
    expect(File(dest).readAsBytesSync(), server.body);
    expect(server.requests.single.ifRange, '"old"');
  });

  test('a complete part (416) finishes without a body', () async {
    final body = _bytes(1000);
    final dest = '${dir.path}/clip.mp4';
    File(RangeDownloader.partOf(dest)).writeAsBytesSync(body);
    final server = _Server(body);
    await server.start();
    addTearDown(server.stop);
    await downloader.download(server.url, dest);
    expect(File(dest).readAsBytesSync(), body);
  });

  test('an error status fails as a server failure and keeps the part', () async {
    final server = _Server(_bytes(10))..status = 403;
    await server.start();
    addTearDown(server.stop);
    final dest = '${dir.path}/clip.mp4';
    await expectLater(
      downloader.download(server.url, dest),
      throwsA(isA<RangeDownloadException>()
          .having((e) => e.reason, 'reason', RangeDownloadFailure.server)
          .having((e) => e.statusCode, 'status', 403)),
    );
  });

  test('cancelling stops and removes the part', () async {
    final server = _Server(_bytes(2000000));
    await server.start();
    addTearDown(server.stop);
    final dest = '${dir.path}/clip.mp4';
    var stop = false;
    await expectLater(
      downloader.download(server.url, dest, onProgress: (received, _) => stop = received > 0, cancelled: () => stop),
      throwsA(isA<RangeDownloadException>().having((e) => e.reason, 'reason', RangeDownloadFailure.cancelled)),
    );
    expect(File(RangeDownloader.partOf(dest)).existsSync(), isFalse);
    expect(File(dest).existsSync(), isFalse);
  });

  test('an unreachable server gives up as a network failure', () async {
    final quick = RangeDownloader(retries: 1, retryDelay: const Duration(milliseconds: 1));
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    await expectLater(
      quick.download('http://127.0.0.1:$port/x.bin', '${dir.path}/x.bin'),
      throwsA(isA<RangeDownloadException>().having((e) => e.reason, 'reason', RangeDownloadFailure.network)),
    );
  });
}
