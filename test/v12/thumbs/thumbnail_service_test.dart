// OWNER: HOM-04
//
// ThumbnailService (BUILD_PLAN HOM-04; ARCH v1.2 V2-28, V2-104) over fake tiers: memory, disk and
// platform hits; coalescing of requests for one key; cancellation of queued jobs (they never
// reach the platform) and of running ones (the native request is cancelled); newest-first
// scheduling; failures remembered for the session, missed fallback frame grabs retried after a
// backoff and every failure asked again on the next app start; documents without a thumbnail; a damaged cache
// file regenerated; the JPEG fallback for a HEIC the engine cannot decode (V2-28); the prefetch window for ph: assets only; and the acceptance test: memory never
// exceeds 64 MB under a 10,000-cell fling with a fake decoder. A second group runs the service
// over the real dart:io disk tier: the cache survives a restart (no platform call) and is
// invalidated by a new modification time.
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:dovo_features/src/library/thumbs/thumb_disk_cache.dart';
import 'package:dovo_features/src/library/thumbs/thumb_key.dart';
import 'package:dovo_features/src/library/thumbs/thumb_memory_cache.dart';
import 'package:dovo_features/src/library/thumbs/thumbnail_service.dart';
import 'package:dovo_library/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'thumb_fakes.dart';

Future<void> _settle() async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late PixelTracker tracker;
  late MemoryThumbDisk disk;
  late FakeGenerator gen;
  late FakeDecoder decoder;
  late ThumbnailService svc;

  ThumbnailService make({int max = 4, int? memoryBytes}) => ThumbnailService(
        disk: disk,
        generator: gen,
        decoder: decoder,
        maxConcurrent: max,
        format: NativeThumbnailFormat.jpeg,
        memory: memoryBytes == null ? null : ThumbMemoryCache(maxBytes: memoryBytes),
      );

  setUp(() {
    tracker = PixelTracker();
    disk = MemoryThumbDisk();
    gen = FakeGenerator(disk: disk);
    decoder = FakeDecoder(tracker, disk: disk);
    svc = make();
  });

  test('platform, then memory, then disk', () async {
    final r = req(1);
    final first = await svc.load(r).result;
    expect(first, isNotNull);
    expect(gen.started, ['/lib/item1.jpg']);
    expect(svc.stats.generated, 1);
    expect(disk.files.keys.single, disk.pathOf(r.key));
    first!.dispose();
    // Memory hit: completes without the platform.
    final second = await svc.load(r).result;
    expect(svc.stats.memoryHits, 1);
    second!.dispose();
    final peek = svc.peek(r)!;
    peek.dispose();
    // Memory dropped: disk hit, still no platform call.
    svc.trimMemory();
    expect(svc.peek(r), isNull);
    (await svc.load(r).result)!.dispose();
    expect(svc.stats.diskHits, 1);
    expect(gen.started, hasLength(1));
  });

  test('videos and system assets ask for their black borders trimmed, photos never', () async {
    for (final (i, source) in [(1, '/lib/movie.mkv'), (2, '/lib/clip.MP4'), (3, 'ph:ABC-123'), (4, '/lib/photo.jpg'), (5, '/lib/scan.heic')]) {
      (await svc.load(req(i, source: source)).result)?.dispose();
    }
    expect(gen.trimmed, ['/lib/movie.mkv', '/lib/clip.MP4', 'ph:ABC-123']);
  });

  test('requests for one key coalesce into one job', () async {
    gen.gated = true;
    final hs = [for (var i = 0; i < 5; i++) svc.load(req(7))];
    await _settle();
    expect(gen.started, hasLength(1));
    expect(svc.stats.coalesced, 4);
    gen.releaseAll();
    final bs = await Future.wait(hs.map((h) => h.result));
    expect(bs.every((b) => b != null), isTrue);
    expect(decoder.decodes, 1);
    for (final b in bs) {
      b!.dispose();
    }
    // Each caller got its own clone; the cache still holds the original.
    expect(tracker.liveBytes, ThumbSizeClass.m.maxDecodedBytes);
  });

  test('a cancelled queued job never reaches the platform', () async {
    gen.gated = true;
    svc = make(max: 1);
    final running = svc.load(req(1));
    final queued = svc.load(req(2));
    await _settle();
    expect(svc.queued, 1);
    queued.cancel();
    expect(await queued.result, isNull);
    expect(svc.queued, 0);
    expect(svc.stats.dequeued, 1);
    gen.releaseAll();
    (await running.result)!.dispose();
    await _settle();
    expect(gen.started, ['/lib/item1.jpg']);
  });

  test('a running job whose cells all left cancels its native request and writes nothing', () async {
    gen.gated = true;
    final a = svc.load(req(3)), b = svc.load(req(3));
    await _settle();
    a.cancel();
    expect(gen.cancelled, isEmpty, reason: 'another cell still wants it');
    b.cancel();
    await _settle();
    expect(gen.cancelled, hasLength(1));
    expect(svc.stats.nativeCancels, 1);
    expect(await a.result, isNull);
    expect(await b.result, isNull);
    expect(disk.files, isEmpty);
    expect(disk.parts, isEmpty, reason: 'the part file is discarded');
    expect(svc.hasFailed(req(3)), isFalse, reason: 'a cancel is not a failure');
    // Asking again starts a fresh job.
    gen.gated = false;
    (await svc.load(req(3)).result)!.dispose();
  });

  test('newest request first: after a fling the cells on screen are served first', () async {
    gen.gated = true;
    svc = make(max: 1);
    final hs = [for (var i = 0; i < 6; i++) svc.load(req(i))];
    await _settle();
    expect(gen.started, ['/lib/item0.jpg']);
    gen.releaseAll();
    await _settle();
    gen.releaseAll();
    await _settle();
    expect(gen.started.sublist(0, 3), ['/lib/item0.jpg', '/lib/item5.jpg', '/lib/item4.jpg']);
    // A queued key asked again moves to the front.
    svc.load(req(1));
    gen.releaseAll();
    await _settle();
    expect(gen.started[3], '/lib/item1.jpg');
    gen.gated = false;
    gen.releaseAll();
    for (final h in hs) {
      (await h.result)?.dispose();
    }
  });

  test('failures are remembered for the session; cancelled and busy are not', () async {
    gen.failures['/lib/item1.jpg'] = LibraryNativeErrorCode.ioError;
    gen.failures['/lib/item2.jpg'] = LibraryNativeErrorCode.notSupportedOnDevice;
    gen.failures['/lib/item3.jpg'] = LibraryNativeErrorCode.busy;
    for (final i in [1, 2, 3]) {
      expect(await svc.load(req(i)).result, isNull);
    }
    expect(svc.hasFailed(req(1)), isTrue);
    expect(svc.hasFailed(req(2)), isTrue);
    expect(svc.hasFailed(req(3)), isFalse);
    expect(disk.parts, isEmpty);
    final before = gen.started.length;
    expect(await svc.load(req(1)).result, isNull);
    expect(gen.started.length, before, reason: 'not asked again');
    // Forgetting the item (it was replaced) allows a retry.
    gen.failures.remove('/lib/item1.jpg');
    await svc.forgetItem('fe_000001');
    (await svc.load(req(1)).result)!.dispose();
  });

  group('video frame fallback (files the platform cannot read, e.g. MKV)', () {
    late _FakeFrames frames;
    late DateTime now;
    setUp(() {
      frames = _FakeFrames(disk);
      now = DateTime.utc(2026, 12, 5, 12);
      svc = ThumbnailService(
          disk: disk,
          generator: gen,
          decoder: decoder,
          format: NativeThumbnailFormat.jpeg,
          videoFallback: frames,
          clock: () => now);
    });

    test('a video the platform fails on gets its frame from the fallback, not a failure', () async {
      final r = req(1, source: '/lib/movie.mkv');
      gen.failures[r.source] = LibraryNativeErrorCode.ioError;
      final t = await svc.load(r).result;
      expect(t, isNotNull);
      t!.dispose();
      expect(frames.asked, ['/lib/movie.mkv@${ThumbSizeClass.m.pixels}']);
      expect(svc.hasFailed(r), isFalse);
      expect(disk.parts, isEmpty);
    });

    test('photos, system assets and fallback misses stay failed; busy never reaches it', () async {
      final photo = req(2, source: '/lib/a.jpg');
      final asset = req(3, source: 'ph:ABC');
      final miss = req(4, source: '/lib/broken.mkv');
      final busy = req(5, source: '/lib/busy.mkv');
      for (final r in [photo, asset, miss]) {
        gen.failures[r.source] = LibraryNativeErrorCode.ioError;
      }
      gen.failures[busy.source] = LibraryNativeErrorCode.busy;
      frames.fail.add('/lib/broken.mkv');
      for (final r in [photo, asset, miss, busy]) {
        expect(await svc.load(r).result, isNull);
      }
      expect(frames.asked, ['/lib/broken.mkv@${ThumbSizeClass.m.pixels}']);
      expect([photo, asset, miss].every(svc.hasFailed), isTrue);
      expect(svc.hasFailed(busy), isFalse);
      expect(disk.parts, isEmpty);
      // Only the missed grab is retried later; the platform's own failures stay for the session.
      expect(svc.retryIn(miss), ThumbnailService.fallbackRetryDelays.first);
      expect(svc.retryIn(photo), isNull);
      expect(svc.retryIn(asset), isNull);
    });

    test('a missed frame grab (engine busy) is retried after a backoff, then stays failed', () async {
      final r = req(6, source: '/lib/movie.mkv');
      gen.failures[r.source] = LibraryNativeErrorCode.ioError;
      frames.fail.add(r.source);
      Future<void> miss() async => expect(await svc.load(r).result, isNull);

      await miss();
      for (final delay in ThumbnailService.fallbackRetryDelays) {
        expect(svc.hasFailed(r), isTrue);
        expect(svc.retryIn(r), delay);
        // Within the backoff nothing is asked: no tight loop.
        final asked = frames.asked.length;
        now = now.add(delay - const Duration(seconds: 1));
        expect(await svc.load(r).result, isNull);
        expect(frames.asked, hasLength(asked));
        expect(svc.retryIn(r), const Duration(seconds: 1));
        now = now.add(const Duration(seconds: 1));
        expect(svc.hasFailed(r), isFalse, reason: 'the backoff ended');
        await miss();
        expect(frames.asked, hasLength(asked + 1));
      }
      // One miss more than there are delays: failed for the rest of the session.
      expect(svc.hasFailed(r), isTrue);
      expect(svc.retryIn(r), isNull);
      now = now.add(const Duration(days: 1));
      expect(await svc.load(r).result, isNull);
      expect(frames.asked, hasLength(ThumbnailService.fallbackRetryDelays.length + 1));
      expect(disk.parts, isEmpty);
    });

    test('a retry that gets the frame shows it and starts the backoff over', () async {
      final r = req(7, source: '/lib/movie.mkv');
      gen.failures[r.source] = LibraryNativeErrorCode.ioError;
      frames.fail.add(r.source);
      expect(await svc.load(r).result, isNull);
      // The engine is free again.
      frames.fail.remove(r.source);
      now = now.add(ThumbnailService.fallbackRetryDelays.first);
      final t = await svc.load(r).result;
      expect(t, isNotNull);
      t!.dispose();
      expect(svc.hasFailed(r), isFalse);
      // The cached thumbnail goes and the next grab misses: the first delay again, not the second.
      svc.trimMemory();
      await disk.evict(r.key);
      frames.fail.add(r.source);
      expect(await svc.load(r).result, isNull);
      expect(svc.retryIn(r), ThumbnailService.fallbackRetryDelays.first);
    });
  });

  test('the next app start asks again for what failed in the last session', () async {
    gen.failures['/lib/item1.jpg'] = LibraryNativeErrorCode.ioError;
    expect(await svc.load(req(1)).result, isNull);
    expect(svc.hasFailed(req(1)), isTrue);
    // A new service over the same disk tier: failures are never written down.
    gen.failures.remove('/lib/item1.jpg');
    final next = make();
    expect(next.hasFailed(req(1)), isFalse);
    (await next.load(req(1)).result)!.dispose();
    expect(gen.started, ['/lib/item1.jpg', '/lib/item1.jpg']);
  });

  test('documents go to documentThumbnail; none means the type icon', () async {
    gen.noDocumentThumbnail.add('/lib/doc.docx');
    final none = await svc.load(req(9, kind: ThumbSourceKind.document, source: '/lib/doc.docx')).result;
    expect(none, isNull);
    expect(svc.hasFailed(req(9, kind: ThumbSourceKind.document, source: '/lib/doc.docx')), isTrue);
    final pdf = await svc.load(req(10, kind: ThumbSourceKind.document, source: '/lib/a.pdf')).result;
    expect(pdf, isNotNull);
    pdf!.dispose();
  });

  test('documents render at the requested scale (DPR) and key on it; media do not', () async {
    final at1 = req(11, c: ThumbSizeClass.l, kind: ThumbSourceKind.document, source: '/lib/b.pdf');
    final at3 = req(11, c: ThumbSizeClass.l, kind: ThumbSourceKind.document, source: '/lib/b.pdf', scale: 3);
    expect(at3.key, isNot(at1.key));
    expect(at3.key.relativePath, isNot(at1.key.relativePath));
    expect(at3.key.relativePath, contains('@3x/'));
    expect(at1.key.relativePath, isNot(contains('@')));
    expect(at3.at(ThumbSizeClass.m).key.scale, 3);
    // Media keys ignore the scale.
    expect(req(12, scale: 3).key, req(12).key);
    // 2.625 is kept to hundredths: 2.63, and a jitter below that shares the key.
    final odd = req(11, c: ThumbSizeClass.l, kind: ThumbSourceKind.document, source: '/lib/b.pdf', scale: 2.625);
    expect(odd.key.relativePath, contains('@2.63x/'));
    expect(req(11, c: ThumbSizeClass.l, kind: ThumbSourceKind.document, source: '/lib/b.pdf', scale: 2.6251).key, odd.key);

    (await svc.load(at3).result)!.dispose();
    expect(gen.scales, [3]);
    // The 1x request is its own job and its own file, not a hit on the 3x one.
    (await svc.load(at1).result)!.dispose();
    expect(gen.scales, [3, 1]);
    expect(disk.files.keys, containsAll([disk.pathOf(at1.key), disk.pathOf(at3.key)]));
    // And the 3x one is still a hit.
    (await svc.load(at3).result)!.dispose();
    expect(gen.scales, [3, 1]);
  });

  test('a cache file that does not decode is dropped and regenerated', () async {
    final r = req(4);
    disk.files[disk.pathOf(r.key)] = 'corrupt';
    final b = await svc.load(r).result;
    expect(b, isNotNull);
    expect(gen.started, ['/lib/item4.jpg']);
    expect(disk.files[disk.pathOf(r.key)], 'generated');
    b!.dispose();
  });

  group('JPEG fallback (V2-28: a HEIC the engine cannot decode)', () {
    late ThumbnailService heic;

    setUp(() {
      heic = ThumbnailService(disk: disk, generator: gen, decoder: decoder, format: NativeThumbnailFormat.heic);
      decoder.undecodable.add(NativeThumbnailFormat.heic);
    });

    test('a fresh HEIC that does not decode is regenerated as JPEG, not failed', () async {
      final r = req(21);
      final b = await heic.load(r).result;
      expect(b, isNotNull);
      expect(gen.formats, [NativeThumbnailFormat.heic, NativeThumbnailFormat.jpeg]);
      expect(heic.hasFailed(r), isFalse);
      expect(heic.stats.jpegFallbacks, 1);
      expect(heic.stats.failures, 0);
      expect(disk.files[disk.pathOf(r.key)], 'generated');
      expect(disk.parts, isEmpty);
      b!.dispose();
    });

    test('after one fallback the session asks JPEG directly', () async {
      (await heic.load(req(22)).result)!.dispose();
      expect(heic.effectiveFormat, NativeThumbnailFormat.jpeg);
      gen.formats.clear();
      (await heic.load(req(23)).result)!.dispose();
      expect(gen.formats, [NativeThumbnailFormat.jpeg]);
      expect(heic.stats.jpegFallbacks, 1);
    });

    test('a HEIC cache file from an earlier session is dropped and regenerated as JPEG', () async {
      final r = req(24);
      disk.files[disk.pathOf(r.key)] = 'generated:heic';
      final b = await heic.load(r).result;
      expect(b, isNotNull);
      expect(gen.formats, [NativeThumbnailFormat.heic, NativeThumbnailFormat.jpeg]);
      expect(disk.files[disk.pathOf(r.key)], 'generated');
      b!.dispose();
    });

    test('a decodable HEIC keeps HEIC; a JPEG that does not decode still fails', () async {
      decoder.undecodable.clear();
      (await heic.load(req(25)).result)!.dispose();
      expect(gen.formats, [NativeThumbnailFormat.heic]);
      expect(heic.effectiveFormat, NativeThumbnailFormat.heic);
      // JPEG written for a HEIC request (iOS < 17) that does not decode: no second attempt.
      gen.writesJpegFor.add(NativeThumbnailFormat.heic);
      final r = req(26);
      decoder.corrupt.add(disk.pathOf(r.key));
      expect(await heic.load(r).result, isNull);
      expect(heic.hasFailed(r), isTrue);
      expect(heic.stats.jpegFallbacks, 0);
    });

    test('a JPEG retry that does not decode either is failed once', () async {
      final r = req(27);
      decoder.corrupt.add(disk.pathOf(r.key));
      expect(await heic.load(r).result, isNull);
      expect(gen.formats, [NativeThumbnailFormat.heic, NativeThumbnailFormat.jpeg]);
      expect(heic.hasFailed(r), isTrue);
      expect(heic.stats.failures, 1);
      expect(disk.files.containsKey(disk.pathOf(r.key)), isFalse);
    });
  });

  test('prefetch moves the native window for ph: assets only, and ignores errors', () async {
    await svc.updatePrefetch(
      entering: [req(1, source: 'ph:A/L0/001'), req(2)],
      leaving: [req(3, source: 'ph:C/L0/001')],
      sizeClass: ThumbSizeClass.m,
    );
    expect(gen.caching.single.start, ['ph:A/L0/001']);
    expect(gen.caching.single.stop, ['ph:C/L0/001']);
    await svc.updatePrefetch(entering: [req(2)], leaving: const [], sizeClass: ThumbSizeClass.m);
    expect(gen.caching, hasLength(1));
  });

  test('dispose cancels everything and releases memory', () async {
    (await svc.load(req(2)).result)!.dispose();
    expect(svc.memory.bytes, greaterThan(0));
    gen.gated = true;
    final h = svc.load(req(1));
    svc.dispose();
    expect(await h.result, isNull);
    gen.releaseAll();
    await _settle();
    expect(svc.memory.bytes, 0);
    expect(await svc.load(req(5)).result, isNull);
  });

  test('ACCEPTANCE: memory never exceeds 64 MB under a 10,000-cell fling (fake decoder)', () async {
    // A fling over a 3-column grid of M thumbnails: 10,000 cells enter the viewport (≈ 30 visible
    // at a time); each cell asks for its thumbnail on entering and cancels on leaving. Every
    // tenth step the fling pauses long enough for the visible cells to finish, and those cells
    // keep their clones while visible.
    gen.gated = true;
    const visible = 30, cells = 10000;
    final live = <int, ThumbHandle>{};
    final shown = <int, ThumbBitmap>{};
    var maxRetained = 0;
    for (var i = 0; i < cells; i++) {
      final h = svc.load(req(i));
      live[i] = h;
      final cell = i;
      h.result.then((b) {
        if (b == null) return;
        if (identical(live[cell], h)) {
          shown[cell] = b;
        } else {
          b.dispose();
        }
      });
      final leaving = i - visible;
      if (leaving >= 0) {
        live.remove(leaving)!.cancel();
        shown.remove(leaving)?.dispose();
      }
      if (i % 10 == 9) {
        gen.releaseAll();
        await _settle();
      }
      expect(svc.memory.bytes, lessThanOrEqualTo(64 * 1024 * 1024));
      if (tracker.liveBytes > maxRetained) maxRetained = tracker.liveBytes;
    }
    gen.releaseAll();
    await _settle();
    expect(svc.memory.peakBytes, lessThanOrEqualTo(64 * 1024 * 1024));
    expect(svc.memory.evictions, greaterThan(0), reason: 'the budget was actually exercised');
    // Retained pixels: the cache plus at most the visible cells' clones (shared with the cache).
    expect(maxRetained, lessThanOrEqualTo(64 * 1024 * 1024 + visible * ThumbSizeClass.m.maxDecodedBytes));
    expect(svc.stats.dequeued, greaterThan(cells ~/ 2), reason: 'most flung-past cells never reached the platform');
    expect(gen.started.length, lessThan(cells ~/ 2));
    for (final b in shown.values) {
      b.dispose();
    }
    for (final h in live.values) {
      h.cancel();
    }
  });

  group('over the dart:io disk tier', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('hom04_svc_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('the cache survives a restart and is invalidated by a new modification time', () async {
      final root = thumbsRootIn(tmp.path);
      Future<(ThumbnailService, FakeGenerator)> open() async {
        final d = IoThumbDiskCache(root);
        await d.open();
        final g = _WritingGenerator();
        return (ThumbnailService(disk: d, generator: g, decoder: FakeDecoder(tracker), format: NativeThumbnailFormat.jpeg), g);
      }

      final (s1, g1) = await open();
      final v1 = req(1, modified: DateTime.utc(2026, 1, 1));
      (await s1.load(v1).result)!.dispose();
      expect(g1.started, hasLength(1));
      s1.dispose();

      final (s2, g2) = await open();
      (await s2.load(v1).result)!.dispose();
      expect(g2.started, isEmpty, reason: 'served from disk after the restart');
      expect(s2.stats.diskHits, 1);

      final v2 = req(1, modified: DateTime.utc(2026, 3, 1));
      (await s2.load(v2).result)!.dispose();
      expect(g2.started, hasLength(1), reason: 'a newer modification time regenerates');
      final files = Directory(root).listSync(recursive: true).whereType<File>().map((f) => f.path).toList();
      expect(files, hasLength(1), reason: 'the old version was removed');
      expect(files.single, endsWith('${v2.modifiedAt.millisecondsSinceEpoch}-${ThumbKey.renderVersion}.thumb'));
      s2.dispose();
    });
  });
}

/// Writes the part file like the platform would.
final class _WritingGenerator extends FakeGenerator {
  @override
  Future<NativeThumbnail> mediaThumbnail({
    required String requestId,
    required String source,
    required int width,
    required int height,
    required String outputPath,
    NativeThumbnailMode mode = NativeThumbnailMode.fill,
    NativeThumbnailFormat format = NativeThumbnailFormat.jpeg,
    double quality = 0.8,
    bool trimBorders = false,
  }) async {
    started.add(source);
    File(outputPath).writeAsBytesSync([0xFF, 0xD8, 0xFF]);
    return NativeThumbnail(path: outputPath, width: width, height: height, format: format);
  }
}

/// A [VideoFrameFallback] that "writes" a frame into the in-memory disk.
final class _FakeFrames implements VideoFrameFallback {
  _FakeFrames(this.disk);

  final MemoryThumbDisk disk;
  final List<String> asked = [];
  final Set<String> fail = {};

  @override
  Future<bool> grab({required String path, required int maxPixels, required String outputPath}) async {
    asked.add('$path@$maxPixels');
    if (fail.contains(path)) return false;
    disk.files[outputPath] = 'generated';
    return true;
  }
}
