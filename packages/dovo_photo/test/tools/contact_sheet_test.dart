// Contact sheet (ENGINE_TODO §3D) through the shared screen on the fake engine: a sheet of fitted
// thumbnails with captions, more sheets when the photos don't fit, the options changing the chain,
// the preview showing the sheet of the photo on screen, no captions without the system's text, an
// unreadable photo left out, a failing sheet, and the surface matrix with the owner's UI rules.

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';
import 'tool_test_steps.dart';

List<QuickToolInput> _photos(QuickToolHarness h, int n) => [for (var i = 1; i <= n; i++) h.photo('IMG_${1000 + i}.jpg', width: 4000, height: 3000)];

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

List<String> _captions(ImageChain chain) => [for (final t in chain.ops.whereType<ImageText>()) t.text];

void main() {
  group('Contact sheet', () {
    testWidgets('ten photos on one A4 sheet, fitted in cells, named underneath', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, contactSheetTool, _photos(h, 10));
      expect(find.text('Make contact sheet'), findsOneWidget);
      expect(find.text('1 sheet, up to 20 photos'), findsOneWidget);
      await h.run(tester);
      final chain = _saved(h);
      expect(canvasOf(chain), (2480, 3508));
      final layers = chain.ops.whereType<ImageLayer>().toList();
      expect(layers, hasLength(10));
      // A 4:3 photo fitted in a square cell: as wide as the cell, not cropped.
      expect(layers.first.ops.whereType<ImageCrop>(), isEmpty);
      expect(_captions(chain), [for (var i = 1; i <= 10; i++) 'IMG_${1000 + i}.jpg']);
      expect(h.librarySaves.single.$1.name, 'Contact sheet.jpg');
      expect(find.text('Saved 1 photo'), findsOneWidget);
    });

    testWidgets('photos that don’t fit go on more sheets; columns and the page change them', (tester) async {
      final h = QuickToolHarness();
      final photos = _photos(h, 25);
      await h.pump(tester, contactSheetTool, photos);
      expect(find.text('2 sheets, up to 20 photos each'), findsOneWidget);
      await h.tap(tester, find.byKey(ContactSheetKeys.page(ContactPage.a4Landscape)));
      expect(find.text('4 sheets, up to 8 photos each'), findsOneWidget, reason: 'a landscape page holds two rows of four');
      await h.saveTo(tester, QuickSaveTarget.files);
      await h.run(tester);
      expect(h.fileOut.saves.single.$1, ['Contact sheet 1.jpg', 'Contact sheet 2.jpg', 'Contact sheet 3.jpg', 'Contact sheet 4.jpg']);
      final sheets = [for (final s in h.fake.saved.where((s) => s.$2 != null)) s.$1];
      expect({for (final s in sheets) canvasOf(s)}, {(3508, 2480)});
      expect([for (final s in sheets) s.ops.whereType<ImageLayer>().length], [8, 8, 8, 1]);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      await h.pump(tester, contactSheetTool, photos);
      await slideTo(tester, h, ContactSheetKeys.columns, 1);
      final eight = contactGrid(const ContactSheetSettings(columns: 8), captions: true).cells.length;
      expect(eight, greaterThan(25));
      expect(find.text('1 sheet, up to $eight photos'), findsOneWidget, reason: 'eight columns hold them all');
      await slideTo(tester, h, ContactSheetKeys.spacing, 1);
      await h.run(tester);
      final wide = _saved(h).ops.whereType<ImageLayer>().toList();
      expect(wide, hasLength(25));
      expect({for (final l in wide) l.y}.length, 4, reason: 'eight across: four rows');
    });

    testWidgets('captions: the date taken, both on two lines, or none', (tester) async {
      final h = QuickToolHarness();
      final photos = _photos(h, 2);
      h.fake.infos[photos.first.path] = const ImageFileInfo(format: 'jpeg', width: 4000, height: 3000, taken: '2026:12:05 10:11:12');
      await h.pump(tester, contactSheetTool, photos);
      await h.tap(tester, find.byKey(ContactSheetKeys.caption(ContactCaption.both)));
      await h.run(tester);
      expect(_captions(_saved(h)).first, 'IMG_1001.jpg\n5 Dec 2026');
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      await h.pump(tester, contactSheetTool, photos);
      await h.tap(tester, find.byKey(ContactSheetKeys.caption(ContactCaption.none)));
      await h.run(tester);
      expect(_captions(_saved(h)), isEmpty);
    });

    testWidgets('without the system’s text there are no captions to choose', (tester) async {
      final h = QuickToolHarness(engine: FakeImageEngine(features: ImageFeatures.none));
      await h.pump(tester, contactSheetTool, _photos(h, 3));
      expect(find.byKey(ContactSheetKeys.caption(ContactCaption.name)), findsNothing);
      await h.run(tester);
      expect(_captions(_saved(h)), isEmpty);
    });

    testWidgets('the preview shows the sheet of the photo on screen, from screen-size copies', (tester) async {
      final h = QuickToolHarness();
      await h.pump(tester, contactSheetTool, _photos(h, 22));
      List<ImageLayer> shown() => h.fake.saved.lastWhere((s) => s.$2 == null).$1.ops.whereType<ImageLayer>().toList();
      expect(shown(), hasLength(20));
      final last = find.byKey(QuickToolKeys.photo(21));
      await tester.scrollUntilVisible(last, 200, scrollable: find.descendant(of: find.byKey(QuickToolKeys.photos), matching: find.byType(Scrollable)));
      await h.tap(tester, last);
      expect(shown(), hasLength(2), reason: 'the second sheet');
      expect(h.fake.calls.where((c) => c == 'openBytes').length, greaterThanOrEqualTo(22));
    });

    testWidgets('an unreadable photo is left out; a failing sheet is listed', (tester) async {
      final h = QuickToolHarness();
      h.fake.failNext['open'] = const ImageEngineException(ImageErrorCode.invalid, 'damaged');
      await h.pump(tester, contactSheetTool, _photos(h, 3));
      await h.run(tester);
      expect(_captions(_saved(h)), ['IMG_1002.jpg', 'IMG_1003.jpg']);
      await h.tap(tester, find.byKey(QuickResultKeys.done));

      final f = QuickToolHarness();
      f.fake.failNext['save'] = const ImageEngineException(ImageErrorCode.io, 'disk');
      await f.pump(tester, contactSheetTool, _photos(f, 2));
      await f.run(tester);
      expect(find.text('IMG_1001.jpg, IMG_1002.jpg'), findsOneWidget);
      expect(find.text('The file couldn’t be read or written.'), findsOneWidget);
    });

    test('short names keep their extension; dates as people write them', () {
      expect(contactShortName('Beach at dusk with friends.jpeg', 16), 'Beach a…nds.jpeg');
      expect(contactShortName('Parrots compressed (2).jpg', 20), 'Parrots comp…(2).jpg');
      expect(contactShortName('Beach at dusk with friends.jpeg', 16).length, 16);
      expect(contactShortName('a.jpg', 16), 'a.jpg');
      expect(contactDate('2026:01:09 08:00:00', null), '9 Jan 2026');
      expect(contactDate('0000:00:00 00:00:00', DateTime(2025, 3, 4)), '4 Mar 2025');
      expect(contactDate(null, null), isNull);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, contactSheetTool, _photos(h, 6), surface: surface);
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
        expect(find.byKey(QuickToolKeys.run), findsOneWidget);
      });
    }
  });

  test('pages are 300 dpi', () {
    expect((ContactPage.a4.width, ContactPage.a4.height), (2480, 3508));
    expect(contactGrid(const ContactSheetSettings(), captions: true).rows, 5);
  });
}
