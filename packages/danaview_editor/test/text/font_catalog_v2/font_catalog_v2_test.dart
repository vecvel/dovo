// OWNER: AIS-22
//
// FontCatalog v2 and the bundled Noto families (AI_STUDIO_PLAN AIS-22, D-56, D-60):
//
// * entries carry id, family, category, scripts (the generated table, equal to AIS-23's sfnt
//   inspector on every bundled file), weights and source (`bundled | imported | system`);
// * every Noto family of D-60 is bundled (Regular 400 and Bold 700 in the font manifest), with its
//   OFL text, and FONTS.md records the upstream commit, size and SHA-256 of every file;
// * fallbackChain() is Inter, then Noto Sans Arabic, Hebrew, Devanagari, Bengali, Gurmukhi,
//   Gujarati, Tamil, Telugu, Kannada, Malayalam, Sinhala and Thai, and it is injected into the
//   preview engine provider and the export sprites' engine;
// * fontsVersion equals AIS-14's contentFontsVersion (2);
// * imported fonts resolve to their registered family; unknown ids stay Figtree.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/flows/export/export_environment.dart';
import 'package:danaview_editor/src/editor/preview/text_overlay_layer.dart';
import 'package:danaview_editor/src/editor/text/font_catalog.dart';
import 'package:danaview_editor_core/formats.dart';
import 'package:danaview_editor_core/plan.dart' show contentFontsVersion;
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_core/testing.dart' show MemoryStoreFs;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';
import 'package:danaview_editor_fonts/danaview_editor_fonts.dart'
    show bundledContentFontIds, bundledFontScripts, bundledNotoFontFamilies, contentFontsPackage;

import '../../flows/export/export_rig.dart' show rigCaps, rigRoots;

/// The package directory of danaview_editor_fonts (tests run with the package as cwd).
Directory get fontsPackage => Directory('${Directory.current.path}/../danaview_editor_fonts');

String pkg(String family) => 'packages/$contentFontsPackage/$family';

/// The fallback order of AIS-22's spec.
const List<String> specChain = [
  'Inter',
  'Noto Sans Arabic',
  'Noto Sans Hebrew',
  'Noto Sans Devanagari',
  'Noto Sans Bengali',
  'Noto Sans Gurmukhi',
  'Noto Sans Gujarati',
  'Noto Sans Tamil',
  'Noto Sans Telugu',
  'Noto Sans Kannada',
  'Noto Sans Malayalam',
  'Noto Sans Sinhala',
  'Noto Sans Thai',
];

/// The Noto families D-60 lists (Naskh is pickable, not in the chain).
const List<String> d60Families = [
  'Noto Sans Arabic',
  'Noto Naskh Arabic',
  'Noto Sans Hebrew',
  'Noto Sans Devanagari',
  'Noto Sans Bengali',
  'Noto Sans Gurmukhi',
  'Noto Sans Gujarati',
  'Noto Sans Tamil',
  'Noto Sans Telugu',
  'Noto Sans Kannada',
  'Noto Sans Malayalam',
  'Noto Sans Sinhala',
  'Noto Sans Thai',
];

LibraryFont libraryFont({String sha = 'ab12cd34ef56ab78ab12cd34ef56ab78ab12cd34ef56ab78ab12cd34ef56ab78'}) => LibraryFont(
      sha256: sha,
      info: SfntInfo(
        family: 'Imported Sans',
        style: 'Bold',
        weightClass: 700,
        italic: false,
        scripts: const {FontScript.latin, FontScript.greek},
        fsType: 0,
        glyphCount: 400,
        outlines: SfntOutlines.trueType,
      ),
      displayName: 'Imported Sans Bold',
      sizeBytes: 12345,
      importedAt: DateTime.utc(2026, 11, 22),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Noto families (D-60)', () {
    test('every listed family is bundled, Regular and Bold, with stable ids', () {
      expect(notoFontFamilies.map((f) => f.family), d60Families);
      expect(bundledNotoFontFamilies.map((f) => f.family), d60Families, reason: 'nothing dropped: within budget');
      for (final f in notoFontFamilies) {
        expect(f.id, 'noto-${f.family.substring(5).toLowerCase().replaceAll(' ', '-')}');
        expect(f.isNoto, isTrue);
        expect(f.weights, [400, 700], reason: f.id);
        expect(f.hasItalic, isFalse);
        expect(bundledContentFontIds, contains(f.id));
      }
      // The curated set is unchanged (UX-30).
      expect(contentFontFamilies, hasLength(10));
      expect(contentFontFamilies.any((f) => f.isNoto), isFalse);
    });

    test('the font manifest declares each family at 400 and 700 from noto/', () async {
      final manifest = json.decode(await rootBundle.loadString('FontManifest.json')) as List<Object?>;
      final byFamily = {
        for (final e in manifest.cast<Map<String, Object?>>())
          e['family']! as String: [
            for (final f in (e['fonts']! as List<Object?>).cast<Map<String, Object?>>()) (f['asset']! as String, f['weight']),
          ],
      };
      for (final f in notoFontFamilies) {
        final files = byFamily[f.packagedFamily];
        expect(files, isNotNull, reason: f.family);
        final base = f.family.replaceAll(' ', '');
        expect(files, [
          (pkg('noto/${f.dir}/$base-Regular.ttf'), 400),
          (pkg('noto/${f.dir}/$base-Bold.ttf'), 700),
        ]);
        for (final (asset, _) in files!) {
          expect((await rootBundle.load(asset)).lengthInBytes, greaterThan(10000), reason: asset);
        }
      }
    });

    test('the licence files are present (OFL-1.1 per family, in the bundle and on disk)', () async {
      for (final f in notoFontFamilies) {
        final onDisk = File('${fontsPackage.path}/noto/${f.dir}/OFL.txt');
        expect(onDisk.existsSync(), isTrue, reason: f.family);
        final text = onDisk.readAsStringSync();
        expect(text, contains('SIL OPEN FONT LICENSE Version 1.1'));
        expect(text, contains('The Noto Project Authors'));
        expect(text, isNot(contains('\r')), reason: 'stored with LF');
        expect(f.licenseAsset, 'packages/$contentFontsPackage/noto/${f.dir}/OFL.txt');
        expect(await rootBundle.loadString(f.licenseAsset), text);
      }
    });

    test('FONTS.md records the upstream commit, size and SHA-256 of every file in noto/', () {
      final md = File('${fontsPackage.path}/FONTS.md').readAsStringSync();
      expect(md, matches(RegExp(r'Upstream commit: `[0-9a-f]{40}`')));
      expect(md, contains('https://github.com/notofonts/notofonts.github.io'));
      final rows = {
        for (final m in RegExp(r'^\| `noto/([^`]+)` \| `([^`]+)` \| [^|]* \| (\d+) \| `([0-9a-f]{64})` \|$', multiLine: true).allMatches(md))
          m.group(1)!: (upstream: m.group(2)!, bytes: int.parse(m.group(3)!), sha: m.group(4)!),
      };
      final onDisk = [
        for (final e in Directory('${fontsPackage.path}/noto').listSync(recursive: true).whereType<File>()) e,
      ];
      expect(rows.keys.toSet(), {for (final e in onDisk) e.path.substring('${fontsPackage.path}/noto/'.length)});
      for (final e in onDisk) {
        final rel = e.path.substring('${fontsPackage.path}/noto/'.length);
        final bytes = e.readAsBytesSync();
        expect(rows[rel]!.bytes, bytes.length, reason: rel);
        expect(rows[rel]!.sha, sha256.convert(bytes).toString(), reason: '$rel unchanged since recorded');
        expect(rows[rel]!.upstream, rel.endsWith('OFL.txt') ? 'fonts/LICENSE' : matches(RegExp(r'^fonts/Noto\w+/unhinted/ttf/Noto\w+-(Regular|Bold)\.ttf$')));
      }
      expect(md, contains('drop Noto Naskh Arabic first, then Noto Sans Sinhala'));
    });

    test('the generated scripts table equals the sfnt inspector (AIS-23) on every bundled file', () {
      final checked = <String>{};
      for (final f in [...contentFontFamilies, ...notoFontFamilies]) {
        final dir = Directory('${fontsPackage.path}/${f.folder}/${f.dir}');
        final upright = [
          for (final e in dir.listSync().whereType<File>())
            if (e.path.endsWith('.ttf') && !e.path.contains('Italic')) e,
        ]..sort((a, b) => a.path.compareTo(b.path));
        expect(upright, isNotEmpty, reason: f.id);
        final regular = upright.firstWhere((e) => e.path.contains('-Regular') || e.path.contains('-VF'), orElse: () => upright.first);
        final inspection = inspectSfnt(regular.readAsBytesSync());
        expect(inspection, isA<SfntAccepted>(), reason: f.id);
        final scripts = (inspection as SfntAccepted).info.scripts;
        expect(FontCatalogEntry.scriptsByName(bundledFontScripts[f.id]!), scripts, reason: f.id);
        checked.add(f.id);
      }
      expect(checked, hasLength(23));
      // Each Noto family covers its script.
      final catalog = FontCatalog.instance;
      for (final (id, script) in [
        ('noto-sans-arabic', FontScript.arabic),
        ('noto-naskh-arabic', FontScript.arabic),
        ('noto-sans-hebrew', FontScript.hebrew),
        ('noto-sans-devanagari', FontScript.devanagari),
        ('noto-sans-bengali', FontScript.bengali),
        ('noto-sans-gurmukhi', FontScript.gurmukhi),
        ('noto-sans-gujarati', FontScript.gujarati),
        ('noto-sans-tamil', FontScript.tamil),
        ('noto-sans-telugu', FontScript.telugu),
        ('noto-sans-kannada', FontScript.kannada),
        ('noto-sans-malayalam', FontScript.malayalam),
        ('noto-sans-sinhala', FontScript.sinhala),
        ('noto-sans-thai', FontScript.thai),
      ]) {
        expect(catalog.entry(id)!.scripts, contains(script), reason: id);
      }
      expect(catalog.entry('inter')!.scripts, containsAll([FontScript.latin, FontScript.greek, FontScript.cyrillic]));
    });
  });

  group('FontCatalog v2', () {
    test('entries: bundled curated, then bundled Noto, then imported and system', () {
      final c = FontCatalog.instance.withImported([libraryFont()]);
      final ids = c.entries.map((e) => e.id).toList();
      expect(ids.take(10), contentFontFamilies.map((f) => f.id));
      expect(ids.skip(10).take(13), notoFontFamilies.map((f) => f.id));
      expect(ids.last, 'usr_ab12cd34ef56ab78');
      final figtree = c.entry('figtree')!;
      expect(figtree.family, pkg('Figtree'));
      expect(figtree.displayName, 'Figtree');
      expect(figtree.category, ContentFontCategory.sans);
      expect(figtree.source, FontSource.bundled);
      expect(figtree.weights, [400, 700]);
      expect(figtree.hasItalic, isTrue);
      expect(c.entry('bebas')!.weights, [400]);
      final naskh = c.entry('noto-naskh-arabic')!;
      expect((naskh.family, naskh.category, naskh.source), (pkg('Noto Naskh Arabic'), ContentFontCategory.serif, FontSource.bundled));
      expect(naskh.scripts, {FontScript.arabic});
      expect(c.entriesFor(FontScript.thai).map((e) => e.id), ['noto-sans-thai']);
      expect(c.entriesFor(FontScript.greek).map((e) => e.id), containsAll(['inter', 'jetbrains', 'usr_ab12cd34ef56ab78']));
      expect(c.entry('nope'), isNull);
    });

    test('unbundled families are not entries and resolve to Figtree', () {
      final c = FontCatalog(bundled: {'figtree', 'noto-sans-thai'});
      expect(c.entries.map((e) => e.id), ['figtree', 'noto-sans-thai']);
      expect(c.resolve('noto-sans-thai'), pkg('Noto Sans Thai'));
      expect(c.resolve('noto-sans-arabic'), pkg('Figtree'));
      expect(c.available.map((f) => f.id), ['figtree']);
      expect(c.pickerFamilies.map((f) => f.id), ['figtree', 'noto-sans-thai']);
    });

    test('Noto families resolve by id; only picker v2 lists them (the v1 list stays the curated ten)', () {
      final c = FontCatalog.instance;
      expect(c.resolve('noto-sans-devanagari'), pkg('Noto Sans Devanagari'));
      expect(c.displayName('noto-naskh-arabic'), 'Noto Naskh Arabic');
      for (final f in notoFontFamilies) {
        expect(c.isAvailable(f.id), isTrue, reason: f.id);
        expect(c.familyFor(f.id), same(f), reason: f.id);
      }
      expect(c.available.map((f) => f.id), contentFontFamilies.map((f) => f.id));
      expect(c.search('').map((f) => f.id), contentFontFamilies.map((f) => f.id));
      expect(c.search('arabic'), isEmpty);
      expect(c.search('noto sans tamil'), isEmpty);
      expect(c.pickerFamilies.map((f) => f.id), [...contentFontFamilies.map((f) => f.id), ...notoFontFamilies.map((f) => f.id)]);
    });

    test('imported fonts (D-61) resolve to their registered family; unknown usr_ ids to Figtree', () {
      final font = libraryFont();
      final c = FontCatalog.instance.withImported([font]);
      final e = c.entry(font.id)!;
      expect(e.source, FontSource.imported);
      expect(e.family, FontCatalog.importedFamilyOf(font.id));
      expect(e.displayName, 'Imported Sans Bold');
      expect(e.weights, [700]);
      expect(e.scripts, {FontScript.latin, FontScript.greek});
      expect(e.category, isNull);
      expect(c.resolve(font.id), FontCatalog.importedFamilyOf(font.id));
      expect(c.displayName(font.id), 'Imported Sans Bold');
      expect(c.resolve('usr_0000000000000000'), pkg('Figtree'));
      expect(FontCatalog.instance.resolve(font.id), pkg('Figtree'), reason: 'the app catalog has no imports');
      expect(c.fallbackChain(), FontCatalog.instance.fallbackChain(), reason: 'imports never join the chain');
    });

    test('system entries resolve by family and never join the chain', () {
      const sys = FontCatalogEntry(id: 'sys-pingfang', family: 'PingFang SC', displayName: 'PingFang SC', source: FontSource.system);
      final c = FontCatalog(system: const [sys]);
      expect(c.entries.last, sys);
      expect(c.resolve('sys-pingfang'), 'PingFang SC');
      expect(c.fallbackChain(), isNot(contains('PingFang SC')));
    });

    test('fallbackChain(): Inter, then the Noto Sans families of D-56/D-60, then the system', () {
      expect(FontCatalog.instance.fallbackChain(), [for (final f in specChain) pkg(f)]);
      expect(contentFallbackFamilyIds, hasLength(13));
      // Only bundled families are injected.
      expect(FontCatalog(bundled: {'figtree', 'inter', 'noto-sans-thai'}).fallbackChain(), [pkg('Inter'), pkg('Noto Sans Thai')]);
      expect(FontCatalog(bundled: {'figtree'}).fallbackChain(), isEmpty);
    });

    test('fontsVersion equals AIS-14 contentFontsVersion (2)', () {
      expect(FontCatalog.fontsVersion, contentFontsVersion);
      expect(FontCatalog.fontsVersion, 2);
    });

    test('textLayoutEngine(): the resolver and the chain as fallbackFamilies', () {
      final engine = FontCatalog.instance.textLayoutEngine();
      expect(engine.fontResolver('noto-sans-thai'), pkg('Noto Sans Thai'));
      expect(engine.fontResolver('noSuch'), pkg('Figtree'));
      expect(engine.fallbackFamilies, FontCatalog.instance.fallbackChain());
    });
  });

  group('wiring', () {
    ProviderContainer container([List<Override> overrides = const []]) {
      final c = ProviderContainer(overrides: overrides);
      addTearDown(c.dispose);
      return c;
    }

    test('the preview engine provider carries the chain of the provided catalog', () {
      expect(container().read(previewTextEngineProvider).fallbackFamilies, FontCatalog.instance.fallbackChain());
      final small = FontCatalog(bundled: {'figtree', 'inter'});
      expect(container([fontCatalogProvider.overrideWithValue(small)]).read(previewTextEngineProvider).fallbackFamilies, [pkg('Inter')]);
    });

    test('export sprites lay text out with the chain (default and explicit)', () {
      TextLayoutEngine engineOf(ExportEnvironment env) => (env.spriteRunner(rigCaps) as PrepassSpriteRunner).prepass.rasterizer.engine;
      expect(engineOf(ExportEnvironment.local(rigRoots, fs: MemoryStoreFs())).fallbackFamilies, FontCatalog.instance.fallbackChain());
      expect(engineOf(ExportEnvironment.local(rigRoots, fs: MemoryStoreFs(), fallbackFamilies: const ['X'])).fallbackFamilies, ['X']);
    });
  });
}
