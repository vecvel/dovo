// OWNER: AIS-22
//
// The Noto families render (AI_STUDIO_PLAN AIS-22, D-56, D-60; downloaded on demand):
//
// * each family registers, Regular and Bold, and draws real glyphs of its script (not the test
//   font), Bold visibly heavier; the golden shows every family in both weights;
// * Arabic and Devanagari cues set in their Noto family draw with it once it is downloaded (glyph
//   family check: the same advances as the text laid out directly in the Noto family), and in
//   Figtree before; the preview overlay and the export sprite agree.
//
// The test registers the families the way the app registers a downloaded family, from the
// byte-identical test copies (support/content_fonts.dart).
//
// Regenerate (after reviewing the change) with:
//   flutter test --update-goldens test/text/font_catalog_v2/noto_fonts_golden_test.dart

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_video/src/editor/flows/export/export_environment.dart';
import 'package:dovo_video/src/editor/preview/text_overlay_painter.dart';
import 'package:dovo_video/src/editor/text/font_catalog.dart';
import 'package:dovo_video/core/eval.dart' show cueLayoutSpecOf;
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/ops.dart' show SetSubtitlePosition, SetSubtitleStyle;
import 'package:dovo_video/core/testing.dart' show MemoryStoreFs;
import 'package:dovo_render/dovo_render.dart';

import '../../flows/export/export_rig.dart' show rigCaps, rigRoots;
import '../../support/content_fonts.dart';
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
      await loadAllContentFonts();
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

  group('Arabic and Devanagari cues in their Noto family (glyph family check)', () {
    for (final (script, text, notoId) in [
      ('Arabic', 'مرحبا بالعالم', 'noto-sans-arabic'),
      ('Devanagari', 'नमस्ते दुनिया', 'noto-sans-devanagari'),
    ]) {
      test(script, () async {
        await loadAllContentFonts();
        final ready = allContentFontsReady;
        final notoDirect = TextLayoutEngine(fontResolver: (_) => ready.resolve(notoId));

        // Custom Y places the block by its centre in both paths (bottom anchoring: see AIS-16).
        final (project, ids) = cueProject(text, extra: (ids) => [
              SetSubtitleStyle(ids.track, SubtitleStyle(fontFamily: notoId)),
              SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.6)),
            ]);
        final loc = project.index.locate(ids.cue)!;
        final data = loc.track.subtitle!;
        expect(data.style.fontFamily, notoId);
        final c = project.settings.canvas;
        final spec = cueLayoutSpecOf(loc.item as SubtitleCue, data, c);

        // Every non-space cluster has the advance it has in the Noto family itself.
        final downloaded = ready.textLayoutEngine().layoutSpec(spec);
        final direct = notoDirect.layoutSpec(spec);
        final notYet = FontCatalog.instance.textLayoutEngine().layoutSpec(spec);
        final clusters = [
          for (final g in downloaded.glyphs)
            if (text.substring(g.start, g.end).trim().isNotEmpty) g,
        ];
        expect(clusters.length, greaterThan(3));
        for (final g in clusters) {
          final d = direct.glyphs.singleWhere((x) => x.start == g.start);
          expect(g.bounds!.width, closeTo(d.bounds!.width, 0.5), reason: '$script cluster ${g.index} drawn by $notoId');
        }
        expect(FontCatalog.instance.resolve(notoId), FontCatalog.instance.fallback.packagedFamily, reason: 'Figtree until downloaded');
        final differs = [
          for (final g in clusters)
            if ((notYet.glyphs.singleWhere((x) => x.start == g.start).bounds?.width ?? 0) != g.bounds!.width) g,
        ];
        expect(differs, isNotEmpty, reason: 'before the download $script is not drawn by $notoId');

        final image = await overlayImage(TextOverlayScene(ready.textLayoutEngine()), project, 1 * us);
        final overlay = await rgbaOf(image);
        image.dispose();
        expect(inkBounds(overlay, c.widthPx, c.heightPx), isNotNull);

        // The export sprite resolves through the same catalog and matches the preview within 1 px.
        final env = ExportEnvironment.local(rigRoots, fs: MemoryStoreFs(), fontResolver: ready.resolve);
        final rasterizer = (env.spriteRunner(rigCaps) as PrepassSpriteRunner).prepass.rasterizer;
        final exported = await exportLikeCueRgba(rasterizer, project, ids.cue, 1 * us);
        expectWithin1px(exported, overlay, c.widthPx, c.heightPx, reason: 'export == preview');
        expect(inkSum(exported) / inkSum(overlay), closeTo(1, 0.02));
      });
    }
  });
}
