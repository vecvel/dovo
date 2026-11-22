// OWNER: AIS-22
//
// The bundled Noto families render (AI_STUDIO_PLAN AIS-22, D-56, D-60):
//
// * each family loads, Regular and Bold, and draws real glyphs of its script (not the test font),
//   Bold visibly heavier; the golden shows every family in both weights;
// * Arabic and Devanagari text in a Figtree cue draws with the bundled Noto through the catalog's
//   fallback chain (glyph family check: the same advance and ink as the text laid out directly in
//   the Noto family, and not what the engine draws without the chain), in the preview overlay and
//   in the export sprite alike.
//
// flutter_tester has no bundled fonts loaded, so the test registers the package's files from disk
// under the package-qualified family names FontCatalog resolves.
//
// Regenerate (after reviewing the change) with:
//   flutter test --update-goldens test/text/font_catalog_v2/noto_fonts_golden_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/flows/export/export_environment.dart';
import 'package:danaview_editor/src/editor/preview/text_overlay_painter.dart';
import 'package:danaview_editor/src/editor/text/font_catalog.dart';
import 'package:danaview_editor_core/eval.dart' show cueLayoutSpecOf;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetSubtitlePosition;
import 'package:danaview_editor_core/testing.dart' show MemoryStoreFs;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import '../../flows/export/export_rig.dart' show rigCaps, rigRoots;
import '../../preview/rich_overlay/rich_overlay_support.dart'
    show cueProject, expectWithin1px, exportLikeCueRgba, inkBounds, overlayImage, rgbaOf, us;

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

/// A short sample of each family's script.
const Map<String, String> samples = {
  'noto-sans-arabic': 'مرحبا بالعالم',
  'noto-naskh-arabic': 'مرحبا بالعالم',
  'noto-sans-hebrew': 'שלום עולם',
  'noto-sans-devanagari': 'नमस्ते दुनिया',
  'noto-sans-bengali': 'নমস্কার বিশ্ব',
  'noto-sans-gurmukhi': 'ਸਤ ਸ੍ਰੀ ਅਕਾਲ',
  'noto-sans-gujarati': 'નમસ્તે દુનિયા',
  'noto-sans-tamil': 'வணக்கம் உலகம்',
  'noto-sans-telugu': 'నమస్కారం ప్రపంచం',
  'noto-sans-kannada': 'ನಮಸ್ಕಾರ ಜಗತ್ತು',
  'noto-sans-malayalam': 'നമസ്കാരം ലോകം',
  'noto-sans-sinhala': 'ආයුබෝවන් ලෝකය',
  'noto-sans-thai': 'สวัสดีชาวโลก',
};

Directory get _fontsPackage => Directory('${Directory.current.path}/../danaview_editor_fonts');

bool _loaded = false;

/// Registers content Figtree, Inter and every Noto family from the package's files.
Future<void> loadBundledFonts() async {
  if (_loaded) return;
  Future<void> load(String path, String family) async {
    final f = File('${_fontsPackage.path}/$path');
    expect(f.existsSync(), isTrue, reason: path);
    await ui.loadFontFromList(f.readAsBytesSync(), fontFamily: family);
  }

  final figtree = FontCatalog.instance.byId('figtree')!.packagedFamily;
  await load('fonts/figtree/Figtree-Regular.ttf', figtree);
  await load('fonts/figtree/Figtree-Bold.ttf', figtree);
  await load('fonts/inter/Inter-VF.ttf', FontCatalog.instance.byId('inter')!.packagedFamily);
  for (final f in notoFontFamilies) {
    final base = f.family.replaceAll(' ', '');
    await load('noto/${f.dir}/$base-Regular.ttf', f.packagedFamily);
    await load('noto/${f.dir}/$base-Bold.ttf', f.packagedFamily);
  }
  _loaded = true;
}

ui.Paragraph paragraph(String text, String family, {FontWeight weight = FontWeight.w400, List<String>? fallback}) {
  final b = ui.ParagraphBuilder(ui.ParagraphStyle())
    ..pushStyle(ui.TextStyle(
      fontFamily: family,
      fontFamilyFallback: fallback,
      fontSize: 40,
      fontWeight: weight,
      color: const Color(0xFFFFFFFF),
    ))
    ..addText(text);
  return b.build()..layout(const ui.ParagraphConstraints(width: 4000));
}

/// Total alpha ("ink") of [p]; a heavier face draws more ink.
Future<int> inkOf(ui.Paragraph p) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawParagraph(p, Offset.zero);
  final picture = recorder.endRecording();
  final image = await picture.toImage(p.maxIntrinsicWidth.ceil() + 2, p.height.ceil() + 2);
  final bytes = (await image.toByteData())!;
  picture.dispose();
  image.dispose();
  var sum = 0;
  for (var i = 3; i < bytes.lengthInBytes; i += 4) {
    sum += bytes.getUint8(i);
  }
  return sum;
}

int inkSum(Uint8List rgba) {
  var sum = 0;
  for (var i = 3; i < rgba.length; i += 4) {
    sum += rgba[i];
  }
  return sum;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final base = goldenFileComparator as LocalFileComparator;
    goldenFileComparator = _TolerantComparator(base.basedir.resolve('noto_fonts_golden_test.dart'), tolerance: 0.002);
  });

  test('every Noto family has a sample', () {
    expect(samples.keys, notoFontFamilies.map((f) => f.id));
  });

  testWidgets('each Noto family loads and draws real glyphs, Regular and Bold (golden)', (tester) async {
    await tester.runAsync(() async {
      await loadBundledFonts();
      for (final f in notoFontFamilies) {
        final text = samples[f.id]!;
        final regular = paragraph(text, f.packagedFamily);
        final bold = paragraph(text, f.packagedFamily, weight: FontWeight.w700);
        final missing = paragraph(text, 'DvNoSuchFamily');
        expect(regular.maxIntrinsicWidth, isNot(closeTo(missing.maxIntrinsicWidth, 0.5)), reason: '${f.family} drew its own glyphs');
        final regularInk = await inkOf(regular);
        final boldInk = await inkOf(bold);
        expect(regularInk, greaterThan(0), reason: f.family);
        expect(boldInk / regularInk, greaterThan(1.1), reason: '${f.family} Bold is heavier');
        for (final p in [regular, bold, missing]) {
          p.dispose();
        }
      }
    });

    final families = notoFontFamilies;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(640, 24.0 + 56 * families.length);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        key: const ValueKey<String>('golden'),
        child: ColoredBox(
          color: const Color(0xFF141414),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final f in families)
                  SizedBox(
                    height: 56,
                    child: Row(children: [
                      for (final w in [FontWeight.w400, FontWeight.w700])
                        Expanded(
                          child: Text(
                            samples[f.id]!,
                            maxLines: 1,
                            textDirection: f.scripts.contains('arabic') || f.scripts.contains('hebrew') ? TextDirection.rtl : TextDirection.ltr,
                            style: TextStyle(fontFamily: f.packagedFamily, fontSize: 26, fontWeight: w, color: const Color(0xFFFFFFFF)),
                          ),
                        ),
                    ]),
                  ),
              ],
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    await expectLater(find.byKey(const ValueKey<String>('golden')), matchesGoldenFile('goldens/noto_fonts.png'));
  });

  group('Arabic and Devanagari in a Figtree cue draw with the bundled Noto (glyph family check)', () {
    for (final (script, text, notoId) in [
      ('Arabic', 'مرحبا بالعالم', 'noto-sans-arabic'),
      ('Devanagari', 'नमस्ते दुनिया', 'noto-sans-devanagari'),
    ]) {
      test(script, () async {
        await loadBundledFonts();
        final catalog = FontCatalog.instance;
        final withChain = catalog.textLayoutEngine();
        final withoutChain = TextLayoutEngine(fontResolver: catalog.resolve);
        final notoDirect = TextLayoutEngine(fontResolver: (_) => catalog.resolve(notoId));

        // Custom Y places the block by its centre in both paths (bottom anchoring: see AIS-16).
        final (project, ids) = cueProject(text, extra: (ids) => [SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.6))]);
        final loc = project.index.locate(ids.cue)!;
        final data = loc.track.subtitle!;
        expect(data.style.fontFamily, 'figtree', reason: 'a Figtree cue');
        final c = project.settings.canvas;
        final spec = cueLayoutSpecOf(loc.item as SubtitleCue, data, c);

        // Every non-space cluster has the advance it has in the Noto family itself (the space
        // stays Figtree's, which the primary family has).
        final chained = withChain.layoutSpec(spec);
        final direct = notoDirect.layoutSpec(spec);
        final without = withoutChain.layoutSpec(spec);
        final clusters = [
          for (final g in chained.glyphs)
            if (text.substring(g.start, g.end).trim().isNotEmpty) g,
        ];
        expect(clusters.length, greaterThan(3));
        for (final g in clusters) {
          final d = direct.glyphs.singleWhere((x) => x.start == g.start);
          expect(g.bounds!.width, closeTo(d.bounds!.width, 0.5), reason: '$script cluster ${g.index} drawn by $notoId');
        }
        // Without the chain the tester's fallback draws something else.
        final differs = [
          for (final g in clusters)
            if ((without.glyphs.singleWhere((x) => x.start == g.start).bounds?.width ?? 0) != g.bounds!.width) g,
        ];
        expect(differs, isNotEmpty, reason: 'without the chain $script is not drawn by the bundled Noto');

        final image = await overlayImage(TextOverlayScene(withChain), project, 1 * us);
        final overlay = await rgbaOf(image);
        image.dispose();
        expect(inkBounds(overlay, c.widthPx, c.heightPx), isNotNull);

        // The export sprite uses the same chain and matches the preview overlay within 1 px.
        final env = ExportEnvironment.local(rigRoots, fs: MemoryStoreFs());
        final rasterizer = (env.spriteRunner(rigCaps) as PrepassSpriteRunner).prepass.rasterizer;
        final exported = await exportLikeCueRgba(rasterizer, project, ids.cue, 1 * us);
        expectWithin1px(exported, overlay, c.widthPx, c.heightPx, reason: 'export == preview');
        expect(inkSum(exported) / inkSum(overlay), closeTo(1, 0.02));
      });
    }
  });
}
