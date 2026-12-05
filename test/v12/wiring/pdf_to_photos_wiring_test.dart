// PDF to photos' wiring (lib/wiring/pdf_tools_wiring.dart, ENGINE_TODO §3D): the platform's PDF
// documents draw the tool's pages (rotated pages as shown), their failures read as the photo tools'
// reasons, and the tool and a PDF's file menu "Save pages as photos" are offered only where the
// PDF engine and the photo tools are.

// The root package reaches the file actions through dovo_features in its tests.
// ignore_for_file: depend_on_referenced_packages, implementation_imports


import 'package:dovo/wiring/pdf_tools_wiring.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_features/src/library/file_actions/file_actions.dart' show pdfToPhotosHandlerProvider;
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Two pages, the second turned a quarter; page 9 is damaged.
final class _Docs implements PdfDocuments {
  final List<int> closed = [];

  @override
  Future<PdfCapabilities> capabilities() async => const PdfCapabilities(platformView: true);

  @override
  Future<PdfProbe> probe(String path) async => const PdfProbe(canOpen: true, pageCount: 2);

  @override
  Future<PdfDocumentInfo> open(String path, {String? password}) async =>
      const PdfDocumentInfo(handle: 7, pageCount: 2, pageSizes: [PdfPageSize(612, 792), PdfPageSize(612, 792, 90)]);

  @override
  Future<PdfDocumentInfo?> unlock(int handle, String password) async => null;

  @override
  Future<List<PdfOutlineEntry>> outline(int handle) async => const [];

  @override
  Future<PdfPageImage> thumbnail(int handle, int pageIndex, {required int maxWidth, required int maxHeight}) async {
    if (pageIndex == 9) throw const PdfException(PdfErrorCode.damaged, 'fake');
    return PdfPageImage(png: Uint8List.fromList([1, 2, 3]), width: maxWidth, height: maxHeight);
  }

  @override
  Future<void> close(int handle) async => closed.add(handle);
}

final class _Tools implements PdfPageTools {
  PdfToolJob _never() => PdfToolJobHandle.failed('x', const PdfException(PdfErrorCode.notSupportedOnDevice, 'fake'));

  @override
  Future<Set<PdfTool>> supported() async => const {};

  @override
  PdfToolJob merge(List<PdfToolInput> inputs, {required String outPath}) => _never();

  @override
  PdfToolJob split(PdfToolInput input, List<PdfPageRange> ranges, {required List<String> outPaths}) => _never();

  @override
  PdfToolJob reorder(PdfToolInput input, List<int> order, {required String outPath}) => _never();

  @override
  PdfToolJob rotate(PdfToolInput input, List<int> pages, {int degrees = 90, required String outPath}) => _never();

  @override
  PdfToolJob deletePages(PdfToolInput input, List<int> pages, {required String outPath}) => _never();

  @override
  PdfToolJob organise(PdfToolInput input, List<PdfPagePlan> plan, {required String outPath}) => _never();
}

void main() {
  test("the platform's documents draw the pages; their failures read as the tools' reasons", () async {
    final docs = _Docs();
    final pages = PdfPagesOfDocuments(docs);
    final doc = await pages.open('/a.pdf');
    expect(doc.pageSizes, [(612.0, 792.0), (792.0, 612.0)], reason: 'as shown: the turned page is landscape');
    expect(doc.locked, isFalse);
    expect(await pages.render(doc.handle, 0, maxWidth: 10, maxHeight: 12), [1, 2, 3]);
    await expectLater(
      pages.render(doc.handle, 9, maxWidth: 10, maxHeight: 12),
      throwsA(isA<ImageEngineException>().having((e) => e.code, 'code', ImageErrorCode.invalid)),
    );
    await pages.close(doc.handle);
    expect(docs.closed, [7]);
  });

  test("offered, with the file menu's entry, only with the PDF engine and the photo tools", () {
    PhotoFlags.debugToolsOverride = true;
    addTearDown(PhotoFlags.debugReset);
    for (final (platform, offered) in [(TargetPlatform.iOS, true), (TargetPlatform.windows, false)]) {
      final container = ProviderContainer(overrides: [
        ...pdfToolsOverrides(platform: platform, engine: offered ? PdfToolsEngine(documents: _Docs(), tools: _Tools()) : null),
        imageEngineProvider.overrideWithValue(FakeImageEngine()),
      ]);
      addTearDown(container.dispose);
      expect(container.read(quickPdfPagesProvider) != null, offered, reason: '$platform');
      expect(container.read(quickToolsProvider).contains(pdfToPhotosTool), offered, reason: '$platform');
      expect(container.read(pdfToPhotosHandlerProvider) != null, offered, reason: '$platform file menu');
    }

    PhotoFlags.debugToolsOverride = false;
    final off = ProviderContainer(overrides: [
      ...pdfToolsOverrides(platform: TargetPlatform.iOS, engine: PdfToolsEngine(documents: _Docs(), tools: _Tools())),
      imageEngineProvider.overrideWithValue(FakeImageEngine()),
    ]);
    addTearDown(off.dispose);
    expect(off.read(pdfToPhotosHandlerProvider), isNull, reason: 'not without the photo tools');
  });
}
