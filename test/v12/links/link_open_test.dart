// OWNER: §3B Open any link
//
// Routing a link to its viewer: videos and streams go to the player, photos are fetched and shown
// in the photo viewer, documents are fetched and handed to the document viewer, and the cache file
// goes when the viewer closes; a slow check or download shows progress with Cancel; web pages,
// unknown types and failed downloads say why. Also the Open link dialog (any link, its copy and
// button) and the incoming paths (`dovo://` links and shared links through the app root).

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo/app.dart';
import 'package:dovo_data/dovo_data.dart' show LibraryStorage;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/links.dart';
import 'package:dovo_features/src/library/photo_viewer/photo_viewer_screen.dart';
import 'package:dovo_library/dovo_library.dart' show DocumentKind;
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';

/// Answers every probe with one response (or a failure, or a wait).
class _FakeProbe implements LinkProbe {
  _FakeProbe({this.type, this.head = const [], this.fail = false, this.wait});

  final String? type;
  final List<int> head;
  final bool fail;
  final Completer<void>? wait;
  int calls = 0;

  @override
  Future<LinkProbeResult> probe(Uri uri) async {
    calls++;
    if (wait != null) await wait!.future;
    if (fail) throw const SocketException('offline');
    return LinkProbeResult(statusCode: 200, finalUri: uri, contentType: type, head: head);
  }
}

class _FakeTask implements LinkFetchTask {
  final Completer<File> completer = Completer<File>();
  bool cancelled = false;

  @override
  Future<File> get done => completer.future;

  @override
  void cancel() {
    cancelled = true;
    if (!completer.isCompleted) completer.completeError(const LinkFetchCancelled());
  }
}

/// Writes [bytes] at once, fails with [failStatus], or [hang]s until cancelled.
class _FakeFetcher implements LinkFetcher {
  _FakeFetcher({this.bytes = const [1, 2, 3], this.failStatus, this.hang = false});

  final List<int> bytes;
  final int? failStatus;
  final bool hang;
  final List<File> destinations = [];
  _FakeTask? last;

  @override
  LinkFetchTask start(Uri uri, File destination, {LinkFetchProgress? onProgress}) {
    destinations.add(destination);
    final task = last = _FakeTask();
    if (hang) {
      onProgress?.call(1024, 4096);
    } else if (failStatus != null) {
      task.completer.completeError(LinkFetchException(statusCode: failStatus));
    } else {
      destination.writeAsBytesSync(bytes);
      onProgress?.call(bytes.length, bytes.length);
      task.completer.complete(destination);
    }
    return task;
  }
}

/// The document viewer stand-in: records the file and stays open until [close].
class _FakeDocuments {
  final List<LinkFile> opened = [];
  final List<Widget?> saveActions = [];
  Completer<void> _open = Completer<void>();

  Future<void> open(BuildContext context, LinkReader read, LinkFile file, {Widget? saveAction}) {
    opened.add(file);
    saveActions.add(saveAction);
    _open = Completer<void>();
    return _open.future;
  }

  void close() => _open.complete();
}

class _RealHttpOverrides extends HttpOverrides {}

const _png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13];

Uint8List _testVideoZip(String name, List<int> data) {
  final nameBytes = utf8.encode(name);
  final lfh = ByteData(30)
    ..setUint32(0, 0x04034b50, Endian.little)
    ..setUint16(4, 20, Endian.little)
    ..setUint16(6, 0x0800, Endian.little)
    ..setUint32(18, data.length, Endian.little)
    ..setUint32(22, data.length, Endian.little)
    ..setUint16(26, nameBytes.length, Endian.little);
  final local = [...lfh.buffer.asUint8List(), ...nameBytes, ...data];

  final cd = ByteData(46)
    ..setUint32(0, 0x02014b50, Endian.little)
    ..setUint16(4, 20, Endian.little)
    ..setUint16(6, 20, Endian.little)
    ..setUint16(8, 0x0800, Endian.little)
    ..setUint32(20, data.length, Endian.little)
    ..setUint32(24, data.length, Endian.little)
    ..setUint16(28, nameBytes.length, Endian.little);
  final cdBytes = [...cd.buffer.asUint8List(), ...nameBytes];

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, 1, Endian.little)
    ..setUint16(10, 1, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, local.length, Endian.little);

  return Uint8List.fromList([...local, ...cdBytes, ...eocd.buffer.asUint8List()]);
}

void main() {
  late Directory cache;
  late List<MediaRef> played;
  late _FakeDocuments documents;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('dovo_link_open_test_');
    played = [];
    documents = _FakeDocuments();
  });

  tearDown(() {
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  });

  /// Folders the flow made in the cache (one per fetched link, gone once the viewer closed).
  List<FileSystemEntity> cacheFolders() => Directory('${cache.path}/links').existsSync()
      ? Directory('${cache.path}/links').listSync()
      : const [];

  Future<void> pumpOpener(
    WidgetTester tester,
    String link, {
    required LinkProbe probe,
    LinkFetcher? fetcher,
    String? targetVideoPlaylist,
  }) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(
      env,
      Consumer(
        builder: (context, ref, _) => Center(
          child: GestureDetector(
            key: const ValueKey('open'),
            onTap: () => openAnyLink(
              context,
              ref.read,
              MediaUrl.tryParseLink(link)!,
              play: played.add,
              targetVideoPlaylist: targetVideoPlaylist,
            ),
            child: const SizedBox(width: 80, height: 40, child: Text('open')),
          ),
        ),
      ),
      overrides: [
        linkProbeProvider.overrideWithValue(probe),
        linkFetcherProvider.overrideWithValue(fetcher ?? _FakeFetcher()),
        linkCacheDirectoryProvider.overrideWithValue('${cache.path}/links'),
        linkDocumentOpenerProvider.overrideWithValue(documents.open),
      ],
    ));
    await tester.tap(find.byKey(const ValueKey('open')));
    await pumpFrames(tester);
  }

  group('routing', () {
    testWidgets('a video plays; a stream plays without a check', (tester) async {
      final probe = _FakeProbe(type: 'video/mp4');
      await pumpOpener(tester, 'https://cdn.example.com/v?id=7', probe: probe);
      expect(played.map((m) => m.pathOrUri), ['https://cdn.example.com/v?id=7']);
      expect(played.single, MediaUrl.tryParse('https://cdn.example.com/v?id=7'), reason: 'the 1.1 ref');

      final rtsp = _FakeProbe();
      await pumpOpener(tester, 'rtsp://camera.example.com:554/stream1', probe: rtsp);
      expect(played.last.pathOrUri, 'rtsp://camera.example.com:554/stream1');
      expect(rtsp.calls, 0);
      expect(find.byKey(const ValueKey('link-progress')), findsNothing);
    });

    testWidgets('a photo is fetched and shown in the photo viewer; the cache goes when it closes', (tester) async {
      final fetcher = _FakeFetcher(bytes: _png);
      await pumpOpener(tester, 'https://img.example.com/p/42', probe: _FakeProbe(type: 'image/png', head: _png), fetcher: fetcher);
      expect(find.byType(PhotoViewerScreen), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('photo-viewer-name'))).data, '42.png');
      expect(fetcher.destinations.single.path, endsWith('/42.png'));
      expect(cacheFolders(), hasLength(1));
      expect(played, isEmpty);

      await tester.tap(find.byKey(const ValueKey('photo-viewer-close')));
      await tester.pumpAndSettle();
      expect(find.byType(PhotoViewerScreen), findsNothing);
      expect(cacheFolders(), isEmpty);
    });

    testWidgets('a document is fetched and opens in the document viewer', (tester) async {
      final fetcher = _FakeFetcher(bytes: '%PDF-1.7'.codeUnits);
      await pumpOpener(tester, 'https://example.com/download?file=9', probe: _FakeProbe(type: 'application/octet-stream', head: '%PDF-1.7\n'.codeUnits), fetcher: fetcher);
      final file = documents.opened.single;
      expect((file.name, file.docKind, file.mimeType, file.url), ('download.pdf', DocumentKind.pdf, 'application/pdf', 'https://example.com/download?file=9'));
      expect(File(file.path).existsSync(), isTrue);
      expect(file.sizeBytes, 8);
      // No library in this app: no Save to Dovo.
      expect(documents.saveActions.single, isNull);

      documents.close();
      await pumpFrames(tester);
      expect(File(file.path).existsSync(), isFalse);
      expect(cacheFolders(), isEmpty);
    });

    testWidgets('a web page says why it opens nowhere', (tester) async {
      await pumpOpener(tester, 'https://www.example.com/watch?v=1', probe: _FakeProbe(type: 'text/html'));
      expect(find.byKey(const ValueKey('link-problem')), findsOneWidget);
      expect(find.textContaining('web page'), findsOneWidget);
      expect(find.text('Play anyway'), findsNothing);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(played, isEmpty);
      expect(cacheFolders(), isEmpty);
    });

    testWidgets('an unreachable link without a type offers the player', (tester) async {
      await pumpOpener(tester, 'https://example.com/thing', probe: _FakeProbe(fail: true));
      expect(find.textContaining("Couldn't reach this link"), findsOneWidget);
      await tester.tap(find.text('Play anyway'));
      await tester.pumpAndSettle();
      expect(played.single.pathOrUri, 'https://example.com/thing');
    });

    testWidgets('a failed download says so and leaves nothing behind', (tester) async {
      await pumpOpener(tester, 'https://example.com/menu.pdf', probe: _FakeProbe(type: 'application/pdf'), fetcher: _FakeFetcher(failStatus: 404));
      expect(find.text(linkDownloadFailedMessage(404)), findsOneWidget);
      expect(documents.opened, isEmpty);
      expect(cacheFolders(), isEmpty);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('a range-supported ZIP verifies inside dialog and opens Archive Inspector sheet directly', (tester) async {
      final zipBytes = _testVideoZip('sample.mp4', List<int>.filled(4096, 0x41));
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path == '/bundle.zip') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(HttpHeaders.locationHeader, '/cdn/bundle.zip');
            await req.response.close();
            return;
          }
          final range = req.headers.value(HttpHeaders.rangeHeader);
          if (range != null && range.startsWith('bytes=')) {
            final parts = range.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            final slice = zipBytes.sublist(start, end + 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${zipBytes.length}');
            req.response.headers.contentLength = slice.length;
            req.response.add(slice);
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentLength = zipBytes.length;
            req.response.add(zipBytes);
          }
          await req.response.close();
        });
      });
      addTearDown(() => tester.runAsync(() => server.close(force: true)));

      final fetcher = _FakeFetcher(bytes: zipBytes);
      await HttpOverrides.runWithHttpOverrides(
        () async {
          await pumpOpener(
            tester,
            'http://127.0.0.1:${server.port}/bundle.zip',
            probe: _FakeProbe(type: 'application/zip'),
            fetcher: fetcher,
          );
          for (var i = 0; i < 10 && find.text('sample.mp4').evaluate().isEmpty; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
            await pumpFrames(tester, count: 3);
          }
        },
        _RealHttpOverrides(),
      );

      expect(fetcher.destinations, isEmpty);
      expect(find.text('sample.mp4'), findsOneWidget);
      expect(find.text('Play without extracting'), findsOneWidget);
      await tester.tap(find.byIcon(DovoIcons.close));
      await tester.pumpAndSettle();
    });

    testWidgets('a ZIP without range support falls back seamlessly to download then opens Archive Inspector', (tester) async {
      final zipBytes = _testVideoZip('downloaded_clip.mp4', List<int>.filled(4096, 0x42));
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          // Ignores Range and returns 200 OK instead of 206 Partial Content.
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = zipBytes.length;
          req.response.add(zipBytes);
          await req.response.close();
        });
      });
      addTearDown(() => tester.runAsync(() => server.close(force: true)));

      final fetcher = _FakeFetcher(bytes: zipBytes);
      await HttpOverrides.runWithHttpOverrides(
        () async {
          await pumpOpener(
            tester,
            'http://127.0.0.1:${server.port}/fallback.zip',
            probe: _FakeProbe(type: 'application/zip'),
            fetcher: fetcher,
          );
          for (var i = 0; i < 10 && find.text('downloaded_clip.mp4').evaluate().isEmpty; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
            await pumpFrames(tester, count: 3);
          }
        },
        _RealHttpOverrides(),
      );

      expect(fetcher.destinations, hasLength(1));
      expect(find.text('End of Central Directory not found'), findsNothing);
      expect(find.text('downloaded_clip.mp4'), findsOneWidget);
      expect(find.text('Play without extracting'), findsOneWidget);
      await tester.tap(find.byIcon(DovoIcons.close));
      await tester.pumpAndSettle();
      expect(cacheFolders(), isEmpty);
    });

    testWidgets('playlist mode rejects photos, documents, audio, and archives without videos without opening them',
        (tester) async {
      final fetcher = _FakeFetcher(bytes: const [1, 2, 3]);
      await pumpOpener(
        tester,
        'https://example.com/photo',
        probe: _FakeProbe(type: 'image/jpeg', head: const [0xFF, 0xD8, 0xFF]),
        fetcher: fetcher,
        targetVideoPlaylist: 'Mix',
      );
      expect(find.text("Can't add to Video Playlist"), findsOneWidget);
      expect(find.textContaining('photo'), findsWidgets);
      expect(fetcher.destinations, isEmpty);
      expect(played, isEmpty);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      await pumpOpener(
        tester,
        'https://example.com/manual',
        probe: _FakeProbe(type: 'application/pdf'),
        fetcher: fetcher,
        targetVideoPlaylist: 'Mix',
      );
      expect(find.text("Can't add to Video Playlist"), findsOneWidget);
      expect(find.textContaining('document'), findsWidgets);
      expect(fetcher.destinations, isEmpty);
      expect(documents.opened, isEmpty);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      final docZip = _testVideoZip('notes.pdf', List<int>.filled(512, 0x25));
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = docZip.length;
          req.response.add(docZip);
          await req.response.close();
        });
      });
      addTearDown(() => tester.runAsync(() => server.close(force: true)));

      await HttpOverrides.runWithHttpOverrides(
        () async {
          await pumpOpener(
            tester,
            'http://127.0.0.1:${server.port}/docs.zip',
            probe: _FakeProbe(type: 'application/zip'),
            fetcher: _FakeFetcher(bytes: docZip),
            targetVideoPlaylist: 'Mix',
          );
          for (var i = 0; i < 10 && find.text("Can't add to Video Playlist").evaluate().isEmpty; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
            await pumpFrames(tester, count: 3);
          }
        },
        _RealHttpOverrides(),
      );
      expect(find.text("Can't add to Video Playlist"), findsOneWidget);
      expect(find.textContaining("doesn't contain any playable videos"), findsOneWidget);
      expect(cacheFolders(), isEmpty);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
    });
  });

  group('progress', () {
    testWidgets('a slow check shows progress and closes it when the link plays', (tester) async {
      final wait = Completer<void>();
      await pumpOpener(tester, 'https://example.com/clip', probe: _FakeProbe(type: 'video/mp4', wait: wait));
      expect(find.byKey(const ValueKey('link-progress')), findsOneWidget);
      expect(find.text('Opening link'), findsOneWidget);
      wait.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('link-progress')), findsNothing);
      expect(played, hasLength(1));
    });

    testWidgets('Cancel stops a download; nothing opens and the cache is cleared', (tester) async {
      final fetcher = _FakeFetcher(hang: true);
      await pumpOpener(tester, 'https://example.com/big.pdf', probe: _FakeProbe(type: 'application/pdf'), fetcher: fetcher);
      expect(find.text('Downloading'), findsOneWidget);
      expect(find.text('big.pdf'), findsOneWidget);
      expect(find.text('1.0 KB of 4.0 KB'), findsOneWidget);
      await tester.tap(find.widgetWithText(DovoButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(fetcher.last!.cancelled, isTrue);
      expect(find.byKey(const ValueKey('link-progress')), findsNothing);
      expect(documents.opened, isEmpty);
      expect(cacheFolders(), isEmpty);
    });

    testWidgets('shows In background even when probe exceeds progress delay before download begins',
        (tester) async {
      final probeWait = Completer<void>();
      final fetcher = _FakeFetcher(hang: true);
      await pumpOpener(
        tester,
        'https://example.com/slow.pdf',
        probe: _FakeProbe(type: 'application/pdf', wait: probeWait),
        fetcher: fetcher,
      );
      // Allow the 300ms dialog timer to fire while still in "Opening link" (before download sets onBackground).
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Opening link'), findsOneWidget);
      expect(find.widgetWithText(DovoButton, 'In background'), findsNothing);

      probeWait.complete();
      await pumpFrames(tester, count: 4);
      expect(find.text('Downloading'), findsOneWidget);
      expect(find.widgetWithText(DovoButton, 'In background'), findsOneWidget);

      await tester.tap(find.widgetWithText(DovoButton, 'In background'));
      await pumpFrames(tester, count: 4);
      expect(find.byKey(const ValueKey('link-progress')), findsNothing);
      expect(fetcher.last!.cancelled, isFalse);
    });
  });

  group('Open link dialog', () {
    testWidgets('takes any link; its copy and button say so', (tester) async {
      useSurface(tester, librarySurfaces[2]);
      final env = await LibraryTestEnv.create();
      MediaRef? result;
      await tester.pumpWidget(libraryTestApp(
        env,
        Builder(
          builder: (context) => Center(
            child: GestureDetector(
              key: const ValueKey('dialog'),
              onTap: () async => result = await showDovoOpenLinkDialog(context),
              child: const SizedBox(width: 80, height: 40, child: Text('dialog')),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('dialog')));
      await pumpFrames(tester);
      expect(find.textContaining('video, stream, photo or document'), findsOneWidget);
      expect(find.widgetWithText(DovoButton, 'Open'), findsOneWidget);
      expect(find.widgetWithText(DovoButton, 'Play'), findsNothing);
      await tester.enterText(find.byType(EditableText), 'https://example.com/files/menu.pdf');
      await tester.tap(find.widgetWithText(DovoButton, 'Open'));
      await pumpFrames(tester);
      expect(result?.pathOrUri, 'https://example.com/files/menu.pdf');
    });

    test('MediaUrl.tryParseLink accepts photo and document links and keeps the video refs', () {
      for (final link in ['https://example.com/a.pdf', 'https://example.com/b.JPG', 'example.com/c.docx', 'https://example.com/page.html']) {
        expect(MediaUrl.tryParseLink(link), isNotNull, reason: link);
        expect(MediaUrl.linkValidationError(link), isNull, reason: link);
      }
      for (final link in ['https://example.com/v.mp4', 'rtsp://cam.example.com/1', 'file:///Volumes/Media/clip.mp4']) {
        expect(MediaUrl.tryParseLink(link), MediaUrl.tryParse(link), reason: link);
      }
      expect(MediaUrl.linkValidationError(''), 'Paste or type a link.');
      expect(MediaUrl.linkValidationError('ftp://files.example.com/a.pdf'), contains("can't be opened"));
      expect(MediaUrl.linkValidationError('/Users/me/a.pdf'), contains('Open file'));
      expect(MediaUrl.linkValidationError('menu.pdf'), contains('full link'));
      // The video playlist's Add link stays video-only.
      expect(MediaUrl.validationError('https://example.com/a.pdf'), contains('unsupported'));
    });
  });

  group('incoming links', () {
    test('dovo:// links unwrap to the link they carry; files are not links', () {
      expect(incomingLinkOf('dovo://open?url=https%3A%2F%2Fexample.com%2Fmenu.pdf')?.pathOrUri, 'https://example.com/menu.pdf');
      expect(incomingLinkOf('dovo://https://example.com/v.mp4')?.pathOrUri, 'https://example.com/v.mp4');
      expect(incomingLinkOf(' https://example.com/p.jpg ')?.pathOrUri, 'https://example.com/p.jpg');
      expect(incomingLinkOf('/var/mobile/Downloads/a.mp4'), isNull);
      expect(incomingLinkOf('file:///var/mobile/a.mp4'), isNull);
      expect(incomingLinkOf('dovo://open-shared?batch=abc'), isNull);
      expect(unwrapDovoLink('dovo:///var/a.mp4'), '/var/a.mp4');
    });

    Future<void> pumpApp(WidgetTester tester, {required LinkProbe probe, LinkFetcher? fetcher}) async {
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          playbackEngineProvider.overrideWithValue(env.engine),
          sessionRepositoryProvider.overrideWithValue(env.session),
          libraryRepositoryProvider.overrideWithValue(env.library),
          linkProbeProvider.overrideWithValue(probe),
          linkFetcherProvider.overrideWithValue(fetcher ?? _FakeFetcher()),
          linkCacheDirectoryProvider.overrideWithValue('${cache.path}/links'),
          linkDocumentOpenerProvider.overrideWithValue(documents.open),
        ],
        child: const DovoApp(),
      ));
      await pumpFrames(tester);
    }

    Future<void> finish(WidgetTester tester) async {
      DovoToast.dismiss();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }

    testWidgets('a dovo:// link to a document opens it in the document viewer', (tester) async {
      IncomingMediaBridge.mockInitialMedia = null;
      await pumpApp(tester, probe: _FakeProbe(type: 'application/pdf'));
      IncomingMediaBridge.emitMockMedia('dovo://open?url=https%3A%2F%2Fexample.com%2Fmenus%2Fdinner');
      await pumpFrames(tester, count: 10);
      expect(documents.opened.single.name, 'dinner.pdf');
      expect(find.byType(DovoPlayerScreen), findsNothing);
      documents.close();
      await pumpFrames(tester);
      await finish(tester);
    });

    testWidgets('a shared photo link opens in the photo viewer', (tester) async {
      IncomingMediaBridge.mockInitialMedia = null;
      await pumpApp(tester, probe: _FakeProbe(type: 'image/jpeg'), fetcher: _FakeFetcher(bytes: const [0xFF, 0xD8, 0xFF, 0xE0]));
      IncomingMediaBridge.emitMockMedia('https://photos.example.com/s/beach');
      await pumpFrames(tester, count: 10);
      expect(find.byType(PhotoViewerScreen), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('photo-viewer-name'))).data, 'beach.jpg');
      await tester.tap(find.byKey(const ValueKey('photo-viewer-close')));
      await tester.pumpAndSettle();
      await finish(tester);
    });

    testWidgets('openSharedFiles plays video without recording Continue Watching history', (tester) async {
      final played = <MediaRef>[];
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => openSharedFiles(
                context,
                ref.read,
                const [LinkFile(path: '/tmp/shared/clip.mp4', name: 'clip.mp4', url: '/tmp/shared/clip.mp4', mimeType: 'video/mp4')],
                play: played.add,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      expect(played, hasLength(1));
      expect(played.single.pathOrUri, '/tmp/shared/clip.mp4');
      expect(played.single.recordHistory, isFalse);
    });

    testWidgets('openPickedFiles routes documents directly and plays videos without copying into Imported', (tester) async {
      final docsDir = Directory('${cache.path}/docs')..createSync();
      final storage = LibraryStorage(isMobile: true, supportDirectory: () async => docsDir);
      final clipA = File('${cache.path}/a.mp4')..writeAsBytesSync(const [1, 2]);
      final clipB = File('${cache.path}/b.mkv')..writeAsBytesSync(const [3, 4]);
      final doc = File('${cache.path}/report.pdf')..writeAsBytesSync(const [0x25, 0x50, 0x44, 0x46]);

      List<MediaRef>? queue;
      late BuildContext hostContext;
      late WidgetRef hostRef;
      await tester.pumpWidget(ProviderScope(
        overrides: [linkDocumentOpenerProvider.overrideWithValue(documents.open)],
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) {
              hostContext = context;
              hostRef = ref;
              return const SizedBox.shrink();
            },
          ),
        ),
      ));

      await tester.runAsync(() => openPickedFiles(
            hostContext,
            hostRef.read,
            [clipA.path, clipB.path],
            play: (q) => queue = q,
            storage: storage,
          ));
      expect(queue?.map((m) => m.pathOrUri).toList(), [clipA.path, clipB.path]);
      expect(queue?.every((m) => !m.recordHistory), isTrue);
      expect(Directory('${docsDir.path}/Imported').existsSync(), isFalse);

      unawaited(openPickedFiles(
        hostContext,
        hostRef.read,
        [doc.path],
        play: (q) => queue = q,
        storage: storage,
      ));
      await tester.pump();
      expect(documents.opened.single.path, doc.path);
      expect(Directory('${docsDir.path}/Imported').existsSync(), isFalse);
      documents.close();
      await tester.pump();
    });
  });
}
