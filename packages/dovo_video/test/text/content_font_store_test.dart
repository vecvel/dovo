// ContentFontStore: a family downloads (fake fetch, no network), is checked against its SHA-256,
// moves into place and only then registers; a wrong file never registers; offline is reported
// while the bundled Figtree stays ready; requests share one job; downloaded files are found again.
// One test runs the real transfer against a loopback server.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/download.dart' show DownloadTarget, DownloadProgress, DownloadFailure;
import 'package:dovo_render/fonts.dart';
import 'package:dovo_video/src/editor/text/content_font_store.dart';
import 'package:flutter_test/flutter_test.dart';

ContentFontFamily _family(String id) => allContentFontFamilies.firstWhere((f) => f.id == id);

String _fixtureOf(String url) {
  for (final f in allContentFontFamilies) {
    for (final file in f.files) {
      if (file.url == url) return '../dovo_render/test_fixtures/fonts/catalog/${f.folder}/${f.dir}/${file.name}';
    }
  }
  throw StateError('no fixture');
}

/// Copies the fixture file of [target] into its partial in two chunks, reporting progress.
Future<void> _copyFetch(DownloadTarget target, DownloadProgress onProgress) async {
  final bytes = File(_fixtureOf(target.url)).readAsBytesSync();
  final half = bytes.length ~/ 2;
  final out = File(target.partPath)..writeAsBytesSync(bytes.sublist(0, half));
  onProgress(half, force: false);
  out.writeAsBytesSync(bytes.sublist(half), mode: FileMode.append);
  onProgress(bytes.length, force: true);
}

/// Records each registration as `family: size,size`.
final class _Registered {
  final calls = <String>[];

  Future<void> call(String family, List<Uint8List> files) async {
    calls.add('$family: ${[for (final f in files) f.length].join(',')}');
  }
}

/// Waits (real time; the store does file I/O) until [done] holds.
Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('dovo_fonts_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('bundled Figtree is ready without any download', () async {
    var fetched = 0;
    final store = ContentFontStore(directory: dir.path, fetch: (_, __) async => fetched++, register: _Registered().call);
    expect(store.statusOf('figtree'), ContentFontStatus.ready);
    expect(await store.ensureReady('figtree'), isTrue);
    expect(store.readyIds, {'figtree'});
    expect(fetched, 0);
    expect(await store.ensureReady('nope'), isFalse);
  });

  test('download, verify, move into place, then register under the packaged family', () async {
    final registered = _Registered();
    final store = ContentFontStore(directory: dir.path, fetch: _copyFetch, register: registered.call);
    final states = <ContentFontState>[];
    store.addListener(() => states.add(store.statusOf('playfair').state));

    expect(store.statusOf('playfair').state, ContentFontState.notDownloaded);
    expect(await store.ensureReady('playfair'), isTrue);

    final playfair = _family('playfair');
    expect(registered.calls, ['packages/dovo_render/Playfair Display: ${[for (final f in playfair.files) f.bytes].join(',')}']);
    expect(store.statusOf('playfair'), ContentFontStatus.ready);
    expect(store.readyIds, {'figtree', 'playfair'});
    for (final f in playfair.files) {
      expect(File(store.pathOf(playfair, f)).lengthSync(), f.bytes);
      expect(File('${store.pathOf(playfair, f)}.part').existsSync(), isFalse);
    }
    expect(states, contains(ContentFontState.downloading));
    expect(states.last, ContentFontState.ready);
  });

  test('a file whose hash does not match is deleted and never registered', () async {
    final registered = _Registered();
    final store = ContentFontStore(
      directory: dir.path,
      fetch: (t, p) async => File(t.partPath).writeAsBytesSync(List.filled(t.bytes, 7)),
      register: registered.call,
    );
    expect(await store.ensureReady('bebas'), isFalse);
    expect(store.statusOf('bebas').state, ContentFontState.failed);
    expect(store.statusOf('bebas').failure, DownloadFailureKind.checksumMismatch);
    expect(registered.calls, isEmpty);
    expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('offline: the family fails as offline, Figtree still works, and a retry succeeds', () async {
    var online = false;
    final registered = _Registered();
    final store = ContentFontStore(
      directory: dir.path,
      fetch: (t, p) => online ? _copyFetch(t, p) : throw const SocketException('Failed host lookup'),
      register: registered.call,
    );
    expect(await store.ensureReady('caveat'), isFalse);
    expect(store.statusOf('caveat').isOffline, isTrue);
    expect(store.offline, isTrue);
    expect(store.readyIds, {'figtree'});
    expect(await store.ensureAllReady(['caveat', 'figtree']), {'caveat'});

    online = true;
    expect(await store.ensureReady('caveat'), isTrue);
    expect(store.offline, isFalse);
    expect(registered.calls.single, startsWith('packages/dovo_render/Caveat:'));
  });

  test('requests for the same family share one job; a priority request jumps the queue', () async {
    final gates = <String, Completer<void>>{};
    final order = <String>[];
    Future<void> gatedFetch(DownloadTarget t, DownloadProgress p) async {
      final name = t.partPath.split('/').reversed.elementAt(1);
      order.add(name);
      await (gates[name] ??= Completer<void>()).future;
      await _copyFetch(t, p);
    }

    final registered = _Registered();
    final store = ContentFontStore(directory: dir.path, fetch: gatedFetch, register: registered.call);
    // Three slots fill with single-file families; the fourth and fifth wait.
    final a = store.ensureReady('bebas');
    final again = store.ensureReady('bebas');
    store.ensureReady('pacifico').ignore();
    store.ensureReady('oswald').ignore();
    store.ensureReady('caveat').ignore();
    final urgent = store.ensureReady('noto-sans-hebrew', priority: true);
    await _until(() => order.length == 3);
    await pumpEventQueue();
    expect(order, ['bebasneue', 'pacifico', 'oswald']);

    gates['bebasneue']!.complete();
    expect(await a, isTrue);
    expect(await again, isTrue);
    await _until(() => order.length >= 4);
    expect(order[3], 'notosanshebrew', reason: 'the priority request started first');
    expect(registered.calls.where((c) => c.contains('Bebas Neue')), hasLength(1));

    for (final name in ['pacifico', 'oswald', 'notosanshebrew']) {
      (gates[name] ??= Completer<void>()).complete();
    }
    expect(await urgent, isTrue);
    (gates['caveat'] ??= Completer<void>()).complete();
    expect(await store.ensureAllReady(['caveat']), isEmpty);
  });

  test('initialize finds downloaded families; they register without fetching', () async {
    final first = ContentFontStore(directory: dir.path, fetch: _copyFetch, register: _Registered().call);
    expect(await first.ensureReady('lora'), isTrue);

    var fetched = 0;
    final registered = _Registered();
    final second = ContentFontStore(directory: dir.path, fetch: (_, __) async => fetched++, register: registered.call);
    await second.initialize();
    expect(second.statusOf('lora'), ContentFontStatus.downloaded);
    expect(second.statusOf('lora').isOnDevice, isTrue);
    expect(second.statusOf('inter').state, ContentFontState.notDownloaded);
    expect(await second.ensureReady('lora'), isTrue);
    expect(fetched, 0);
    expect(registered.calls.single, startsWith('packages/dovo_render/Lora:'));
  });

  test('a truncated file on disk is not taken as downloaded', () async {
    final lora = _family('lora');
    Directory('${dir.path}/${lora.dir}').createSync();
    for (final f in lora.files) {
      File('${dir.path}/${lora.dir}/${f.name}').writeAsBytesSync([1, 2, 3]);
    }
    final store = ContentFontStore(directory: dir.path, fetch: _copyFetch, register: _Registered().call);
    await store.initialize();
    expect(store.statusOf('lora').state, ContentFontState.notDownloaded);
  });

  test('the default fetch downloads over HTTP (loopback) and registers', () async {
    final bebas = _family('bebas');
    final bytes = File(_fixtureOf(bebas.files.single.url)).readAsBytesSync();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) {
      req.response
        ..statusCode = 200
        ..contentLength = bytes.length
        ..add(bytes)
        ..close();
    });
    final local = ContentFontFamily(
      id: bebas.id,
      family: bebas.family,
      category: bebas.category,
      dir: bebas.dir,
      scripts: bebas.scripts,
      files: [
        ContentFontFile(bebas.files.single.name, 'http://127.0.0.1:${server.port}/b.ttf',
            bytes: bebas.files.single.bytes, sha256: bebas.files.single.sha256),
      ],
    );
    final registered = _Registered();
    final store = ContentFontStore(directory: dir.path, families: [_family('figtree'), local], register: registered.call);
    expect(await store.ensureReady('bebas'), isTrue);
    expect(registered.calls, ['packages/dovo_render/Bebas Neue: ${bytes.length}']);
  });

  test('DownloadFailure kinds pass through', () async {
    final store = ContentFontStore(
      directory: dir.path,
      fetch: (_, __) => throw const DownloadFailure(DownloadFailureKind.server),
      register: _Registered().call,
    );
    expect(await store.ensureReady('oswald'), isFalse);
    expect(store.statusOf('oswald').failure, DownloadFailureKind.server);
    expect(store.offline, isFalse);
  });
}
