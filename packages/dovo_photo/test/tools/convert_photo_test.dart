// Convert photo, the reference photo tool (ENGINE_TODO §3D), through the shared screen on the fake
// engine: the starting format, the formats this device saves, converting one and many photos to
// each target, names, details, per-file failures, a refused Photos access, Add and Remove, the
// result sheet, the catalog and the chooser, and the surface matrix with the owner's UI rules.

import 'dart:async';

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

Future<bool> _selected(WidgetTester tester, QuickToolHarness h, Key key) async {
  await h.reveal(tester, find.byKey(key));
  return tester.widget<DovoChoiceChip>(find.byKey(key)).selected;
}

ImageOutput _savedOutput(QuickToolHarness h) => h.fake.saved.last.$1.output!;

void main() {
  group('Convert photo', () {
    testWidgets('a HEIC starts as JPEG, a JPEG as PNG; the line under the preview says what it is', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('IMG_4210.HEIC', format: 'heif', width: 4032, height: 3024, bytes: 2400000)]);
      expect(await _selected(tester, h, QuickToolKeys.formatChip(QuickOutputFormat.jpeg)), isTrue);
      expect(find.byKey(QuickToolKeys.quality), findsOneWidget, reason: 'JPEG has a quality');
      final source = tester.widget<Text>(find.byKey(ConvertPhotoKeys.source)).data!;
      expect(source, startsWith('HEIC · 4032 × 3024 · '));
      expect(find.text('Convert photo'), findsWidgets);

      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')]);
      expect(await _selected(tester, h, QuickToolKeys.formatChip(QuickOutputFormat.png)), isTrue);
      expect(find.byKey(QuickToolKeys.quality), findsNothing, reason: 'PNG is lossless');
      expect(tester.takeException(), isNull);
    });

    testWidgets('HEIC is offered only where the system writes it', (tester) async {
      final h = QuickToolHarness(engine: FakeImageEngine(features: ImageFeatures.none));
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')]);
      expect(find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.heic)), findsNothing);
      for (final f in [QuickOutputFormat.jpeg, QuickOutputFormat.png, QuickOutputFormat.gif, QuickOutputFormat.tiff, QuickOutputFormat.bmp]) {
        expect(find.byKey(QuickToolKeys.formatChip(f)), findsOneWidget, reason: f.name);
      }
    });

    testWidgets('converts a photo into Dovo next to it, then Done closes the tool', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg', folder: 'trip', bytes: 4000)]);
      expect(await _selected(tester, h, QuickToolKeys.target(QuickSaveTarget.dovo)), isTrue, reason: 'Dovo is the first target');
      await h.run(tester);

      final output = _savedOutput(h);
      expect((output.format, output.keep), (ImageFileFormat.png, ImageMetadataKeep.noLocation));
      expect(h.fake.saved.last.$2, endsWith('beach.png'));
      final (item, bytes) = h.librarySaves.single;
      expect((item.name, item.folder?.value, item.mime, bytes), ('beach.png', 'fd_trip', 'image/png', 1000));
      expect(h.fake.openSources, 0, reason: 'nothing stays open after a run');

      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.text('In Dovo, next to the original.'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(QuickResultKeys.totals)).data, quickSizeChange(4000, 1000));
      expect(find.byKey(QuickResultKeys.open), findsOneWidget);
      await h.tap(tester, find.byKey(QuickResultKeys.done));
      expect(h.screenOpen, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Open shows the saved photos', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')]);
      await h.run(tester);
      await h.tap(tester, find.byKey(QuickResultKeys.open));
      expect([for (final e in h.opened.single) e.displayName], ['beach.png']);
      expect(h.screenOpen, isTrue, reason: 'Open leaves the tool under the viewer');
    });

    testWidgets('converts several photos to Photos, one at a time, and says how many', (tester) async {
      final h = QuickToolHarness()..savedBytes = 500;
      final photos = [h.photo('a.heic', format: 'heif'), h.photo('b.heic', format: 'heif'), h.photo('c.png', format: 'png')];
      await h.pump(tester, convertPhotoTool, photos);
      expect(find.text('3 photos'), findsOneWidget);
      expect(find.text('Convert 3 photos'), findsOneWidget);
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['a.jpg', 'b.jpg', 'c.jpg']);
      expect(h.fileOut.saves.single.$2, SaveOutTarget.photos);
      expect(h.fake.calls.where((c) => c == 'save'), hasLength(3));
      expect(find.text('Saved 3 photos'), findsOneWidget);
      expect(find.text('In your photo library.'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(QuickResultKeys.totals)).data, quickSizeChange(12000, 1500));
      expect(find.byKey(QuickResultKeys.open), findsNothing, reason: 'nothing new in Dovo to open');
    });

    testWidgets('the same format again is a "converted" copy; None removes every detail', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')]);
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.jpeg)));
      await h.tap(tester, find.byKey(QuickToolKeys.detailsChip(QuickDetails.none)));
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['beach converted.jpg']);
      expect(h.fileOut.saves.single.$2, SaveOutTarget.files);
      expect(_savedOutput(h).keep, ImageMetadataKeep.colourOnly);
    });

    testWidgets('an animated GIF stays animated as GIF; the preview shows one frame', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('loop.gif', format: 'gif', animated: true)]);
      expect(tester.widget<Text>(find.byKey(ConvertPhotoKeys.source)).data, endsWith('12 frames'));
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.gif)));
      await h.run(tester);
      expect(_savedOutput(h).frames, ImageFrames.animation);
      expect(h.librarySaves.single.$1.name, 'loop converted.gif');
    });

    testWidgets('a photo that fails is listed with its reason; the others are saved', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.tooLarge, 'too large');
      await h.pump(tester, convertPhotoTool, [h.photo('huge.jpg'), h.photo('small.jpg')]);
      await h.run(tester);
      expect(find.text('Saved 1 photo'), findsOneWidget);
      expect(find.byKey(QuickResultKeys.failures), findsOneWidget);
      expect(find.text('huge.jpg'), findsOneWidget);
      expect(find.text('The photo is too large.'), findsOneWidget);
    });

    testWidgets('a refused Photos access says how to allow it', (tester) async {
      final h = QuickToolHarness();
      h.fileOut.failNext = const FileOutException(FileOutError.denied);
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')]);
      await h.saveTo(tester, QuickSaveTarget.photos);
      await h.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(find.textContaining('Allow it in Settings'), findsOneWidget);
      await h.tap(tester, find.byKey(QuickResultKeys.done));
      expect(h.screenOpen, isFalse);
    });

    testWidgets('Remove down to one photo, Add brings more', (tester) async {
      final h = QuickToolHarness();
      final c = h.photo('c.jpg');
      await h.pump(tester, convertPhotoTool, [h.photo('a.jpg'), h.photo('b.jpg')]);
      await h.tap(tester, find.byKey(QuickToolKeys.photo(1)));
      await h.tap(tester, find.byKey(QuickToolKeys.remove));
      expect(find.text('1 photo'), findsOneWidget);
      expect(find.byKey(QuickToolKeys.remove), findsNothing, reason: 'a tool keeps at least one photo');
      h.nextPick = [c];
      await h.tap(tester, find.byKey(QuickToolKeys.add));
      expect(h.picks.single, ('Add photos', true));
      expect(find.text('2 photos'), findsOneWidget);
      await h.saveTo(tester, QuickSaveTarget.share);
      await h.run(tester);
      expect(h.fileOut.shares.single, ['a.png', 'c.png']);
      expect(find.text('Shared 2 photos'), findsOneWidget);
    });

    testWidgets('a run shows which photo it is on; Cancel stops it and keeps nothing', (tester) async {
      final h = QuickToolHarness()..holdSaves = Completer<void>();
      await h.pump(tester, convertPhotoTool, [h.photo('a.jpg'), h.photo('b.jpg')]);
      await tester.tap(find.byKey(QuickToolKeys.run));
      await tester.pump();
      await tester.pump();
      expect(find.text('Converting 1 of 2…'), findsOneWidget);
      expect(find.byKey(QuickToolKeys.progress), findsOneWidget);
      expect(find.byKey(QuickToolKeys.run), findsNothing);
      await tester.tap(find.byKey(QuickToolKeys.cancel));
      await tester.pump();
      expect(find.text('Cancelling…'), findsOneWidget);
      h.holdSaves!.complete();
      await h.settle(tester);
      expect(find.byKey(QuickToolKeys.run), findsOneWidget, reason: 'back to the options');
      expect(find.byKey(QuickResultKeys.done), findsNothing, reason: 'no result sheet after Cancel');
      expect(h.librarySaves, isEmpty);
      expect(h.fake.openSources, lessThanOrEqualTo(1), reason: 'only the preview keeps its photo open');
    });

    testWidgets('without the image engine the tool says so', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, convertPhotoTool, [h.photo('beach.jpg')], noEngine: true);
      expect(find.text('Not available here'), findsOneWidget);
      expect(find.byKey(QuickToolKeys.run), findsNothing);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, convertPhotoTool, [h.photo('Beach at dusk with a very long name.heic', format: 'heif'), h.photo('b.jpg')], surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        expect(tester.getSize(find.byKey(QuickToolKeys.run)).height, greaterThanOrEqualTo(44));
      });
    }
  });

  group('catalog', () {
    ProviderContainer container({required bool flag, ImageEngine? engine}) {
      PhotoFlags.debugToolsOverride = flag;
      addTearDown(PhotoFlags.debugReset);
      final c = ProviderContainer(overrides: [imageEngineProvider.overrideWithValue(engine)]);
      addTearDown(c.dispose);
      return c;
    }

    test('lists the built tools only with DOVO_PHOTO_TOOLS and the image engine', () {
      expect(container(flag: false, engine: FakeImageEngine()).read(quickToolsProvider), isEmpty);
      expect(container(flag: true).read(quickToolsProvider), isEmpty);
      // Every tool with its own screen, in hub order (the lanes add theirs); no PDF pages here, so
      // no tool that takes PDFs.
      final built = [
        for (final id in QuickToolId.values)
          if (quickToolOf(id) case final tool? when tool.builder != null && tool.accepts != QuickToolAccepts.pdfs) tool,
      ];
      expect(built, contains(convertPhotoTool));
      expect(container(flag: true, engine: FakeImageEngine()).read(quickToolsProvider), built);
    });

    test('every id has its place: PDF to photos under Document, the rest under Photo', () {
      for (final id in QuickToolId.values) {
        final tool = quickToolOf(id);
        if (tool != null) expect(tool.id, id, reason: id.name);
      }
      expect(QuickToolId.pdfToPhotos.section, QuickToolSection.document);
      expect([for (final id in QuickToolId.values) if (id.section == QuickToolSection.document) id], [QuickToolId.pdfToPhotos]);
    });

    testWidgets('the chooser offers the tools that take that many photos, then opens one', (tester) async {
      final h = QuickToolHarness();
      final photo = h.photo('beach.jpg');
      PhotoFlags.debugToolsOverride = true;
      addTearDown(PhotoFlags.debugReset);
      applySurface(tester, SurfaceMatrix.phone);
      await tester.pumpWidget(ProviderScope(
        overrides: [imageEngineProvider.overrideWithValue(h.engine), quickToolsPortProvider.overrideWithValue(h.port)],
        child: surfaceApp(
          SurfaceMatrix.phone,
          Builder(
            builder: (context) => DovoButton.primary(
              key: const ValueKey('open-chooser'),
              label: 'Tools',
              onPressed: () => showQuickToolChooser(context, const [convertPhotoTool], [photo]),
            ),
          ),
        ),
      ));
      await h.tap(tester, find.byKey(const ValueKey('open-chooser')));
      expect(find.text('For this photo'), findsNothing, reason: 'one photo: no line');
      await h.tap(tester, find.byKey(const ValueKey('quick-tool-choose-convert')));
      expect(h.screenOpen, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the chooser lists the app shell\'s Rotate photo and Photos to PDF for the photos they take, and runs them there',
        (tester) async {
      final h = QuickToolHarness();
      final one = h.photo('beach.jpg'), two = h.photo('dunes.jpg');
      final runs = <String>[];
      var inputs = [one];
      Future<void> pump(QuickToolsPort port) async {
        applySurface(tester, SurfaceMatrix.phone);
        await tester.pumpWidget(ProviderScope(
          overrides: [quickToolsPortProvider.overrideWithValue(port)],
          child: surfaceApp(
            SurfaceMatrix.phone,
            Builder(
              builder: (context) => DovoButton.primary(
                key: const ValueKey('open-chooser'),
                label: 'Tools',
                onPressed: () => showQuickToolChooser(context, const [convertPhotoTool], inputs),
              ),
            ),
          ),
        ));
      }

      final port = QuickToolsPort(
        shellTools: const [photosToPdfTool, rotatePhotoTool],
        runShellTool: (context, tool, inputs) async => runs.add('${tool.id.name}: ${[for (final i in inputs) i.name].join(', ')}'),
      );
      Finder row(QuickToolId id) => find.byKey(ValueKey('quick-tool-choose-${id.name}'));

      // Without a runner the app shell's tools aren't offered.
      await pump(const QuickToolsPort(shellTools: [photosToPdfTool, rotatePhotoTool]));
      expect(quickToolsFor(const [convertPhotoTool], 1, port: const QuickToolsPort(shellTools: [rotatePhotoTool])), [convertPhotoTool]);

      // One photo: both, in catalog order (Rotate photo before Photos to PDF), no line over them.
      await pump(port);
      await h.tap(tester, find.byKey(const ValueKey('open-chooser')));
      expect(find.text('For this photo'), findsNothing);
      expect(row(QuickToolId.rotate), findsOneWidget);
      expect(row(QuickToolId.photosToPdf), findsOneWidget);
      expect(tester.getRect(row(QuickToolId.convert)).top, lessThan(tester.getRect(row(QuickToolId.rotate)).top));
      expect(tester.getRect(row(QuickToolId.rotate)).top, lessThan(tester.getRect(row(QuickToolId.photosToPdf)).top));
      await h.tap(tester, row(QuickToolId.rotate));
      expect(runs, ['rotate: beach.jpg']);
      await h.tap(tester, find.byKey(const ValueKey('open-chooser')));
      await h.tap(tester, row(QuickToolId.photosToPdf));
      expect(runs.last, 'photosToPdf: beach.jpg');

      // Several: "For 2 photos"; Photos to PDF (one PDF of both), not Rotate photo (one photo only).
      inputs = [one, two];
      await pump(port);
      await h.tap(tester, find.byKey(const ValueKey('open-chooser')));
      expect(find.text('For 2 photos'), findsOneWidget);
      expect(row(QuickToolId.rotate), findsNothing);
      await h.tap(tester, row(QuickToolId.photosToPdf));
      expect(runs.last, 'photosToPdf: beach.jpg, dunes.jpg');
      expect(tester.takeException(), isNull);
    });
  });
}
