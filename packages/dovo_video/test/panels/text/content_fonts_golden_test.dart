// OWNER: UX-30
//
// The content fonts load (ARCH §17.8, D-30): Figtree's files are in the asset bundle of
// package:dovo_render, every family's OFL text too; the families register with the engine under
// their package-qualified family (the name FontCatalog resolves) the way the app registers a
// downloaded family, render as real glyphs (not the test font's boxes), and appear in the licence
// registry. The golden shows each family in regular, bold and italic as the preview overlay and
// export sprites draw it.
//
// Only Figtree ships; the other nine families download on demand (dovo_render's catalog, pinned
// google/fonts files whose size and SHA-256 the dovo_render tests check). Bold is checked by ink,
// not width (JetBrains Mono is monospaced): a family with a bold face draws clearly heavier at
// w700, and for the variable files w700 draws exactly as `FontVariation('wght', 700)` (Flutter
// maps fontWeight onto the wght axis).
//
// Regenerate (after reviewing the change) with:
//   flutter test --update-goldens test/panels/text/content_fonts_golden_test.dart

import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_render/fonts.dart' show bundledContentFontIds, contentFontFamilies, contentFontsPackage, registerContentFontLicenses;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../support/content_fonts.dart';
import '../../support/support.dart';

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

/// The content-font families of the FontManifest of the test asset bundle.
Future<Set<String>> manifestFamilies() async {
  final manifest = await rootBundle.loadStructuredData<List<Object?>>(
    'FontManifest.json',
    (s) async => json.decode(s) as List<Object?>,
  );
  return {
    for (final entry in manifest.cast<Map<String, Object?>>())
      if ((entry['family']! as String).startsWith('packages/$contentFontsPackage/')) entry['family']! as String,
  };
}

double widthOf(String text, String family, {FontWeight weight = FontWeight.w400}) {
  final p = TextPainter(
    text: TextSpan(text: text, style: TextStyle(fontFamily: family, fontSize: 40, fontWeight: weight)),
    textDirection: TextDirection.ltr,
  )..layout();
  final w = p.width;
  p.dispose();
  return w;
}

/// Total alpha ("ink") of [text] drawn in white at 40 px; a heavier face draws more ink.
Future<int> inkOf(String text, String family, {FontWeight weight = FontWeight.w400, List<ui.FontVariation>? variations}) async {
  final p = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(
        fontFamily: family,
        fontSize: 40,
        fontWeight: weight,
        fontVariations: variations,
        color: const Color(0xFFFFFFFF),
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  final recorder = ui.PictureRecorder();
  p.paint(Canvas(recorder), Offset.zero);
  final picture = recorder.endRecording();
  final image = await picture.toImage(p.width.ceil(), p.height.ceil());
  final bytes = (await image.toByteData())!;
  picture.dispose();
  image.dispose();
  p.dispose();
  var sum = 0;
  for (var i = 3; i < bytes.lengthInBytes; i += 4) {
    sum += bytes.getUint8(i);
  }
  return sum;
}

void main() {
  setUp(() {
    final base = goldenFileComparator as LocalFileComparator;
    goldenFileComparator = _TolerantComparator(base.basedir.resolve('content_fonts_golden_test.dart'), tolerance: 0.002);
  });

  test('all ten ARCH §17.8 families are in the catalog; only Figtree ships', () {
    expect(contentFontFamilies, hasLength(10));
    expect(bundledContentFontIds, {'figtree'});
  });

  test('Figtree is in the font manifest; every family has its OFL text in the bundle', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    expect(await manifestFamilies(), {'packages/$contentFontsPackage/Figtree'});
    for (final f in contentFontFamilies) {
      expect(f.packagedFamily, allContentFontsReady.resolve(f.id));
      final ofl = await rootBundle.loadString(f.licenseAsset);
      expect(ofl, contains('SIL Open Font License'));
    }
  });

  test('the OFL texts reach the licence registry', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    registerContentFontLicenses();
    registerContentFontLicenses();
    final entries = await LicenseRegistry.licenses.toList();
    for (final f in contentFontFamilies) {
      final mine = entries.where((e) => e.packages.contains('${f.family} (video editor content font)')).toList();
      expect(mine, hasLength(1), reason: 'registered once');
      expect(mine.single.paragraphs.map((p) => p.text).join('\n'), contains('SIL Open Font License'));
    }
  });

  testWidgets('content fonts load and render real glyphs (golden)', (tester) async {
    await tester.runAsync(loadAllContentFonts);
    for (final f in contentFontFamilies) {
      // The test font draws every glyph as a 1 em box: 5 em for "Hello". Real glyphs are narrower.
      final regular = widthOf('Hello', f.packagedFamily);
      expect(regular, lessThan(5 * 40 * 0.8), reason: '${f.family} rendered with real glyphs');
    }
    await tester.runAsync(() async {
      for (final f in contentFontFamilies) {
        final regular = await inkOf('Hello Bold', f.packagedFamily);
        final bold = await inkOf('Hello Bold', f.packagedFamily, weight: FontWeight.w700);
        if (f.hasBold) {
          expect(bold / regular, greaterThan(1.2), reason: '${f.family} bold renders bold');
        }
        if (contentFontFileNames(f).any((a) => a.contains('-VF.'))) {
          final axis = await inkOf('Hello Bold', f.packagedFamily, variations: const [ui.FontVariation('wght', 700)]);
          expect(bold, axis, reason: '${f.family}: w700 sets the variable wght axis to 700');
        }
      }
    });

    const surface = EditorSurface(Size(480, 120));
    applySurface(tester, surface);
    const families = contentFontFamilies;
    tester.view.physicalSize = Size(480, 24.0 + 64 * families.length);
    await tester.pumpWidget(surfaceApp(
      surface,
      RepaintBoundary(
        key: const ValueKey<String>('golden'),
        child: ColoredBox(
          color: DovoColors.surfaceElevated,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final f in families)
                  SizedBox(
                    height: 64,
                    child: Row(children: [
                      for (final (w, i) in [(FontWeight.w400, false), (FontWeight.w700, false), (FontWeight.w400, true)])
                        Expanded(
                          child: Text(
                            f.family,
                            maxLines: 1,
                            style: TextStyle(
                              fontFamily: f.packagedFamily,
                              fontSize: 28,
                              fontWeight: w,
                              fontStyle: i ? FontStyle.italic : FontStyle.normal,
                              color: const Color(0xFFFFFFFF),
                              decoration: TextDecoration.none,
                            ),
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
    await expectLater(find.byKey(const ValueKey<String>('golden')), matchesGoldenFile('goldens/content_fonts.png'));
  });
}
