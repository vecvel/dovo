// PDF to photos (ENGINE_TODO §3D) through the shared screen on the fake engine and fake PDF pages:
// every page or the pages tapped, at a resolution or a long edge, one file per page named in order,
// PNG or JPEG; the preview drawn small; a locked PDF; a page that fails; offered under Documents
// only where the app draws PDF pages; and the surface matrix with the owner's UI rules.

import 'dart:typed_data';

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

/// PDF pages that draw nothing: [pageCount] US Letter pages, the draws recorded.
final class _FakePages implements QuickPdfPages {
  _FakePages({this.pageCount = 3, this.locked = false});

  final int pageCount;
  final bool locked;

  /// Pages that fail to draw.
  final Set<int> failing = {};

  /// Every draw: page, width, height.
  final List<(int, int, int)> drawn = [];

  final Set<int> _open = {};
  int _next = 1;

  int get openDocuments => _open.length;

  @override
  Future<QuickPdfDocument> open(String path) async {
    final handle = _next++;
    _open.add(handle);
    return QuickPdfDocument(handle: handle, pageSizes: locked ? const [] : List.filled(pageCount, (612.0, 792.0)), locked: locked);
  }

  @override
  Future<Uint8List> render(int handle, int page, {required int maxWidth, required int maxHeight}) async {
    expect(_open, contains(handle));
    if (failing.contains(page)) throw StateError('damaged page');
    drawn.add((page, maxWidth, maxHeight));
    return Uint8List(16);
  }

  @override
  Future<void> close(int handle) async => _open.remove(handle);
}

/// The draws made for the run's files (full size, after the previews).
List<(int, int, int)> _runDraws(_FakePages pages, int count) => pages.drawn.sublist(pages.drawn.length - count);

ImageChain _saved(QuickToolHarness h) => h.fake.saved.lastWhere((s) => s.$2 != null).$1;

void main() {
  group('PDF to photos', () {
    testWidgets('every page at 150 dpi as a PNG, one file each, named in order, next to the PDF', (tester) async {
      final h = QuickToolHarness();
      final pages = _FakePages();
      await h.pump(tester, pdfToPhotosTool, [h.photo('report.pdf', format: 'pdf', folder: 'work')], overrides: [quickPdfPagesProvider.overrideWithValue(pages)]);
      expect(h.fake.calls, isNot(contains('open')), reason: 'the image engine never opens the PDF');
      expect(find.text('3 pages · 3 photos'), findsOneWidget);
      expect(find.text('1275 × 1650 pixels for page 1.'), findsOneWidget);
      expect(pages.drawn.last.$1, 0, reason: 'the preview: the first page');
      expect(pages.drawn.last.$2 * pages.drawn.last.$3, lessThanOrEqualTo(quickPreviewMaxPixels), reason: 'drawn small');
      await h.run(tester);

      expect(_runDraws(pages, 3), [(0, 1275, 1650), (1, 1275, 1650), (2, 1275, 1650)]);
      expect(_saved(h).output!.format, ImageFileFormat.png);
      expect([for (final (item, _) in h.librarySaves) item.name], ['report page 1.png', 'report page 2.png', 'report page 3.png']);
      expect(h.librarySaves.every((s) => s.$1.folder?.value == 'fd_work'), isTrue);
      expect(find.text('Saved 3 photos'), findsOneWidget);
      expect(pages.openDocuments, 0);
      expect(h.fake.openSources, 0);
    });

    testWidgets('pages tapped, at a long edge, as JPEG; the preview shows the page tapped', (tester) async {
      final h = QuickToolHarness();
      final pages = _FakePages(pageCount: 12);
      await h.pump(tester, pdfToPhotosTool, [h.photo('report.pdf', format: 'pdf')], overrides: [quickPdfPagesProvider.overrideWithValue(pages)]);
      await h.tap(tester, find.byKey(QuickToolKeys.formatChip(QuickOutputFormat.jpeg)));
      await h.tap(tester, find.byKey(PdfToPhotosKeys.sizing(PdfPageSizing.longEdge)));
      await h.tap(tester, find.byKey(PdfToPhotosKeys.longEdge(1080)));
      await h.tap(tester, find.byKey(PdfToPhotosKeys.pick(PdfPagePick.choose)));
      expect(find.text('12 pages · 1 photo'), findsOneWidget, reason: 'starts with the page shown');
      await h.tap(tester, find.byKey(PdfToPhotosKeys.page(1)));
      await h.tap(tester, find.byKey(PdfToPhotosKeys.page(3)));
      expect(pages.drawn.last.$1, 3, reason: 'the page tapped is previewed');
      await h.tap(tester, find.byKey(PdfToPhotosKeys.page(0)));
      expect(find.text('12 pages · 2 photos'), findsOneWidget);
      await h.run(tester);

      expect(_runDraws(pages, 2), [(1, 835, 1080), (3, 835, 1080)]);
      expect(_saved(h).output!.format, ImageFileFormat.jpeg);
      expect(_saved(h).ops.whereType<ImageShape>(), hasLength(1), reason: 'white behind clear parts in a JPEG');
      expect([for (final (item, _) in h.librarySaves) item.name], ['report page 02.jpg', 'report page 04.jpg']);
    });

    test('sizes and pages', () {
      const s = PdfToPhotosSettings();
      expect(s.pixelsOf(612, 792), (1275, 1650));
      expect(s.copyWith(dpi: 300).pixelsOf(2384, 3370), (5795, pdfPageMaxSide), reason: 'no larger than the system draws');
      expect(s.copyWith(sizing: PdfPageSizing.longEdge, longEdge: 2048).pixelsOf(842, 595), (2048, 1447));
      expect(s.pagesOf(3), [0, 1, 2]);
      final chosen = s.copyWith(pick: PdfPagePick.choose, chosen: {4, 1}, shown: 4);
      expect(chosen.pagesOf(10), [1, 4]);
      expect(chosen.pagesOf(3), [1], reason: 'within its own pages');
      expect(chosen.toggled(4).shown, 1, reason: 'the page left out is no longer shown');
      expect(chosen.toggled(1).toggled(4).chosen, {4}, reason: 'one page always stays');
      expect(s.copyWith(pick: PdfPagePick.choose).pagesOf(5), [0]);
      expect(pdfToPhotosOutputName('a.pdf', 8, 3), 'a page 009');
    });

    testWidgets('a locked PDF says so and saves nothing', (tester) async {
      final h = QuickToolHarness();
      final pages = _FakePages(locked: true);
      await h.pump(tester, pdfToPhotosTool, [h.photo('secret.pdf', format: 'pdf')], overrides: [quickPdfPagesProvider.overrideWithValue(pages)]);
      expect(find.byKey(PdfToPhotosKeys.locked), findsOneWidget);
      await h.run(tester);
      expect(find.text('Nothing was saved'), findsOneWidget);
      expect(h.librarySaves, isEmpty);
      expect(pages.openDocuments, 0);
    });

    testWidgets('a page that fails is listed; the others are saved', (tester) async {
      final h = QuickToolHarness();
      final pages = _FakePages()..failing.add(1);
      await h.pump(tester, pdfToPhotosTool, [h.photo('report.pdf', format: 'pdf')], overrides: [quickPdfPagesProvider.overrideWithValue(pages)]);
      await h.run(tester);
      expect(find.text('Saved 2 photos'), findsOneWidget);
      expect(find.text('report.pdf'), findsWidgets);
      expect(pages.openDocuments, 0);
    });

    test('offered under Documents only where the app draws PDF pages', () {
      PhotoFlags.debugToolsOverride = true;
      addTearDown(PhotoFlags.debugReset);
      ProviderContainer container(QuickPdfPages? pages) {
        final c = ProviderContainer(overrides: [imageEngineProvider.overrideWithValue(FakeImageEngine()), quickPdfPagesProvider.overrideWithValue(pages)]);
        addTearDown(c.dispose);
        return c;
      }

      expect(container(null).read(quickToolsProvider), isNot(contains(pdfToPhotosTool)));
      expect(container(_FakePages()).read(quickToolsProvider), contains(pdfToPhotosTool));
      expect(pdfToPhotosTool.id.section, QuickToolSection.document);
      expect(pdfToPhotosTool.accepts, QuickToolAccepts.pdfs);
    });

    for (final surface in [SurfaceMatrix.narrowest, ...SurfaceMatrix.pr.skip(1)]) {
      testWidgets('no overflow and the owner UI rules on ${surface.size} @${surface.textScale}x', (tester) async {
        final h = QuickToolHarness();
        await h.pump(tester, pdfToPhotosTool, [h.photo('A document with a long name for its pages.pdf', format: 'pdf')],
            surface: surface, overrides: [quickPdfPagesProvider.overrideWithValue(_FakePages(pageCount: 40))]);
        await h.tap(tester, find.byKey(PdfToPhotosKeys.pick(PdfPagePick.choose)));
        await h.tap(tester, find.byKey(PdfToPhotosKeys.page(12)));
        expect(tester.takeException(), isNull);
        expectOwnerUiRules(tester);
      });
    }
  });
}
