// LNK-01 (docs/v1.2/player/LINK_VIDEOS.md): the resume-frame store (file naming, one write per
// media, the cap, cleanup), the capture rules (skip cases) and the Continue watching card's
// picture choice (frame > library thumbnail > placeholder).

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_library_native/dovo_library_native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'resume_frames_support.dart';

const _pngBytes = <int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3];

void main() {
  late Directory support;
  late FakeFrameEncoder encoder;
  late ResumeFrameStore store;

  setUp(() async {
    support = Directory.systemTemp.createTempSync('lnk01_');
    encoder = FakeFrameEncoder();
    store = ResumeFrameStore(root: ResumeFrameStore.rootIn(support.path), encoder: encoder);
    await store.open();
  });

  tearDown(() {
    store.dispose();
    if (support.existsSync()) support.deleteSync(recursive: true);
  });

  group('file naming', () {
    test('frames live at <support>/dovo/resume_frames/<sha256 of pathOrUri>.jpg', () {
      const uri = 'https://example.com/videos/clip.mkv?token=1';
      final sep = Platform.pathSeparator;
      expect(store.root, '${support.path}${sep}dovo${sep}resume_frames');
      const digest = 'b155827ccf9f65a6a5666bc47107b7760688d312bb7de566d0606f365a799d4a'; // sha256 of uri
      expect(ResumeFrameStore.fileNameFor(uri), '$digest.jpg');
      expect(store.pathFor(uri), '${store.root}$sep$digest.jpg');
      expect(ResumeFrameStore.fileNameFor('/a/b.mp4'), isNot(ResumeFrameStore.fileNameFor('/a/c.mp4')));
    });

    test('a save encodes at most 640 px at about 80 % and lands under the name', () async {
      expect(store.lookup('/v/a.mp4'), isNull);
      final saved = await store.save('/v/a.mp4', Uint8List.fromList(_pngBytes));
      expect(saved, isTrue);
      expect(encoder.calls.single.maxSide, 640);
      expect(encoder.calls.single.quality, closeTo(0.8, 0.001));
      expect(encoder.calls.single.sourcePath, endsWith('.png'));
      final frame = store.lookup('/v/a.mp4');
      expect(frame, isNotNull);
      expect(frame!.path, store.pathFor('/v/a.mp4'));
      expect(File(frame.path).readAsBytesSync(), _pngBytes);
      // No source or part files are left behind.
      expect(Directory(store.root).listSync().map((e) => e.path), [frame.path]);
    });

    test('a failed encode keeps the previous frame and leaves no part file', () async {
      await store.save('/v/a.mp4', Uint8List.fromList(_pngBytes));
      final before = store.lookup('/v/a.mp4');
      encoder.fail = true;
      expect(await store.save('/v/a.mp4', Uint8List.fromList([1, 2, 3])), isFalse);
      expect(store.lookup('/v/a.mp4'), before);
      expect(Directory(store.root).listSync(), hasLength(1));
    });

    test('open removes part files a previous run left and excludes the folder from backups', () async {
      File('${store.root}${Platform.pathSeparator}.left.0.part.jpg').writeAsBytesSync([1]);
      final excluded = <String>[];
      await store.open(excludeFromBackup: (path) async => excluded.add(path));
      expect(excluded, [store.root]);
      expect(Directory(store.root).listSync(), isEmpty);
    });
  });

  group('one write in flight per media', () {
    test('a second save of the same media while the first runs is skipped', () async {
      encoder.gate = Gate();
      final first = store.save('/v/a.mp4', Uint8List.fromList(_pngBytes));
      await encoder.started.future;
      expect(store.isWriting('/v/a.mp4'), isTrue);
      expect(await store.save('/v/a.mp4', Uint8List.fromList(_pngBytes)), isFalse);
      encoder.gate!.open();
      expect(await first, isTrue);
      expect(store.isWriting('/v/a.mp4'), isFalse);
      expect(encoder.calls, hasLength(1));
    });

    test('another media saves meanwhile', () async {
      encoder.gate = Gate();
      final first = store.save('/v/a.mp4', Uint8List.fromList(_pngBytes));
      await encoder.started.future;
      final second = store.save('/v/b.mp4', Uint8List.fromList(_pngBytes));
      encoder.gate!.open();
      expect(await first, isTrue);
      expect(await second, isTrue);
    });
  });

  group('the cap', () {
    test('past 200 frames the oldest go first', () async {
      final base = DateTime(2026, 1, 1);
      for (var i = 0; i < 200; i++) {
        final file = File(store.pathFor('/v/$i.mp4'))..writeAsBytesSync([i % 256]);
        file.setLastModifiedSync(base.add(Duration(minutes: i)));
      }
      expect(await store.save('/v/new.mp4', Uint8List.fromList(_pngBytes)), isTrue);
      expect(store.lookup('/v/new.mp4'), isNotNull);
      expect(store.lookup('/v/0.mp4'), isNull, reason: 'the oldest frame goes');
      expect(store.lookup('/v/1.mp4'), isNotNull);
      expect(store.lookup('/v/199.mp4'), isNotNull);
      final jpgs = Directory(store.root).listSync().where((e) => e.path.endsWith('.jpg'));
      expect(jpgs, hasLength(ResumeFrameStore.defaultMaxFiles));
    });

    test('a smaller cap keeps the newest', () async {
      final small = ResumeFrameStore(root: store.root, encoder: encoder, maxFiles: 2);
      final base = DateTime(2026, 1, 1);
      for (final (i, name) in ['a', 'b'].indexed) {
        File(small.pathFor('/v/$name.mp4'))
          ..writeAsBytesSync([1])
          ..setLastModifiedSync(base.add(Duration(minutes: i)));
      }
      await small.save('/v/c.mp4', Uint8List.fromList(_pngBytes));
      expect(small.lookup('/v/a.mp4'), isNull);
      expect(small.lookup('/v/b.mp4'), isNotNull);
      expect(small.lookup('/v/c.mp4'), isNotNull);
      small.dispose();
    });
  });

  group('cleanup', () {
    Future<void> seed(List<String> keys) async {
      for (final key in keys) {
        await store.save(key, Uint8List.fromList(_pngBytes));
      }
    }

    test('remove, removeAll and retainOnly delete frames and notify', () async {
      await seed(['/v/a.mp4', '/v/b.mp4', 'https://h.example/c.mp4', '/v/d.mp4']);
      var changes = 0;
      void count() => changes++;
      store.changes.addListener(count);
      await store.remove('/v/a.mp4');
      expect(store.lookup('/v/a.mp4'), isNull);
      await store.removeAll(['/v/b.mp4', '/v/not-there.mp4']);
      expect(store.lookup('/v/b.mp4'), isNull);
      await store.retainOnly(['https://h.example/c.mp4']);
      expect(store.lookup('https://h.example/c.mp4'), isNotNull);
      expect(store.lookup('/v/d.mp4'), isNull);
      expect(changes, 3);
      // Nothing to delete: no notification.
      await store.remove('/v/a.mp4');
      expect(changes, 3);
      store.changes.removeListener(count);
    });

    test('move takes the frame along to the new key', () async {
      await seed(['https://h.example/c.mp4']);
      expect(await store.move('https://h.example/c.mp4', '/library/c.mp4'), isTrue);
      expect(store.lookup('https://h.example/c.mp4'), isNull);
      expect(store.lookup('/library/c.mp4'), isNotNull);
      expect(await store.move('/missing.mp4', '/x.mp4'), isFalse);
    });

    test('the native encoder asks the platform for a fitted JPEG', () async {
      final generator = FakeThumbnailGenerator();
      final native = NativeResumeFrameEncoder(generator);
      final ok = await native.encode(sourcePath: '/s.png', outputPath: '/o.jpg', maxSide: 640, quality: 0.8);
      expect(ok, isTrue);
      expect(generator.requests.single, (source: '/s.png', width: 640, height: 640, mode: NativeThumbnailMode.fit, format: NativeThumbnailFormat.jpeg, quality: 0.8));
      generator.throwOnNext = true;
      expect(await native.encode(sourcePath: '/s.png', outputPath: '/o.jpg', maxSide: 640, quality: 0.8), isFalse);
    });
  });

  group('capture rules', () {
    final media = localMedia('/v/clip.mp4');

    test('skip reasons: nothing open, not decoded, video off, under 2 s', () {
      expect(resumeFrameSkipReason(const PlayerState()), ResumeFrameSkip.nothingOpen);
      expect(resumeFrameSkipReason(decodedState(media, status: PlaybackStatus.loading)), ResumeFrameSkip.notDecoded);
      expect(resumeFrameSkipReason(decodedState(media, status: PlaybackStatus.error)), ResumeFrameSkip.notDecoded);
      expect(resumeFrameSkipReason(decodedState(media, duration: Duration.zero)), ResumeFrameSkip.notDecoded);
      expect(resumeFrameSkipReason(decodedState(media, videoTracks: false)), ResumeFrameSkip.notDecoded);
      expect(resumeFrameSkipReason(decodedState(media, selectedVideo: 'no')), ResumeFrameSkip.videoOff);
      expect(resumeFrameSkipReason(decodedState(media), videoHidden: true), ResumeFrameSkip.videoOff);
      expect(
        resumeFrameSkipReason(decodedState(media, position: const Duration(milliseconds: 1999))),
        ResumeFrameSkip.tooEarly,
      );
      expect(resumeFrameSkipReason(decodedState(media, position: const Duration(seconds: 2))), isNull);
      expect(resumeFrameSkipReason(decodedState(media, status: PlaybackStatus.paused)), isNull);
    });

    test('a capture asks the engine for the picture without subtitles and stores it', () async {
      final engine = CountingEngine(bytes: Uint8List.fromList(_pngBytes));
      final capturer = ResumeFrameCapturer(engine: engine, store: store);
      expect(await capturer.capture(decodedState(media)), isTrue);
      expect(engine.calls, [false]);
      expect(store.lookup(media.pathOrUri), isNotNull);
      // The same frame again (same media, same position) is not saved twice.
      expect(await capturer.capture(decodedState(media)), isFalse);
      expect(engine.calls, [false]);
      expect(await capturer.capture(decodedState(media, position: const Duration(seconds: 30))), isTrue);
    });

    test('skipped captures never ask the engine', () async {
      final engine = CountingEngine(bytes: Uint8List.fromList(_pngBytes));
      final capturer = ResumeFrameCapturer(engine: engine, store: store);
      expect(await capturer.capture(decodedState(media, position: const Duration(seconds: 1))), isFalse);
      expect(await capturer.capture(decodedState(media, selectedVideo: 'no')), isFalse);
      expect(await capturer.capture(decodedState(media), videoHidden: true), isFalse);
      expect(await capturer.capture(decodedState(media, status: PlaybackStatus.loading)), isFalse);
      expect(engine.calls, isEmpty);
      expect(store.lookup(media.pathOrUri), isNull);
    });

    test('without a store or a picture nothing is written', () async {
      final engine = CountingEngine(bytes: null);
      expect(await ResumeFrameCapturer(engine: engine, store: null).capture(decodedState(media)), isFalse);
      expect(engine.calls, isEmpty);
      expect(await ResumeFrameCapturer(engine: engine, store: store).capture(decodedState(media)), isFalse);
      expect(engine.calls, [false]);
      expect(store.lookup(media.pathOrUri), isNull);
    });

    test('the controller-owned position decides, not a stray 0 in the state', () async {
      final engine = CountingEngine(bytes: Uint8List.fromList(_pngBytes));
      final capturer = ResumeFrameCapturer(engine: engine, store: store);
      final state = decodedState(media, position: Duration.zero, status: PlaybackStatus.paused);
      expect(await capturer.capture(state, position: const Duration(seconds: 12)), isTrue);
    });
  });

  group('the card picture', () {
    final frame = ResumeFrame(path: '/f.jpg', modified: DateTime(2026, 11, 23, 10));
    const library = SizedBox(key: ValueKey('library-thumb'));

    test('frame first, over the library thumbnail', () {
      final picture = homeRecentPicture(frame: frame, library: library, icon: const IconData(1));
      expect(picture, isA<HomeResumeFrame>());
      final shown = picture! as HomeResumeFrame;
      expect(shown.fallback, same(library));
      expect(shown.frame, frame);
    });

    test('a link with a frame: the frame over the placeholder', () {
      final picture = homeRecentPicture(frame: frame, library: null, icon: const IconData(1));
      expect(picture, isA<HomeResumeFrame>());
      expect((picture! as HomeResumeFrame).fallback, isNot(same(library)));
    });

    test('no frame: the library thumbnail, else null (the placeholder)', () {
      expect(homeRecentPicture(frame: null, library: library, icon: const IconData(1)), same(library));
      expect(homeRecentPicture(frame: null, library: null, icon: const IconData(1)), isNull);
    });

    test('the image is keyed by path and modification time', () {
      final later = ResumeFrame(path: frame.path, modified: frame.modified.add(const Duration(seconds: 1)));
      expect(ResumeFrameImage(frame), ResumeFrameImage(frame));
      expect(ResumeFrameImage(frame), isNot(ResumeFrameImage(later)));
      expect(ResumeFrameImage(frame).toString(), isNot(contains('/f.jpg')));
      expect(frame.toString(), isNot(contains('/f.jpg')));
    });
  });
}
