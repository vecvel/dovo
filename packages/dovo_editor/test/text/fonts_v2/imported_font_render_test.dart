// OWNER: AIS-25
//
// An imported font renders (AI_STUDIO_PLAN AIS-25, D-61), with the real `ui.loadFontFromList`:
//
// * the fixture font (Bebas Neue, OFL, from dovo_editor_core's AIS-23 fixtures) imported
//   through the library controller draws a caption in the preview overlay and in the export sprite
//   alike (within 1 px), and the golden shows both;
// * while the font is missing (not in the library) the caption falls back to Figtree: the catalog
//   resolves the id to Figtree and the glyphs are Figtree's;
// * re-linking (importing the same file again after a delete) restores the exact rendering.
//
// Regenerate (after reviewing the change) with:
//   flutter test --update-goldens test/text/fonts_v2/imported_font_render_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/preview/text_overlay_painter.dart';
import 'package:dovo_editor/src/editor/text/font_catalog.dart';
import 'package:dovo_editor/src/editor/text/font_library_controller.dart';
import 'package:dovo_editor/src/editor/text/font_loader.dart';
import 'package:dovo_editor_core/eval.dart' show cueLayoutSpecOf;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show SetSubtitlePosition, SetSubtitleStyle;
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart';
import 'package:path/path.dart' as p;

import '../../preview/rich_overlay/rich_overlay_support.dart'
    show cueOf, cueProject, expectWithin1px, exportLikeCueRgba, imageOfRgba, inkBounds, overlayImage, rgbaOf, us;
import 'fonts_v2_support.dart';

class _TolerantComparator extends LocalFileComparator {
  _TolerantComparator(super.testFile, {required this.tolerance});

  final double tolerance;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final result = await GoldenFileComparator.compareLists(imageBytes, await getGoldenBytes(golden));
    if (result.passed || result.diffPercent <= tolerance) {
      result.dispose();
      return true;
    }
    final error = await generateFailureOutput(result, golden, basedir);
    result.dispose();
    throw FlutterError(error);
  }
}

const String sample = 'BIG NEWS 2026';

bool _figtree = false;

/// Registers content Figtree (Regular, Bold) under the family the catalog resolves `figtree` to.
Future<void> loadContentFigtree() async {
  if (_figtree) return;
  final family = FontCatalog.instance.byId('figtree')!.packagedFamily;
  for (final f in ['Figtree-Regular.ttf', 'Figtree-Bold.ttf']) {
    final file = File(p.join('..', 'dovo_render', 'fonts', 'figtree', f));
    expect(file.existsSync(), isTrue, reason: f);
    await ui.loadFontFromList(file.readAsBytesSync(), fontFamily: family);
  }
  _figtree = true;
}

/// A caption project whose lane uses [fontId].
(EditProject, ItemId) project(String fontId) {
  final (pr, ids) = cueProject(sample, extra: (ids) => [
        SetSubtitleStyle(ids.track, const SubtitleStyle().copyWith(fontFamily: fontId, fontSizePt: 72)),
        // Custom Y places the block by its centre in both paths (bottom anchoring: see AIS-16).
        SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.6)),
      ]);
  return (pr, ids.cue);
}

/// Glyph advances of the caption laid out by [catalog]'s engine.
List<double> advances(FontCatalog catalog, EditProject pr, ItemId cue) {
  final (c, data) = cueOf(pr, cue);
  final layout = catalog.textLayoutEngine().layoutSpec(cueLayoutSpecOf(c, data, pr.settings.canvas));
  return [for (final g in layout.glyphs) g.bounds?.width ?? 0];
}

/// The preview overlay's and the export path's RGBA of the caption with [catalog].
Future<(Uint8List, Uint8List)> render(FontCatalog catalog, EditProject pr, ItemId cue) async {
  final image = await overlayImage(TextOverlayScene(catalog.textLayoutEngine()), pr, 1 * us);
  final overlay = await rgbaOf(image);
  image.dispose();
  final exported = await exportLikeCueRgba(TextSpriteRasterizer(engine: catalog.textLayoutEngine()), pr, cue, 1 * us);
  return (overlay, exported);
}

/// The two renders stacked (preview above, export below), cropped around the ink, on a dark fill.
Future<ui.Image> goldenImage(Uint8List overlay, Uint8List exported, int w, int h) async {
  final ink = inkBounds(overlay, w, h)!.inflate(24).intersect(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()));
  final a = await imageOfRgba(overlay, w, h);
  final b = await imageOfRgba(exported, w, h);
  final rec = ui.PictureRecorder();
  final canvas = ui.Canvas(rec)..drawRect(ui.Rect.fromLTWH(0, 0, ink.width, ink.height * 2), ui.Paint()..color = const ui.Color(0xFF141414));
  canvas
    ..drawImageRect(a, ink, ui.Rect.fromLTWH(0, 0, ink.width, ink.height), ui.Paint())
    ..drawImageRect(b, ink, ui.Rect.fromLTWH(0, ink.height, ink.width, ink.height), ui.Paint());
  final out = await rec.endRecording().toImage(ink.width.round(), (ink.height * 2).round());
  a.dispose();
  b.dispose();
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    enableFontsV2();
    final base = goldenFileComparator as LocalFileComparator;
    goldenFileComparator = _TolerantComparator(base.basedir.resolve('imported_font_render_test.dart'), tolerance: 0.002);
  });

  testWidgets('an imported font renders in the preview and in the export sprite (golden); missing falls back to Figtree; '
      're-link restores it', (tester) async {
    late ui.Image golden;
    await tester.runAsync(() async {
      await loadContentFigtree();
      final w = FontWorld();
      final container = ProviderContainer(overrides: [fontLibraryStoreOrNullProvider.overrideWithValue(w.store)]);
      addTearDown(container.dispose);
      final controller = container.read(fontLibraryControllerProvider.notifier);
      await controller.whenReady;

      final bytes = fontFixture('BebasNeue-Regular.ttf');
      final picked = p.join(fontRoots.picksDir, 'Bebas.ttf');
      w.fs.putFile(picked, bytes);
      final inspected = await controller.inspect(picked) as FontInspected;
      final id = inspected.candidate.id;
      final (pr, cue) = project(id);
      final (figtreePr, figtreeCue) = project('figtree');
      final c = pr.settings.canvas;

      // Missing: not in the library -> the catalog resolves Figtree, and the glyphs are Figtree's.
      final missingCatalog = FontCatalog.instance.withImported(controller.state.loadedFonts);
      expect(missingCatalog.resolve(id), FontCatalog.instance.fallback.packagedFamily);
      final figtreeAdvances = advances(FontCatalog.instance, figtreePr, figtreeCue);
      expect(advances(missingCatalog, pr, cue), figtreeAdvances, reason: 'the missing font falls back to Figtree');
      final (missingOverlay, _) = await render(missingCatalog, pr, cue);

      // Imported through the library: registered with ui.loadFontFromList before it is accepted.
      final imported = await controller.importFile(picked, expectedId: id);
      expect(imported, isA<FontImported>());
      expect(controller.state.loadStateOf(id), FontLoadState.loaded);
      final catalog = FontCatalog.instance.withImported(controller.state.loadedFonts);
      expect(catalog.resolve(id), FontCatalog.importedFamilyOf(id));
      final importedAdvances = advances(catalog, pr, cue);
      expect(importedAdvances, isNot(figtreeAdvances), reason: 'Bebas Neue, not Figtree');
      final (overlay, exported) = await render(catalog, pr, cue);
      expectWithin1px(exported, overlay, c.widthPx, c.heightPx, reason: 'export == preview');
      expect(inkBounds(overlay, c.widthPx, c.heightPx), isNot(inkBounds(missingOverlay, c.widthPx, c.heightPx)));
      golden = await goldenImage(overlay, exported, c.widthPx, c.heightPx);

      // Deleted: missing again (Figtree); re-linked by importing the same file: the same id and the
      // same rendering.
      await controller.delete(id);
      final afterDelete = FontCatalog.instance.withImported(controller.state.loadedFonts);
      expect(afterDelete.resolve(id), FontCatalog.instance.fallback.packagedFamily);
      expect(advances(afterDelete, pr, cue), figtreeAdvances);
      w.fs.putFile(picked, bytes);
      final relinked = await controller.importFile(picked, expectedId: id) as FontImported;
      expect(relinked.font.id, id);
      final restored = FontCatalog.instance.withImported(controller.state.loadedFonts);
      expect(advances(restored, pr, cue), importedAdvances);
      final (overlay2, exported2) = await render(restored, pr, cue);
      expectWithin1px(overlay2, overlay, c.widthPx, c.heightPx, reason: 're-link restores the rendering');
      expectWithin1px(exported2, exported, c.widthPx, c.heightPx, reason: 're-link restores the sprite');
    });
    await expectLater(golden, matchesGoldenFile('goldens/imported_font_preview_and_sprite.png'));
    golden.dispose();
  });
}
