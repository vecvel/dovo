// The iOS-style photo viewer additions: Rotate (view only, per photo), swipe down to dismiss with
// spring-back, the slideshow (3 s, crossfade, wraps, tap to stop), Space to zoom, and the ⋯ menu's
// Copy to… / Save to Photos / Photo tools for Dovo photos. Photo tools lists Rotate photo (a new
// file, the EXIF orientation of a JPEG; the original untouched) and Photos to PDF, run by the
// Edit hub's flows.

// The root package reaches dovo_library(_native) through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dovo_documents/viewers.dart' show PdfMergeItem;
import 'package:dovo_features/edit_hub.dart' show EditHubActions, editHubActionsProvider, editHubQuickToolsPortProvider;
import 'package:dovo_features/src/library/file_actions/file_action_providers.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart' show ImageEngine;
import 'package:dovo_render/testing.dart' show FakeImageEngine;
import 'package:dovo_features/files_home.dart' show openPhotoViewer;
import 'package:dovo_photo/viewer.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_features/src/library/sources/system_photos_source.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import 'photo_viewer_fixtures.dart';

class _FakeFileOut implements FileOutPort {
  final List<(List<OutFile>, SaveOutTarget)> saves = [];

  @override
  FileOutCapabilities get capabilities => FileOutCapabilities.of(FileOutPlatform.iOS);

  @override
  Future<SaveOutOutcome> saveOut(List<OutFile> files, SaveOutTarget target, {OutAnchor? anchor}) async {
    saves.add((files, target));
    return SaveOutOutcome(cancelled: false, saved: files.length, failed: 0);
  }

  @override
  Future<ShareOutcome> share(List<OutFile> files, {String? subject, OutAnchor? anchor}) async =>
      const ShareOutcome(completed: true);

  @override
  Future<bool> openIn(OutFile file, {OutAnchor? anchor}) async => true;
}

Widget _launcher(List<PhotoGridItem> photos) => Builder(
      builder: (context) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < photos.length; i++)
            GestureDetector(
              key: ValueKey('open-$i'),
              onTap: () => openPhotoViewer(context, photos, i, onEditPhoto: (_) {}),
              child: SizedBox(width: 60, height: 30, child: Text('open $i')),
            ),
        ]),
      ),
    );

Widget _app(LibraryTestEnv env, Widget home,
        {LibraryStore? store, FileOutPort? fileOut, ImageEngine? engine, List<Override> extra = const []}) =>
    libraryTestApp(
      env,
      home,
      overrides: [
        if (store != null) libraryStoreProvider.overrideWithValue(store),
        if (engine != null) imageEngineProvider.overrideWithValue(engine),
        systemPhotoLibraryProvider.overrideWithValue(null),
        photoViewerHooksProvider.overrideWithValue(PhotoViewerHooks.none),
        if (fileOut != null) fileOutPortProvider.overrideWithValue(fileOut),
        ...extra,
      ],
    );

/// The app shell's photo tools: the Edit hub's port (Rotate photo runs on the import queue) and a
/// Photos to PDF that records the photos it gets.
List<Override> _shellTools(List<List<String>> pdfs) => [
      quickToolsPortProvider.overrideWith((ref) => ref.watch(editHubQuickToolsPortProvider)),
      mergeIntoPdfHandlerProvider.overrideWithValue((context, items) async {}),
      editHubActionsProvider.overrideWithValue(EditHubActions(
        photosToPdf: (context, List<PdfMergeItem> photos) async => pdfs.add([for (final p in photos) p.displayName]),
      )),
    ];

PhotoViewerScreenState _viewer(WidgetTester tester) => tester.state<PhotoViewerScreenState>(find.byType(PhotoViewerScreen));

String _position(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('photo-viewer-position'))).data!;

int _turnsOnScreen(WidgetTester tester) =>
    tester.widget<RotatedBox>(find.descendant(of: find.byType(PhotoZoomView).hitTestable().first, matching: find.byKey(const ValueKey('photo-viewer-rotation')))).quarterTurns;

Future<void> _open(WidgetTester tester, int i) async {
  await tester.tap(find.byKey(ValueKey('open-$i')));
  await tester.pumpAndSettle();
}

Future<void> _drain(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 3));
  await tester.pumpAndSettle();
}

/// A JPEG with a JFIF header and no Exif (SOI, APP0, a fake scan, EOI).
Uint8List _plainJpeg() => Uint8List.fromList([
      0xFF, 0xD8, //
      0xFF, 0xE0, 0, 16, ...'JFIF'.codeUnits, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0,
      0xFF, 0xDA, 0, 2, 1, 2, 3, 4,
      0xFF, 0xD9,
    ]);

/// A TIFF block whose IFD0 holds Orientation = [orientation] in [endian].
Uint8List _orientationTiff(int orientation, Endian endian) {
  final b = ByteData(26);
  if (endian == Endian.little) {
    b.setUint8(0, 0x49);
    b.setUint8(1, 0x49);
  } else {
    b.setUint8(0, 0x4D);
    b.setUint8(1, 0x4D);
  }
  b.setUint16(2, 42, endian);
  b.setUint32(4, 8, endian);
  b.setUint16(8, 1, endian);
  b.setUint16(10, 0x0112, endian);
  b.setUint16(12, 3, endian);
  b.setUint32(14, 1, endian);
  b.setUint16(18, orientation, endian);
  b.setUint32(22, 0, endian);
  return b.buffer.asUint8List();
}

Future<List<PhotoGridItem>> _seed(WidgetTester tester, ViewerLib lib) async {
  await lib.addPhoto(tester, 'one.jpg', DateTime(2026, 10, 3, 9), bytes: _plainJpeg());
  await lib.addPhoto(tester, 'two.jpg', DateTime(2026, 10, 2, 9), bytes: buildExifJpeg(_orientationTiff(1, Endian.little)));
  await lib.addPhoto(tester, 'three.jpg', DateTime(2026, 10, 1, 9));
  return dovoItems(lib.store);
}

void main() {
  group('rotated copies', () {
    test('quarter turns compose with every EXIF orientation, mirrored ones included', () {
      expect([for (var o = 1; o <= 8; o++) rotateExifOrientation(o, 1)], [6, 7, 8, 5, 2, 3, 4, 1]);
      for (var o = 1; o <= 8; o++) {
        expect(rotateExifOrientation(o, 4), o);
        expect(rotateExifOrientation(rotateExifOrientation(o, 1), 3), o);
      }
      expect(rotateExifOrientation(0, 1), 6, reason: 'an invalid value counts as upright');
    });

    test('a JPEG keeps its bytes and only its Orientation changes, in either byte order', () {
      for (final endian in [Endian.big, Endian.little]) {
        final jpeg = buildExifJpeg(_orientationTiff(3, endian));
        expect(jpegOrientation(jpeg), 3);
        final out = jpegWithOrientation(jpeg, 8)!;
        expect(out.length, jpeg.length);
        expect(jpegOrientation(out), 8);
        var diff = 0;
        for (var i = 0; i < out.length; i++) {
          if (out[i] != jpeg[i]) diff++;
        }
        expect(diff, 1, reason: 'one byte of the SHORT changes');
        expect(jpegOrientation(jpeg), 3, reason: 'the source bytes are untouched');
      }
    });

    test('a JPEG without Exif gains a minimal segment after JFIF; other files need a re-encode', () {
      final plain = _plainJpeg();
      expect(jpegOrientation(plain), 1);
      final out = jpegWithOrientation(plain, 6)!;
      expect(out.length, plain.length + 36);
      expect(jpegOrientation(out), 6);
      expect(out.sublist(0, 20), plain.sublist(0, 20), reason: 'SOI and JFIF stay first');
      // Exif without the tag, and non-JPEG data, can't be patched.
      expect(jpegWithOrientation(buildExifJpeg(buildExifTiff()), 6), isNull);
      expect(jpegWithOrientation(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]), 6), isNull);
    });

    testWidgets('a non-JPEG photo is turned on a canvas and saved as PNG with its sides swapped', (tester) async {
      final dir = Directory.systemTemp.createTempSync('rot_png_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final copy = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 40, 20), Paint()..color = const Color(0xFFB20710));
        final image = await recorder.endRecording().toImage(40, 20);
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
        final file = File('${dir.path}/wide.png')..writeAsBytesSync(png);
        final entry = resolvePhotoViewerEntry(desktopPhoto(file.path, name: 'wide.png'));
        final out = await buildRotatedCopy(entry, 1);
        final codec = await ui.instantiateImageCodec(out!.bytes);
        final frame = await codec.getNextFrame();
        return (copy: out, w: frame.image.width, h: frame.image.height);
      });
      expect(copy!.copy.name, 'wide rotated.png');
      expect(copy.copy.mime, 'image/png');
      expect((copy.w, copy.h), (20, 40));
    });

    test('copy names', () {
      expect(rotatedCopyName('beach.jpg', png: false), 'beach rotated.jpg');
      expect(rotatedCopyName('IMG_0001.HEIC', png: true), 'IMG_0001 rotated.png');
      expect(rotatedCopyName('', png: true), 'Photo rotated.png');
    });
  });

  testWidgets('Rotate turns the photo a quarter per tap on screen, per photo; the file never changes', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    final path = photos[0].thumbSource;
    final before = File(path).readAsBytesSync();
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 0);
    expect(_turnsOnScreen(tester), 0);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-rotate')));
    await tester.pumpAndSettle();
    expect(_turnsOnScreen(tester), 1);
    expect(_viewer(tester).quarterTurnsOf(photos[0].id), 1);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-rotate')));
    await tester.pumpAndSettle();
    expect(_turnsOnScreen(tester), 2);
    // The next photo starts upright; coming back keeps the turn.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(_turnsOnScreen(tester), 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(_turnsOnScreen(tester), 2);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byKey(const ValueKey('photo-viewer-rotate')));
      await tester.pumpAndSettle();
    }
    expect(_turnsOnScreen(tester), 0);
    expect(File(path).readAsBytesSync(), before);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('the ⋯ menu holds only the photo\'s own items; Photo tools lists Rotate photo and Photos to PDF', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    final pdfs = <List<String>>[];
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store, extra: _shellTools(pdfs)));
    await _open(tester, 0);
    // Turned on screen: the old "Save rotated copy" offer would show now.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-rotate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('photo-viewer-more')));
    await tester.pumpAndSettle();
    expect(find.text('Make PDF'), findsNothing);
    expect(find.text('Save rotated copy'), findsNothing);
    await tester.tap(find.text('Photo tools'));
    await tester.pumpAndSettle();
    expect(find.text('For this photo'), findsNothing, reason: 'one photo: no line');
    final rotate = find.byKey(const ValueKey('quick-tool-choose-rotate'));
    final pdf = find.byKey(const ValueKey('quick-tool-choose-photosToPdf'));
    expect(rotate, findsOneWidget);
    expect(pdf, findsOneWidget);
    expect(tester.getRect(rotate).top, lessThan(tester.getRect(pdf).top), reason: 'catalog order');

    await tester.tap(pdf);
    await tester.pumpAndSettle();
    expect(pdfs, [
      ['one.jpg'],
    ], reason: 'Photos to PDF ran on the photo on screen');

    await _drain(tester);
    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Photo tools is in the ⋯ menu of a Dovo photo while a tool is built, and opens the chosen tool on it', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    PhotoFlags.debugToolsOverride = true;
    addTearDown(PhotoFlags.debugReset);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store, engine: FakeImageEngine()));
    await _open(tester, 0);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Photo tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-tool-choose-convert')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Convert photo'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Photo tools › Rotate photo adds a new file next to the original with the turn in its EXIF', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    final original = File(photos[0].thumbSource).readAsBytesSync();
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store, extra: _shellTools([])));
    await _open(tester, 0);

    await tester.tap(find.byKey(const ValueKey('photo-viewer-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Photo tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-tool-choose-rotate')));
    await tester.pumpAndSettle();
    // The Edit hub's flow: which way, then the copy.
    await tester.tap(find.byKey(const ValueKey('edit-hub-rotate-1')));
    await tester.pump();
    FileEntry? copy;
    for (var i = 0; i < 60 && copy == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      copy = lib.store.reader
          .entriesPage(const EntryQuery(kinds: {FileKind.photo}, sort: EntrySortKey.modifiedAt), limit: 50)
          .where((e) => e.displayName == 'one rotated.jpg')
          .firstOrNull;
    }
    expect(copy, isNotNull);
    expect(copy!.folderId, photos[0].folderId);
    final bytes = File(lib.store.paths.entryFile(copy.id, copy.displayName)).readAsBytesSync();
    expect(jpegOrientation(bytes), 6);
    expect(File(photos[0].thumbSource).readAsBytesSync(), original, reason: 'the original never changes');
    for (var i = 0; i < 40 && find.text('Saved a rotated copy').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    expect(find.text('Saved a rotated copy'), findsOneWidget);
    await _drain(tester);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('swiping down shrinks the photo; a short swipe springs back, a longer one closes', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 1);
    final centre = tester.getCenter(find.byKey(const ValueKey('photo-viewer-pages')));

    final short = await tester.startGesture(centre);
    for (var i = 0; i < 6; i++) {
      await short.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(_viewer(tester).dismissOffset.dy, greaterThan(30));
    expect(_viewer(tester).chromeVisible, isFalse);
    final transform = tester.widget<Transform>(find.byKey(const ValueKey('photo-viewer-dismiss-transform')));
    expect(transform.transform.storage[0], lessThan(1), reason: 'the photo shrinks as it is pulled down');
    await short.up();
    await tester.pumpAndSettle();
    expect(_viewer(tester).dismissOffset, Offset.zero);
    expect(_viewer(tester).chromeVisible, isTrue);
    expect(_position(tester), '2 of 3');

    // Zoomed, a vertical drag pans instead of dismissing.
    tester.state<PhotoZoomViewState>(find.byType(PhotoZoomView).hitTestable().first).toggleZoom();
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const ValueKey('photo-viewer-pages')), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoViewerScreen), findsOneWidget);
    tester.state<PhotoZoomViewState>(find.byType(PhotoZoomView).hitTestable().first).toggleZoom();
    await tester.pumpAndSettle();

    final long = await tester.startGesture(centre);
    for (var i = 0; i < 10; i++) {
      await long.moveBy(const Offset(0, 20));
      await tester.pump(const Duration(milliseconds: 40));
    }
    await long.up();
    await tester.pumpAndSettle();
    expect(find.byType(PhotoViewerScreen), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('the slideshow shows each photo for 3 s, wraps around and stops on a tap', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 1);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-slideshow')));
    await tester.pump();
    expect(_viewer(tester).slideshowPlaying, isTrue);
    expect(_viewer(tester).chromeVisible, isFalse);
    expect(find.byKey(const ValueKey('photo-viewer-slideshow-view')), findsOneWidget);
    expect(find.byKey(ValueKey('photo-viewer-slide-${photos[1].id.value}')), findsOneWidget);

    await tester.pump(photoViewerSlideshowInterval);
    expect(_viewer(tester).index, 2);
    // Mid-crossfade both photos are on screen.
    await tester.pump(photoViewerSlideshowFade ~/ 2);
    expect(find.byKey(ValueKey('photo-viewer-slide-${photos[1].id.value}')), findsOneWidget);
    expect(find.byKey(ValueKey('photo-viewer-slide-${photos[2].id.value}')), findsOneWidget);
    await tester.pump(photoViewerSlideshowInterval - photoViewerSlideshowFade ~/ 2);
    expect(_viewer(tester).index, 0, reason: 'wraps after the last photo');

    await tester.tap(find.byKey(const ValueKey('photo-viewer-slideshow-view')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).slideshowPlaying, isFalse);
    expect(_viewer(tester).chromeVisible, isTrue);
    expect(_position(tester), '1 of 3');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(_position(tester), '2 of 3', reason: 'the pages follow where the slideshow stopped');

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Space zooms the photo in and back out', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(_viewer(tester).swipeLocked, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(_viewer(tester).swipeLocked, isFalse);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('the ⋯ menu offers Copy to… and Save to Photos for Dovo photos', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    final photos = await _seed(tester, lib);
    final fileOut = _FakeFileOut();
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store, fileOut: fileOut));
    await _open(tester, 0);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-more')));
    await tester.pumpAndSettle();
    expect(find.text('Copy to…'), findsOneWidget);
    expect(find.text('Save to Photos'), findsOneWidget);
    await tester.tap(find.text('Save to Photos'));
    await tester.pumpAndSettle();
    expect(fileOut.saves, hasLength(1));
    expect(fileOut.saves.single.$2, SaveOutTarget.photos);
    expect(fileOut.saves.single.$1.single.displayName, 'one.jpg');
    await _drain(tester);

    // Copy to… opens the folder picker.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-more')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy to…'));
    await tester.pumpAndSettle();
    expect(find.text('Copy to'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('a photo outside the library has no ⋯ menu and a lone photo no slideshow', (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final env = await LibraryTestEnv.create();
    final photo = desktopPhoto('/nowhere/beach.jpg');
    expect(resolvePhotoViewerEntry(photo).filePath, '/nowhere/beach.jpg');
    await tester.pumpWidget(_app(env, _launcher([photo])));
    await _open(tester, 0);
    expect(find.byKey(const ValueKey('photo-viewer-more')), findsNothing);
    expect(find.byKey(const ValueKey('photo-viewer-slideshow')), findsNothing);
    expect(find.byKey(const ValueKey('photo-viewer-rotate')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await env.dispose();
  });
}
