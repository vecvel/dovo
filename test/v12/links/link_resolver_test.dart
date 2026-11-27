// OWNER: §3B Open any link
//
// The link resolver against a real loopback HTTP server: stream schemes and manifests are video
// without a request; otherwise the Content-Type decides, then the first bytes, then the extension
// of the served name (Content-Disposition, the URL after redirects, the URL as given); HTTP errors
// and web pages say why nothing opens them, while a media link keeps going to the player. Plain
// `test`s: no widget binding, so the real HttpClient talks to the local server.

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';

import 'package:dovo_features/links.dart';
import 'package:dovo_library/dovo_library.dart' show DocumentKind;
import 'package:flutter_test/flutter_test.dart';

/// One answer of the test server.
class _Route {
  const _Route({this.status = 200, this.type, this.body = const [], this.disposition, this.redirect});

  final int status;
  final String? type;
  final List<int> body;
  final String? disposition;
  final String? redirect;
}

List<int> _ascii(String s) => latin1.encode(s);

final List<int> _png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, ..._ascii('IHDR'), ...List.filled(64, 0)];
final List<int> _jpeg = [0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(64, 1)];
final List<int> _pdf = _ascii('%PDF-1.7\n%\xE2\xE3\xCF\xD3\n1 0 obj\n<<>>\nendobj\n');
List<int> _ftyp(String major, [List<String> compatible = const []]) {
  final size = 16 + 4 * compatible.length;
  return [0, 0, 0, size, ..._ascii('ftyp'), ..._ascii(major), 0, 0, 0, 0, for (final c in compatible) ..._ascii(c), ...List.filled(32, 0)];
}

/// A ZIP whose first entry is [name] holding [stored] (uncompressed), then [rest].
List<int> _zip(String name, String stored, [String rest = '']) {
  final data = _ascii(stored);
  return [
    ..._ascii('PK\x03\x04'), 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
    data.length, 0, 0, 0, data.length, 0, 0, 0, name.length, 0, 0, 0,
    ..._ascii(name), ...data, ..._ascii(rest),
  ];
}

void main() {
  late HttpServer server;
  final routes = <String, _Route>{};
  final ranges = <String?>[];

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      ranges.add(request.headers.value(HttpHeaders.rangeHeader));
      final route = routes[request.uri.path] ?? const _Route(status: 404);
      final response = request.response..statusCode = route.status;
      if (route.redirect != null) response.headers.set(HttpHeaders.locationHeader, route.redirect!);
      if (route.type != null) response.headers.set(HttpHeaders.contentTypeHeader, route.type!);
      if (route.disposition != null) response.headers.set('content-disposition', route.disposition!);
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null && route.status == 200 && route.body.isNotEmpty) {
        final end = int.parse(range.substring(range.indexOf('-') + 1));
        final slice = route.body.take(end + 1).toList();
        response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-${slice.length - 1}/${route.body.length}')
          ..contentLength = slice.length
          ..add(slice);
      } else {
        response
          ..contentLength = route.body.length
          ..add(route.body);
      }
      await response.close();
    });
  });

  tearDownAll(() => server.close(force: true));
  setUp(() {
    routes.clear();
    ranges.clear();
  });

  Uri at(String path) => Uri.parse('http://${server.address.host}:${server.port}$path');
  Future<LinkResolution> resolve(String path) => resolveLink(at(path), probe: const HttpLinkProbe(timeout: Duration(seconds: 5)));

  group('streams', () {
    test('stream schemes and manifests are video without a request', () async {
      final probe = _CountingProbe();
      for (final link in [
        'rtsp://camera.example.com:554/stream1',
        'rtmp://live.example.com/app/key',
        'srt://ingest.example.com:9000',
        'udp://239.0.0.1:1234',
        'rtp://239.0.0.2:5004',
        'mms://broadcast.example.com/live',
        'https://cdn.example.com/live/master.m3u8',
        'https://cdn.example.com/dash/manifest.mpd?token=1',
        'https://cdn.example.com/smooth/video.ism/Manifest',
      ]) {
        final r = await resolveLink(Uri.parse(link), probe: probe);
        expect(r.kind, LinkKind.video, reason: link);
        expect(r.decidedBy, LinkDecidedBy.stream, reason: link);
      }
      expect(probe.calls, 0);
    });

    test('an HLS playlist or a DASH manifest is video whatever it is served as', () async {
      routes['/live'] = _Route(type: 'text/plain', body: _ascii('#EXTM3U\n#EXT-X-VERSION:3\n'));
      routes['/hls'] = _Route(type: 'application/vnd.apple.mpegurl', body: _ascii('#EXTM3U\n'));
      routes['/dash'] = _Route(type: 'application/xml', body: _ascii('<?xml version="1.0"?>\n<MPD xmlns="urn:mpeg:dash:schema:mpd:2011">'));
      expect((await resolve('/live')).kind, LinkKind.video);
      expect((await resolve('/hls')).decidedBy, LinkDecidedBy.contentType);
      final dash = await resolve('/dash');
      expect(dash.kind, LinkKind.video);
      expect(dash.decidedBy, LinkDecidedBy.content);
    });
  });

  group('Content-Type', () {
    test('decides first and names the file with its extension', () async {
      routes['/p/12'] = _Route(type: 'image/jpeg', body: _jpeg);
      routes['/doc.php'] = _Route(type: 'application/pdf; charset=binary', body: _pdf);
      routes['/clip'] = _Route(type: 'video/mp4', body: _ftyp('isom'));
      routes['/song'] = _Route(type: 'audio/mpeg', body: _ascii('ID3\x04\x00'));
      routes['/report'] = _Route(type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document', body: _zip('[Content_Types].xml', '<Types/>'));
      routes['/data.csv'] = _Route(type: 'text/csv', body: _ascii('a,b\n1,2\n'));

      final photo = await resolve('/p/12');
      expect((photo.kind, photo.decidedBy, photo.fileName, photo.mimeType), (LinkKind.image, LinkDecidedBy.contentType, '12.jpg', 'image/jpeg'));

      final pdf = await resolve('/doc.php');
      expect((pdf.kind, pdf.docKind, pdf.fileName), (LinkKind.document, DocumentKind.pdf, 'doc.pdf'));

      expect((await resolve('/clip')).kind, LinkKind.video);
      expect((await resolve('/song')).kind, LinkKind.audio);

      final word = await resolve('/report');
      expect((word.kind, word.docKind, word.fileName), (LinkKind.document, DocumentKind.word, 'report.docx'));

      final csv = await resolve('/data.csv');
      expect((csv.kind, csv.docKind, csv.fileName), (LinkKind.document, DocumentKind.text, 'data.csv'));
    });

    test('wins over a contradicting extension', () async {
      routes['/photo.pdf'] = _Route(type: 'image/png', body: _png);
      final r = await resolve('/photo.pdf');
      expect((r.kind, r.decidedBy, r.fileName), (LinkKind.image, LinkDecidedBy.contentType, 'photo.png'));
    });

    test('a web page opens nowhere and says so', () async {
      routes['/watch'] = _Route(type: 'text/html; charset=utf-8', body: _ascii('<!doctype html><html>'));
      routes['/movie.mp4'] = _Route(type: 'text/html', body: _ascii('<html><body>Not here'));
      for (final path in ['/watch', '/movie.mp4']) {
        final r = await resolve(path);
        expect((r.kind, r.problem), (LinkKind.unknown, LinkProblem.webPage), reason: path);
        expect(r.message, contains('web page'));
      }
    });

    test('asks for the first bytes only and reads the size from Content-Range', () async {
      routes['/big.jpg'] = _Route(type: 'image/jpeg', body: [..._jpeg, ...List.filled(20000, 7)]);
      final r = await resolve('/big.jpg');
      expect(ranges, ['bytes=0-4095']);
      expect(r.sizeBytes, _jpeg.length + 20000);
    });
  });

  group('magic bytes', () {
    test('decide when the type is generic or missing', () async {
      final cases = <String, (List<int>, LinkKind, String)>{
        '/a': (_pdf, LinkKind.document, 'application/pdf'),
        '/b': (_png, LinkKind.image, 'image/png'),
        '/c': (_jpeg, LinkKind.image, 'image/jpeg'),
        '/d': (_ftyp('heic', ['mif1', 'heic']), LinkKind.image, 'image/heic'),
        '/e': (_ftyp('avif', ['avif', 'mif1']), LinkKind.image, 'image/avif'),
        '/f': (_ftyp('isom', ['isom', 'avc1']), LinkKind.video, 'video/mp4'),
        '/g': (_ftyp('qt  '), LinkKind.video, 'video/quicktime'),
        '/h': ([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x82, 0x84, ..._ascii('webm'), 0, 0], LinkKind.video, 'video/webm'),
        '/i': ([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x82, 0x88, ..._ascii('matroska')], LinkKind.video, 'video/x-matroska'),
        '/j': (_ascii('RIFF\x00\x00\x00\x00WEBPVP8 '), LinkKind.image, 'image/webp'),
        '/k': (_ascii('ID3\x03\x00\x00'), LinkKind.audio, 'audio/mpeg'),
        '/l': (_ascii('fLaC\x00\x00'), LinkKind.audio, 'audio/flac'),
        '/m': (_ascii(r'{\rtf1\ansi'), LinkKind.document, 'application/rtf'),
        '/n': (_zip('mimetype', 'application/epub+zip', 'META-INF/container.xml'), LinkKind.document, 'application/epub+zip'),
        '/o': (_zip('[Content_Types].xml', '<Types/>', '_rels/.rels xl/workbook.xml'), LinkKind.document,
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'),
        '/p': (_zip('photos/a.txt', 'hello'), LinkKind.document, 'application/zip'),
        '/q': ([for (var i = 0; i < 3; i++) ...[0x47, ...List.filled(187, 0xFF)]], LinkKind.video, 'video/mp2t'),
      };
      cases.forEach((path, c) => routes[path] = _Route(type: 'application/octet-stream', body: c.$1));
      for (final MapEntry(key: path, value: c) in cases.entries) {
        final r = await resolve(path);
        expect((r.kind, r.decidedBy, r.mimeType), (c.$2, LinkDecidedBy.content, c.$3), reason: path);
      }
    });

    test('name the file and refine a ZIP served as a ZIP', () async {
      routes['/download'] = _Route(type: 'binary/octet-stream', body: _pdf);
      routes['/book'] = _Route(type: 'application/zip', body: _zip('mimetype', 'application/epub+zip'));
      expect((await resolve('/download')).fileName, 'download.pdf');
      final book = await resolve('/book');
      expect((book.mimeType, book.fileName), ('application/epub+zip', 'book.epub'));
    });

    test('an HTML page served as anything is a web page', () async {
      routes['/x'] = _Route(type: 'application/octet-stream', body: _ascii('\n  <!DOCTYPE html>\n<html lang="en">'));
      routes['/y'] = _Route(body: _ascii('<html><head><title>x</title>'));
      expect((await resolve('/x')).problem, LinkProblem.webPage);
      expect((await resolve('/y')).problem, LinkProblem.webPage);
    });
  });

  group('extension fallback', () {
    test('decides when neither the type nor the bytes do', () async {
      routes['/files/notes.docx'] = _Route(type: 'application/octet-stream', body: List.filled(64, 3));
      routes['/files/scan.TIF'] = _Route(type: 'application/octet-stream', body: _ascii('II*\x00rest'));
      routes['/files/raw.dng'] = _Route(body: _ascii('II*\x00rest'));
      final word = await resolve('/files/notes.docx');
      expect((word.kind, word.decidedBy, word.docKind, word.fileName), (LinkKind.document, LinkDecidedBy.extension, DocumentKind.word, 'notes.docx'));
      expect((await resolve('/files/scan.TIF')).kind, LinkKind.image);
      final raw = await resolve('/files/raw.dng');
      expect((raw.kind, raw.decidedBy, raw.fileName), (LinkKind.image, LinkDecidedBy.extension, 'raw.dng'));
    });

    test('plain text with nothing else to go on is a text document; unknown bytes open nowhere', () async {
      routes['/readme'] = _Route(type: 'text/plain; charset=utf-8', body: _ascii('Hello'));
      routes['/blob'] = _Route(type: 'application/octet-stream', body: List.filled(64, 9));
      final text = await resolve('/readme');
      expect((text.kind, text.docKind, text.fileName), (LinkKind.document, DocumentKind.text, 'readme.txt'));
      final blob = await resolve('/blob');
      expect((blob.kind, blob.problem), (LinkKind.unknown, LinkProblem.unsupported));
    });

    test('the Content-Disposition name comes first', () async {
      routes['/dl'] = _Route(
        type: 'application/octet-stream',
        body: List.filled(64, 3),
        disposition: "attachment; filename=\"fallback.bin\"; filename*=UTF-8''Quarterly%20Report.pptx",
      );
      routes['/dl2'] = _Route(type: 'application/pdf', body: _pdf, disposition: 'inline; filename="Menu.pdf"');
      final r = await resolve('/dl');
      expect((r.kind, r.docKind, r.fileName), (LinkKind.document, DocumentKind.powerpoint, 'Quarterly Report.pptx'));
      expect((await resolve('/dl2')).fileName, 'Menu.pdf');
      expect(contentDispositionFileName('attachment; filename="a b.txt"'), 'a b.txt');
      expect(contentDispositionFileName('attachment'), isNull);
    });
  });

  group('redirects', () {
    test('are followed; the final URL names the file', () async {
      routes['/s/abc'] = const _Route(status: 302, redirect: '/files/2026/scan.pdf');
      routes['/files/2026/scan.pdf'] = _Route(type: 'application/octet-stream', body: List.filled(64, 3));
      routes['/go'] = const _Route(status: 301, redirect: '/hop');
      routes['/hop'] = const _Route(status: 307, redirect: '/media/clip');
      routes['/media/clip'] = _Route(type: 'video/mp4', body: _ftyp('isom'));
      final doc = await resolve('/s/abc');
      expect((doc.kind, doc.decidedBy, doc.fileName), (LinkKind.document, LinkDecidedBy.extension, 'scan.pdf'));
      expect(doc.finalUri!.path, '/files/2026/scan.pdf');
      expect(doc.uri.path, '/s/abc');
      final video = await resolve('/go');
      expect((video.kind, video.finalUri!.path), (LinkKind.video, '/media/clip'));
    });
  });

  group('errors', () {
    test('HTTP errors say why; a media link still goes to the player', () async {
      routes['/gone.pdf'] = const _Route(status: 404);
      routes['/private.jpg'] = const _Route(status: 403);
      routes['/broken'] = const _Route(status: 500);
      routes['/movie.mp4'] = const _Route(status: 403);
      final missing = await resolve('/gone.pdf');
      expect((missing.kind, missing.problem, missing.statusCode), (LinkKind.unknown, LinkProblem.notFound, 404));
      expect((await resolve('/private.jpg')).problem, LinkProblem.denied);
      final broken = await resolve('/broken');
      expect(broken.problem, LinkProblem.serverError);
      expect(broken.message, contains('500'));
      expect((await resolve('/movie.mp4')).kind, LinkKind.video);
    });

    test('an unreachable link falls back to its extension', () async {
      final failing = _FailingProbe();
      final photo = await resolveLink(Uri.parse('https://cdn.example.com/a/photo.jpeg'), probe: failing);
      expect((photo.kind, photo.decidedBy, photo.fileName), (LinkKind.image, LinkDecidedBy.extension, 'photo.jpeg'));
      final nothing = await resolveLink(Uri.parse('https://cdn.example.com/a/b'), probe: failing);
      expect((nothing.kind, nothing.problem), (LinkKind.unknown, LinkProblem.unreachable));
    });
  });

  group('fetch', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('dovo_link_fetch_test_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('streams the file to disk with progress, following redirects', () async {
      final body = List.generate(300000, (i) => i % 251);
      routes['/r'] = const _Route(status: 302, redirect: '/files/big.bin');
      routes['/files/big.bin'] = _Route(type: 'application/octet-stream', body: body);
      final progress = <(int, int?)>[];
      final file = await const HttpLinkFetcher().start(at('/r'), File('${dir.path}/big.bin'), onProgress: (r, t) => progress.add((r, t))).done;
      expect(file.readAsBytesSync(), body);
      expect(progress.first, (0, body.length));
      expect(progress.last, (body.length, body.length));
    });

    test('a server error fails with its status and leaves no file', () async {
      routes['/missing.pdf'] = const _Route(status: 404);
      final target = File('${dir.path}/missing.pdf');
      await expectLater(
        const HttpLinkFetcher().start(at('/missing.pdf'), target).done,
        throwsA(isA<LinkFetchException>().having((e) => e.statusCode, 'statusCode', 404)),
      );
      expect(target.existsSync(), isFalse);
    });

    test('cancel stops at once and deletes the partial file', () async {
      routes['/slow.pdf'] = _Route(type: 'application/pdf', body: List.filled(4 << 20, 1));
      final target = File('${dir.path}/slow.pdf');
      late LinkFetchTask task;
      var cancelled = false;
      task = const HttpLinkFetcher().start(at('/slow.pdf'), target, onProgress: (received, _) {
        if (received > 0 && !cancelled) {
          cancelled = true;
          task.cancel();
        }
      });
      await expectLater(task.done, throwsA(isA<LinkFetchCancelled>()));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(target.existsSync(), isFalse);
    });

    test('cache folders: one per open, stale ones swept', () {
      final first = newLinkCacheFolder(dir.path);
      final second = newLinkCacheFolder(dir.path, staleAfter: Duration.zero);
      expect(first.existsSync(), isFalse, reason: 'swept as stale');
      expect(second.existsSync(), isTrue);
      deleteLinkCacheFolder(second);
      expect(dir.listSync(), isEmpty);
    });
  });

  test('sniffLinkMime leaves unknown bytes alone', () {
    expect(sniffLinkMime(const []), isNull);
    expect(sniffLinkMime(_ascii('just some words')), isNull);
    expect(sniffLinkMime([0x47, 0x00, 0x00]), isNull, reason: 'one sync byte is not a transport stream');
    expect(sniffLinkMime(_ascii('BM\x00\x00')), isNull, reason: 'two letters are not a bitmap');
  });
}

class _CountingProbe implements LinkProbe {
  int calls = 0;

  @override
  Future<LinkProbeResult> probe(Uri uri) async {
    calls++;
    throw const SocketException('not expected');
  }
}

class _FailingProbe implements LinkProbe {
  @override
  Future<LinkProbeResult> probe(Uri uri) async => throw const SocketException('offline');
}
