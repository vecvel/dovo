// The photo tools' shared logic without widgets (ENGINE_TODO §3D): output formats and names, the
// chain a format needs, the runner (one job at a time, sizes, per-file failures, cancel), the
// preview scheduler (newest only, sources closed) and saving to each target.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/domain.dart' show unitSpace;
import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

const _jpeg = ImageFileInfo(format: 'jpeg', width: 4000, height: 3000);
const _p3 = ImageFileInfo(format: 'heif', width: 4032, height: 3024, hasProfile: true, profile: 'Display P3');
const _gif = ImageFileInfo(format: 'gif', width: 400, height: 300, frames: 12, animated: true);

void main() {
  group('output', () {
    test('formats: HEIC only where the system writes it, in chip order', () {
      expect(QuickOutputFormat.available(const ImageFeatures(writeHeic: true)), QuickOutputFormat.values);
      expect(QuickOutputFormat.available(ImageFeatures.none), isNot(contains(QuickOutputFormat.heic)));
      expect(QuickOutputFormat.ofSource('heif'), QuickOutputFormat.heic);
      expect(QuickOutputFormat.ofSource('apng'), QuickOutputFormat.png);
      expect(QuickOutputFormat.ofSource('avif'), isNull);
    });

    test('names: the original name, a word for what the tool did, the new extension', () {
      expect(quickToolOutputName('beach.heic', extension: 'jpg'), 'beach.jpg');
      expect(quickToolOutputName('beach.heic', suffix: 'resized', extension: 'jpg'), 'beach resized.jpg');
      expect(quickToolOutputName('.hidden', extension: 'png'), '.hidden.png');
      expect(quickToolOutputName('  ', extension: 'png'), 'Photo.png');
      expect(quickToolUniqueNames(['a.jpg', 'A.jpg', 'a.jpg', 'b.jpg']), ['a.jpg', 'A (2).jpg', 'a (3).jpg', 'b.jpg']);
    });

    test('size change: both sizes, then how much smaller or larger', () {
      String plain(String s) => s.replaceAll(unitSpace, ' ');
      expect(plain(quickSizeChange(12400000, 4100000)), '12.4 MB → 4.1 MB · 67% smaller');
      expect(plain(quickSizeChange(1000, 1500)), '1 KB → 1.5 KB · 50% larger');
      expect(plain(quickSizeChange(1000, 1001)), '1 KB → 1 KB', reason: 'under half a percent says nothing');
      expect(plain(quickSizeChange(0, 1500)), '1.5 KB', reason: 'nothing to compare with');
    });

    test('the chain: upright first, sRGB for formats without a profile, white behind a JPEG', () {
      const gif = QuickOutputSettings(format: QuickOutputFormat.gif);
      final gifOps = gif.chainFor(_p3).ops;
      expect(gifOps.first, isA<ImageOrient>());
      expect(gifOps.whereType<ImageConvert>(), hasLength(1));
      expect(gif.chainFor(_jpeg).ops.whereType<ImageConvert>(), isEmpty, reason: 'no profile, nothing to convert');
      expect(const QuickOutputSettings(format: QuickOutputFormat.png).chainFor(_p3).ops.whereType<ImageConvert>(), isEmpty);

      final jpeg = const QuickOutputSettings().chainFor(_p3, ops: [const ImageResize(100, 100)]).ops;
      expect(jpeg[1], isA<ImageResize>(), reason: "the tool's steps come after upright");
      expect(jpeg.last, isA<ImageShape>());
      expect(const QuickOutputSettings(format: QuickOutputFormat.png).chainFor(_p3).ops.whereType<ImageShape>(), isEmpty);
    });

    test('the output: quality, details, an animation kept where the format holds it', () {
      const s = QuickOutputSettings(format: QuickOutputFormat.gif, quality: 70, details: QuickDetails.none);
      final out = s.imageOutput(_gif);
      expect((out.format, out.quality, out.keep, out.frames), (ImageFileFormat.gif, 70, ImageMetadataKeep.colourOnly, ImageFrames.animation));
      expect(s.imageOutput(_gif, still: true).frames, ImageFrames.still);
      expect(const QuickOutputSettings().imageOutput(_gif).frames, ImageFrames.still, reason: 'a JPEG holds one frame');
      expect(const QuickOutputSettings(quality: 95).imageOutput(_jpeg).subsampling, ImageSubsampling.s444);
      expect(const QuickOutputSettings().imageOutput(_jpeg).subsampling, ImageSubsampling.s420);
      expect(const QuickOutputSettings().details.engine, ImageMetadataKeep.noLocation);
    });

    test('"Original" saves each photo in its own format, or the fallback where the device can\'t', () {
      const heic = ImageFileInfo(format: 'heif', width: 10, height: 10);
      const webp = ImageFileInfo(format: 'webp', width: 10, height: 10);
      final own = QuickOutputSettings.ownFormat(const ImageFeatures(writeHeic: true), fallback: QuickOutputFormat.png);
      expect([for (final i in [_jpeg, _gif, heic, webp]) own.formatFor(i)], [QuickOutputFormat.jpeg, QuickOutputFormat.gif, QuickOutputFormat.heic, QuickOutputFormat.png]);
      expect(own.imageOutput(heic).format, ImageFileFormat.heic);
      expect(QuickOutputSettings.ownFormat(ImageFeatures.none).formatFor(heic), QuickOutputFormat.jpeg, reason: 'no HEIC writer');
      expect(own.copyWith(keepFormat: false).formatFor(heic), QuickOutputFormat.png);
      expect(own.copyWith(format: QuickOutputFormat.jpeg).keepFormat, isTrue, reason: 'only the chips turn it off');
    });

    test('a photo saved unchanged is only a copy in its own format with every detail it has', () {
      const plain = ImageFileInfo(format: 'jpeg', width: 10, height: 10);
      const placed = ImageFileInfo(format: 'jpeg', width: 10, height: 10, hasExif: true, hasLocation: true);
      const moving = ImageFileInfo(format: 'gif', width: 10, height: 10, frames: 4, animated: true);
      final own = QuickOutputSettings.ownFormat(ImageFeatures.none);
      expect(own.keepsAsIs(plain), isTrue);
      expect(own.keepsAsIs(placed), isFalse, reason: 'its location goes');
      expect(own.copyWith(details: QuickDetails.all).keepsAsIs(placed), isTrue);
      expect(own.copyWith(details: QuickDetails.none).keepsAsIs(plain), isTrue, reason: 'no details to lose');
      expect(own.copyWith(details: QuickDetails.none, keepFormat: false).keepsAsIs(plain), isTrue, reason: 'JPEG is its own format');
      expect(own.copyWith(format: QuickOutputFormat.png, keepFormat: false).keepsAsIs(plain), isFalse, reason: 'another format');
      expect(own.keepsAsIs(moving), isTrue, reason: 'GIF keeps the animation');
    });
  });

  group('run', () {
    late Directory dir;
    late QuickToolHarness h;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('quick_tool_run_test_');
      h = QuickToolHarness();
    });
    tearDown(() => dir.deleteSync(recursive: true));

    List<QuickToolJob> jobs(int n, {String name = 'beach'}) => [
          for (var i = 0; i < n; i++) QuickToolJob.single(i, name: name, chain: const QuickOutputSettings().chainFor),
        ];

    test('one job at a time: unique names, sizes, every source closed', () async {
      final photos = [h.photo('a.jpg', bytes: 5000), h.photo('b.jpg', bytes: 3000)];
      final progress = <double>[];
      final run = QuickToolRun(engine: h.engine, photos: photos, jobs: jobs(2), directory: dir.path);
      final result = await run.run(onProgress: (p) => progress.add(p.fraction));
      expect([for (final o in result.outputs) o.name], ['beach.jpg', 'beach (2).jpg']);
      expect([for (final o in result.outputs) File(o.path).existsSync()], [true, true]);
      expect((result.inputBytes, result.outputBytes), (8000, 2000));
      expect(h.fake.openSources, 0);
      expect(h.fake.calls.where((c) => c == 'open' || c == 'save'), ['open', 'save', 'open', 'save'], reason: 'one full-size job at a time');
      expect(progress.first, 0);
      expect(progress.last, 1);
    });

    test('a failing photo is reported and the rest still run', () async {
      final photos = [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')];
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      final result = await QuickToolRun(engine: h.engine, photos: photos, jobs: jobs(3), directory: dir.path).run();
      expect(result.outputs, hasLength(2));
      expect(result.failures.single.inputs, [0]);
      expect(result.failures.single.reason, 'The photo is too large.');
      expect(h.fake.openSources, 0);
    });

    test('a built job opens what it reads, makes a picture for its chain, and every source is closed', () async {
      final photos = [h.photo('a.jpg', bytes: 5000), h.photo('b.jpg', bytes: 3000)];
      final job = QuickToolJob.built(
        inputs: const [0, 1],
        name: 'joined',
        builder: (c) async {
          final a = await c.open(photos[0]);
          final b = await c.open(photos[1]);
          final matte = await c.openBytes(await c.engine.encode(ImageChain.input().savedAs(const ImageOutput(ImageFileFormat.png)), [a], task: c.task));
          return QuickBuiltChain(ImageChain.input(ops: const [ImageMatte(2)]).savedAs(const ImageOutput(ImageFileFormat.png)), [a, b, matte]);
        },
      );
      final result = await QuickToolRun(engine: h.engine, photos: photos, jobs: [job], directory: dir.path).run();
      expect(result.outputs.single.name, 'joined.png');
      expect(result.outputs.single.inputs, [0, 1]);
      expect(result.inputBytes, 8000, reason: 'each photo counted once, from what the engine read');
      expect(h.fake.openSources, 0);
      expect(h.fake.calls.where((c) => c != 'close'), ['open', 'open', 'encode', 'openBytes', 'save']);
    });

    test('a built job that fails is reported with its photos and closes what it opened', () async {
      final photos = [h.photo('a.jpg')];
      final job = QuickToolJob.built(
        inputs: const [0],
        name: 'a',
        builder: (c) async {
          await c.open(photos[0]);
          throw const ImageEngineException(ImageErrorCode.platform, 'no subject');
        },
      );
      final result = await QuickToolRun(engine: h.engine, photos: photos, jobs: [job], directory: dir.path).run();
      expect(result.failures.single.code, ImageErrorCode.platform);
      expect(h.fake.openSources, 0);
    });

    test('a chain saving each frame makes one output per frame, numbered in order', () async {
      final photos = [h.photo('spin.gif', format: 'gif', animated: true, bytes: 900), h.photo('one.gif', format: 'gif', animated: true)];
      final each = [
        for (var i = 0; i < 2; i++)
          QuickToolJob.single(
            i,
            name: 'spin',
            chain: (info) => ImageChain.input(frames: [
              for (var f = 0; f < (i == 0 ? 12 : 1); f++) ImageFrameRef(0, f, Duration.zero),
            ]).savedAs(const ImageOutput(ImageFileFormat.png, frames: ImageFrames.each)),
          ),
      ];
      final result = await QuickToolRun(engine: h.engine, photos: photos, jobs: each, directory: dir.path).run();
      final names = [for (final o in result.outputs) o.name];
      expect(names.take(3), ['spin 01.png', 'spin 02.png', 'spin 03.png']);
      expect(names.length, 13);
      expect(names.last, 'spin (2) 1.png', reason: "one frame keeps the pattern's number; the second job's name is its own");
      expect(result.outputs.every((o) => File(o.path).existsSync()), isTrue);
      expect(result.inputBytes, 900 + 4000, reason: 'each photo counted once');
    });

    test('a job may measure candidates in memory, then saves the one it picks', () async {
      final photos = [h.photo('a.jpg')];
      final measured = <int>[];
      final job = QuickToolJob.single(
        0,
        name: 'a',
        chain: const QuickOutputSettings().chainFor,
        refine: (info, measure) async {
          for (final q in [90, 40]) {
            measured.add(await measure(QuickOutputSettings(quality: q).chainFor(info)));
          }
          return const QuickOutputSettings(quality: 40).chainFor(info);
        },
      );
      final result = await QuickToolRun(engine: h.engine, photos: photos, jobs: [job], directory: dir.path).run();
      expect(measured, [4, 4], reason: "the fake engine's files are 4 bytes");
      expect(h.fake.calls.where((c) => c == 'encode' || c == 'save'), ['encode', 'encode', 'save']);
      expect(h.fake.saved.last.$1.output?.quality, 40);
      expect(result.outputs.single.name, 'a.jpg');
      expect(h.fake.openSources, 0);
    });

    test('cancel stops the run and keeps nothing', () async {
      final photos = [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')];
      final run = QuickToolRun(engine: h.engine, photos: photos, jobs: jobs(3), directory: dir.path);
      final result = await run.run(onProgress: (p) {
        if (p.done == 2) run.cancel();
      });
      expect(result.cancelled, isTrue);
      expect(result.outputs, isEmpty);
      expect(dir.listSync(), isEmpty, reason: 'the files made before cancel are deleted');
      expect(h.fake.openSources, 0);
    });
  });

  group('preview scheduler', () {
    test('only the newest request is shown, and released sources are closed', () async {
      final h = QuickToolHarness();
      final photo = h.photo('a.jpg');
      final shown = <QuickPreview>[];
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.add, debounce: const Duration(milliseconds: 5));
      final info = await scheduler.info(photo);
      for (final quality in [10, 50, 90]) {
        scheduler.request(QuickPreviewRequest(
          inputs: [photo],
          chain: QuickOutputSettings(quality: quality).chainFor(info),
          saveAs: QuickOutputSettings(quality: quality).imageOutput(info, still: true),
          size: (info.displayWidth, info.displayHeight),
        ));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(shown, hasLength(1));
      expect(shown.single.estimatedBytes, greaterThan(0), reason: 'a saved look gives a size estimate');
      expect(h.fake.calls.where((c) => c == 'open'), hasLength(1), reason: 'the photo is opened once');
      expect(h.fake.calls.where((c) => c == 'openBytes'), hasLength(1), reason: 'the saved look is read back once');
      expect(h.fake.openSources, 1, reason: 'the photo stays open for the next preview');
      await scheduler.release();
      expect(h.fake.openSources, 0);
      await scheduler.dispose();
    });

    test('a built preview keeps its photo open for the next one and closes the pictures it made', () async {
      final h = QuickToolHarness();
      final photo = h.photo('a.jpg');
      final shown = <QuickPreview>[];
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.add, debounce: Duration.zero);
      Future<QuickBuiltChain> build(QuickChainContext c) async {
        final source = await c.open(photo);
        final matte = await c.openBytes(await c.engine.encode(ImageChain.input().savedAs(const ImageOutput(ImageFileFormat.png)), [source], task: c.task));
        return QuickBuiltChain(ImageChain.input(ops: const [ImageMatte(1)]), [source, matte]);
      }

      for (var i = 0; i < 2; i++) {
        scheduler.request(QuickPreviewRequest.built(build));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(shown, hasLength(2));
      expect(h.fake.calls.where((c) => c == 'open'), hasLength(1), reason: 'the photo is opened once');
      expect(h.fake.openSources, 1, reason: 'only the photo stays open');
      await scheduler.dispose();
      expect(h.fake.openSources, 0);
    });

    test('an animation saved as one plays: every frame as saved comes with the preview', () async {
      final h = QuickToolHarness();
      final photos = [h.photo('a.jpg'), h.photo('b.jpg'), h.photo('c.jpg')];
      final shown = Completer<QuickPreview>();
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.complete, debounce: Duration.zero);
      final sources = [for (final p in photos) await scheduler.info(p)];
      expect(sources, hasLength(3));
      scheduler.request(QuickPreviewRequest(
        inputs: photos,
        chain: ImageChain.input(frames: [for (var i = 0; i < 3; i++) ImageFrameRef(i, 0, const Duration(milliseconds: 200))]),
        saveAs: const ImageOutput(ImageFileFormat.gif, frames: ImageFrames.animation),
      ));
      final p = await shown.future;
      expect(p.frames, hasLength(3));
      expect(h.fake.calls, contains('frames'));
      expect(h.fake.openSources, 3, reason: 'the saved animation is closed again');
      await scheduler.dispose();
    });

    test('a preview never decodes more than its pixel budget', () async {
      final h = QuickToolHarness();
      final photo = h.photo('big.jpg', width: 8000, height: 6000);
      final shown = Completer<QuickPreview>();
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.complete, debounce: Duration.zero, maxPixels: 1 << 20);
      final info = await scheduler.info(photo);
      scheduler.request(QuickPreviewRequest(inputs: [photo], chain: const QuickOutputSettings().chainFor(info)));
      final p = await shown.future;
      expect(p.pixels.width * p.pixels.height, lessThanOrEqualTo(1 << 20));
      await scheduler.dispose();
    });

    test('a layout reads screen-size copies: each made once, the photos closed, a larger one when asked', () async {
      final h = QuickToolHarness();
      final a = h.photo('a.jpg', width: 8000, height: 6000);
      final b = h.photo('b.heic', format: 'heif');
      final shown = <QuickPreview>[];
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.add, debounce: Duration.zero);
      Future<void> ask(int pixels) async {
        scheduler.request(QuickPreviewRequest.onCopies(
          inputs: [a, b],
          build: (_) => ImageChain.canvas(400, 200, ops: [const ImageLayer(1, x: 200)]),
          copyPixels: pixels,
        ));
        await pumpEventQueue();
      }

      await ask(1 << 18);
      expect(shown, hasLength(1));
      // Two copies (preview, then opened as a file), then the layout's preview.
      expect(h.fake.calls.where((c) => c == 'openBytes'), hasLength(2));
      expect(h.fake.calls.where((c) => c == 'preview'), hasLength(3));
      expect(h.fake.openSources, 2, reason: 'only the copies stay open, not the photos');
      final layout = h.fake.calls.length;
      await ask(1 << 18);
      expect(h.fake.calls.length, layout, reason: 'the same picture again needs no engine work');
      expect(shown, hasLength(2));
      expect(identical(shown[0], shown[1]), isTrue);
      await ask(1 << 20);
      expect(h.fake.calls.where((c) => c == 'openBytes'), hasLength(4), reason: 'larger copies for larger cells');
      expect(h.fake.openSources, 2, reason: 'the smaller copies are closed');
      await scheduler.dispose();
      expect(h.fake.openSources, 0);
    });

    test('describe reads a photo without keeping it open', () async {
      final h = QuickToolHarness();
      final photo = h.photo('a.jpg', width: 640, height: 480);
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: (_) {});
      expect((await scheduler.describe(photo)).width, 640);
      expect(h.fake.openSources, 0);
      await scheduler.dispose();
    });
  });

  group('previews on copies', () {
    test('a layered chain is built over a screen-size copy, made once, the photo closed once copied', () async {
      final h = QuickToolHarness();
      final photo = h.photo('big.jpg', width: 8000, height: 6000);
      final shown = <QuickPreview>[];
      final built = <ImageFileInfo>[];
      final scheduler = QuickPreviewScheduler(engine: h.engine, onPreview: shown.add, debounce: Duration.zero, maxPixels: 1 << 20);
      for (var i = 0; i < 2; i++) {
        scheduler.request(QuickPreviewRequest.onCopies(
          inputs: [photo],
          build: (infos) {
            built.add(infos.single);
            return ImageChain.canvas(infos.single.width, infos.single.height, ops: [ImageLayer(0)]);
          },
        ));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(shown, hasLength(2));
      final copy = built.first;
      expect(copy.width * copy.height, lessThanOrEqualTo(1 << 20), reason: 'never the full-size photo');
      expect(copy.width / copy.height, closeTo(8000 / 6000, 0.01));
      expect((copy.orientation, copy.format), (1, 'jpeg'));
      expect(h.fake.calls.where((c) => c == 'openBytes'), hasLength(1), reason: 'the copy is made once');
      expect(h.fake.calls.where((c) => c == 'preview'), hasLength(2), reason: 'the copy, then one preview: the same picture again needs no engine work');
      expect(h.fake.openSources, 1, reason: 'only the copy stays open for the next preview');
      await scheduler.release();
      expect(h.fake.openSources, 0);
      await scheduler.dispose();
    });

    test('the copy is a bitmap: 24-bit when opaque, 32-bit with an alpha mask otherwise', () {
      ByteData header(Uint8List b) => ByteData.sublistView(b);
      final opaque = quickBitmapOf(ImagePixels(3, 2, 4, Uint8List.fromList([for (var i = 0; i < 6; i++) ...[10, 20, 30, 255]])));
      final o = header(opaque);
      expect(String.fromCharCodes(opaque.sublist(0, 2)), 'BM');
      expect((o.getInt32(18, Endian.little), o.getInt32(22, Endian.little), o.getUint16(28, Endian.little)), (3, -2, 24));
      expect(opaque.length, 122 + 12 * 2, reason: 'rows padded to four bytes');
      expect(opaque.sublist(122, 125), [30, 20, 10], reason: 'blue, green, red');

      final clear = quickBitmapOf(ImagePixels(2, 1, 4, Uint8List.fromList([1, 2, 3, 0, 4, 5, 6, 128])));
      final c = header(clear);
      expect((c.getUint16(28, Endian.little), c.getUint32(30, Endian.little), c.getUint32(66, Endian.little)), (32, 3, 0xFF000000));
      expect(clear.sublist(122), [1, 2, 3, 0, 4, 5, 6, 128]);

      final gray = quickBitmapOf(ImagePixels(1, 1, 1, Uint8List.fromList([77])));
      expect(gray.sublist(122, 125), [77, 77, 77]);
    });
  });

  group('save', () {
    late QuickToolHarness h;
    late List<QuickToolInput> photos;
    late List<QuickToolOutput> outputs;
    setUp(() {
      h = QuickToolHarness();
      photos = [h.photo('a.jpg', folder: 'trip'), h.photo('b.jpg')];
      outputs = [
        for (var i = 0; i < 2; i++)
          QuickToolOutput(path: '/tmp/out$i.png', name: 'out$i.png', format: ImageFileFormat.png, bytes: 10, inputs: [i], inputBytes: 20),
      ];
    });

    test('targets: Dovo, Photos, Files and Share where the port offers them', () {
      expect(quickSaveTargets(h.port), QuickSaveTarget.values);
      expect(quickSaveTargets(const QuickToolsPort()), isEmpty);
      expect(quickSaveTargetLabel(QuickSaveTarget.files, QuickToolHarness(targets: const {SaveOutTarget.downloads}).port), 'Downloads');
    });

    test('Dovo: next to each original', () async {
      final outcome = await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.dovo);
      expect((outcome.saved, outcome.failed, outcome.entries.length), (2, 0, 2));
      expect([for (final (item, _) in h.librarySaves) item.folder?.value], ['fd_trip', null]);
      expect([for (final (item, _) in h.librarySaves) item.mime], ['image/png', 'image/png']);
    });

    test('Photos and Files go through the file-out port; a refusal says so', () async {
      expect((await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.photos)).saved, 2);
      expect(h.fileOut.saves.single.$2, SaveOutTarget.photos);
      expect((await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.files)).saved, 2);
      expect(h.fileOut.saves.last.$2, SaveOutTarget.files);
      h.fileOut.failNext = const FileOutException(FileOutError.denied);
      final denied = await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.photos);
      expect((denied.saved, denied.denied), (0, true));
      h.fileOut.cancelNext = true;
      expect((await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.files)).cancelled, isTrue);
      expect((await saveQuickToolOutputs(h.port, outputs, photos, QuickSaveTarget.share)).saved, 2);
      expect(h.fileOut.shares.single, ['out0.png', 'out1.png']);
    });
  });

  testWidgets('a layer over the preview changes the settings, and the preview with them', (tester) async {
    final h = QuickToolHarness();
    await h.pump(tester, _overlayTool, [h.photo('a.jpg')]);
    expect(find.byKey(_OverlaySpec.layer), findsOneWidget);
    expect(h.previewed.last.ops.whereType<ImageCrop>().single.x, 0);
    await tester.tap(find.byKey(_OverlaySpec.layer));
    await h.settle(tester);
    expect(h.previewed.last.ops.whereType<ImageCrop>().single.x, 1, reason: 'the tapped setting is in the newest preview');
  });

  testWidgets("a tool's preferred place to save is chosen first where the device offers it", (tester) async {
    final h = QuickToolHarness();
    await h.pump(tester, _overlayTool, [h.photo('a.jpg')]);
    await h.run(tester);
    expect(h.fileOut.saves.single.$2, SaveOutTarget.photos);
    expect(h.librarySaves, isEmpty);
    await h.tap(tester, find.byKey(QuickResultKeys.done));

    final noPhotos = QuickToolHarness(targets: const {SaveOutTarget.files});
    await noPhotos.pump(tester, _overlayTool, [noPhotos.photo('a.jpg')]);
    await noPhotos.run(tester);
    expect(noPhotos.librarySaves, hasLength(1), reason: 'Dovo, the first place, where Photos is not offered');
  });

  testWidgets('a tool that reads its inputs itself: no photo opened, its own picker title', (tester) async {
    final h = QuickToolHarness();
    await h.pump(tester, _pdfTool, [h.photo('report.pdf', format: 'pdf')]);
    expect(h.fake.calls, isNot(contains('open')), reason: 'the tool said what the file is');
    expect(h.fake.calls, contains('openBytes'), reason: 'its preview is a picture it made');
    expect(find.byKey(QuickToolKeys.run), findsOneWidget);
    h.nextPick = [h.photo('other.pdf', format: 'pdf')];
    await h.tap(tester, find.byKey(QuickToolKeys.add));
    expect(h.picks.last, ('Choose a PDF', false));
  });

  test('the fake engine is the one the harness wraps', () {
    expect(QuickToolHarness(engine: FakeImageEngine(features: ImageFeatures.none)).engine.features.writeHeic, isFalse);
  });
}

const _overlayTool = QuickToolDefinition(
  id: QuickToolId.convert,
  title: 'Overlay',
  description: 'A layer over the preview',
  icon: DovoIcons.photo,
  keywords: [],
  builder: _overlayScreen,
);

Widget _overlayScreen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<int>(tool: tool, spec: const _OverlaySpec(), inputs: inputs);

final class _OverlaySpec extends QuickToolSpec<int> {
  const _OverlaySpec();

  static const layer = ValueKey('overlay-layer');

  @override
  int initialSettings(QuickToolContext context) => 0;

  @override
  String actionLabel(int photos) => 'Run';

  @override
  String get runningLabel => 'Running';

  @override
  Widget? previewView(BuildContext context, QuickToolContext tool, int settings, ValueChanged<int> update, QuickPreviewView card) =>
      card.withOverlay(GestureDetector(key: layer, behavior: HitTestBehavior.opaque, onTap: () => update(settings + 1)));

  @override
  QuickPreviewRequest? preview(QuickToolContext context, int settings, QuickOutputSettings output) =>
      QuickPreviewRequest(inputs: [context.photo], chain: ImageChain.input(ops: [ImageCrop(settings, 0, 100, 100)]));

  @override
  QuickSaveTarget? get preferredTarget => QuickSaveTarget.photos;

  @override
  List<QuickToolJob> jobs(QuickToolContext context, int settings, QuickOutputSettings output) =>
      [QuickToolJob.single(0, name: 'a.jpg', chain: (info) => ImageChain.input().savedAs(const ImageOutput(ImageFileFormat.jpeg)))];
}

const _pdfTool = QuickToolDefinition(
  id: QuickToolId.pdfToPhotos,
  title: 'Pages',
  description: 'Pages as photos',
  icon: DovoIcons.photo,
  inputs: QuickToolInputs.single,
  accepts: QuickToolAccepts.pdfs,
  builder: _pdfScreen,
);

Widget _pdfScreen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<int>(tool: tool, spec: const _PdfSpec(), inputs: inputs);

final class _PdfSpec extends QuickToolSpec<int> {
  const _PdfSpec();

  @override
  int initialSettings(QuickToolContext context) => 0;

  @override
  String actionLabel(int photos) => 'Run';

  @override
  String get runningLabel => 'Running';

  @override
  Future<ImageFileInfo>? inspect(QuickToolInput input) async => const ImageFileInfo(format: 'pdf', width: 612, height: 792, frames: 3);

  @override
  QuickPreviewRequest? preview(QuickToolContext context, int settings, QuickOutputSettings output) =>
      QuickPreviewRequest.built((c) async => QuickBuiltChain(ImageChain.input(), [await c.openBytes(Uint8List(8))]));

  @override
  List<QuickToolJob> jobs(QuickToolContext context, int settings, QuickOutputSettings output) => const [];
}
