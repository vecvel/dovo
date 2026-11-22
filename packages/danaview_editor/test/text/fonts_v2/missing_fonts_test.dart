// OWNER: AIS-25
//
// Missing fonts and the FontLoader (AI_STUDIO_PLAN U19, D-61) in the editor:
//
// * a project whose captions use an imported font the library holds loads it when the editor
//   opens (no banner), and the catalog resolves the id to the registered family;
// * a project whose font is missing shows "1 font used in this project is missing" under the top
//   bar, its runs resolve to Figtree, and Import font… re-links it by family plus hash (the same
//   file gets the same `usr_` id): the toast says so, the banner goes, the catalog resolves it;
// * importing another file instead keeps the banner and says it isn't the missing font;
// * hiding the banner lasts until the set of missing fonts changes; fonts v2 off shows nothing;
// * FontLoader deduplicates loads, remembers failures until a retry, and forgets deleted fonts;
// * favourites and recent preferences tolerate bad values.
// * The banner at 280 px @1.35 and the other PR surfaces.

import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart';
import 'package:danaview_editor/src/app/editor_prefs.dart';
import 'package:danaview_editor/src/app/editor_providers.dart';
import 'package:danaview_editor/src/app/strings/fonts_strings.dart';
import 'package:danaview_editor/src/editor/text/font_catalog.dart';
import 'package:danaview_editor/src/editor/text/font_import_flow.dart';
import 'package:danaview_editor/src/editor/text/font_library_controller.dart';
import 'package:danaview_editor/src/editor/text/font_loader.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show SetSubtitleStyle;
import 'package:danaview_editor_core/store.dart' show importedFontIdOf;

import '../../preview/rich_overlay/rich_overlay_support.dart' show cueProject;
import '../../support/support.dart';
import 'fonts_v2_support.dart';

String idOf(Uint8List bytes) => importedFontIdOf(sha256.convert(bytes).toString());

/// Seeds a caption project using [fontId] and pumps the editor on it.
Future<(EditorTestHarness, ProjectId)> pumpEditorUsing(WidgetTester tester, FontWorld w, String fontId,
    {EditorSurface surface = SurfaceMatrix.phone}) async {
  final (project, _) = cueProject('Hello', extra: (ids) => [SetSubtitleStyle(ids.track, const SubtitleStyle().copyWith(fontFamily: fontId))]);
  final harness = EditorTestHarness(overrides: w.overrides);
  harness.repository.seed(project);
  final id = await harness.pumpEditor(tester, projectId: project.id, surface: surface);
  await settleLibrary(tester);
  await tester.pump(const Duration(milliseconds: 300));
  await settleLibrary(tester);
  return (harness, id);
}

Future<void> leave(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 3));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  setUp(enableFontsV2);
  final bebas = fontFixture('BebasNeue-Regular.ttf');
  final bebasId = idOf(bebas);

  testWidgets('a library font the project uses loads at editor open; no banner', (tester) async {
    final w = FontWorld();
    await w.seed('BebasNeue-Regular.ttf');
    final (h, _) = await pumpEditorUsing(tester, w, bebasId);
    expect(registered(w.registrar, bebasId), isTrue);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsNothing);
    final c = h.containerOf(tester);
    expect(c.read(fontCatalogProvider).resolve(bebasId), FontCatalog.importedFamilyOf(bebasId));
    expect(w.registrar.families.where((f) => f.endsWith(bebasId)), hasLength(1), reason: 'loaded once');
    await leave(tester);
  });

  testWidgets('a missing font: banner, Figtree fallback, Import font… re-links it', (tester) async {
    final w = FontWorld();
    final (h, id) = await pumpEditorUsing(tester, w, bebasId);
    final c = h.containerOf(tester);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsOneWidget);
    expect(find.text(FontsStrings.missingBanner(1)), findsOneWidget);
    expect(c.read(projectFontsProvider(id)).missing, {bebasId});
    expect(c.read(fontCatalogProvider).resolve(bebasId), FontCatalog.instance.fallback.packagedFamily, reason: 'Figtree until re-linked');
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);

    w.nextPick('Bebas Neue (restored).ttf', bebas);
    await tester.tap(find.byKey(MissingFontsBanner.importKey));
    await settleLibrary(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(fontReminderImportKey));
    await settleLibrary(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await settleLibrary(tester);
    expect(find.text(FontsStrings.relinked('Bebas Neue')), findsOneWidget);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsNothing);
    expect(c.read(projectFontsProvider(id)).missing, isEmpty);
    expect(c.read(fontCatalogProvider).resolve(bebasId), FontCatalog.importedFamilyOf(bebasId));
    await leave(tester);
  });

  testWidgets('a library font that fails to load counts as missing; importing it again reloads it', (tester) async {
    final w = FontWorld();
    await w.seed('BebasNeue-Regular.ttf');
    w.registrar.fail = true;
    final (h, id) = await pumpEditorUsing(tester, w, bebasId);
    final c = h.containerOf(tester);
    expect(loadStateIn(c, bebasId), FontLoadState.failed);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsOneWidget);
    expect(c.read(fontCatalogProvider).resolve(bebasId), FontCatalog.instance.fallback.packagedFamily);
    w.registrar.fail = false;
    w.nextPick('Bebas.ttf', bebas);
    await tester.tap(find.byKey(MissingFontsBanner.importKey));
    await settleLibrary(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await settleLibrary(tester);
    expect(find.byKey(fontReminderKey), findsNothing, reason: 'already in the library');
    expect(find.text(FontsStrings.relinked('Bebas Neue')), findsOneWidget);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsNothing);
    expect(c.read(projectFontsProvider(id)).missing, isEmpty);
    expect(c.read(fontCatalogProvider).resolve(bebasId), FontCatalog.importedFamilyOf(bebasId));
    await leave(tester);
  });

  testWidgets('importing another file keeps the banner and says so', (tester) async {
    final w = FontWorld();
    await pumpEditorUsing(tester, w, bebasId);
    w.nextPick('minimal.ttf', fontFixture('minimal.ttf'));
    await tester.tap(find.byKey(MissingFontsBanner.importKey));
    await settleLibrary(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(fontReminderImportKey));
    await settleLibrary(tester);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(FontsStrings.notTheMissingFont), findsOneWidget);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsOneWidget);
    await leave(tester);
  });

  testWidgets('hiding the banner; fonts v2 off shows nothing', (tester) async {
    final w = FontWorld();
    await pumpEditorUsing(tester, w, bebasId);
    await tester.tap(find.byKey(MissingFontsBanner.dismissKey));
    await tester.pump();
    expect(find.byKey(MissingFontsBanner.bannerKey), findsNothing);
    await leave(tester);

    EditorFlags.debugAutoCaptionsOverride = false;
    await pumpEditorUsing(tester, FontWorld(), bebasId);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsNothing);
    await leave(tester);
  });

  testSurfaces('the banner fits', (tester, surface) async {
    await pumpEditorUsing(tester, FontWorld(), bebasId, surface: surface);
    expect(find.byKey(MissingFontsBanner.bannerKey), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    expect(tester.getSize(find.byKey(MissingFontsBanner.dismissKey)).height, greaterThanOrEqualTo(44));
    await leave(tester);
  });

  group('FontLoader', () {
    test('deduplicates, remembers failures until retry, forgets', () async {
      var reads = 0;
      var fail = true;
      final families = <String>[];
      final loader = FontLoader(
        read: (id) async {
          reads++;
          return Uint8List(4);
        },
        register: (bytes, family) async {
          if (fail) throw StateError('x');
          families.add(family);
        },
      );
      addTearDown(loader.dispose);
      expect(await Future.wait([loader.ensureLoaded('usr_a'), loader.ensureLoaded('usr_a')]), [false, false]);
      expect(reads, 1);
      expect(loader.stateOf('usr_a'), FontLoadState.failed);
      expect(await loader.ensureLoaded('usr_a'), isFalse, reason: 'a failure is remembered');
      expect(reads, 1);
      fail = false;
      expect(await loader.retry('usr_a'), isTrue);
      expect(families, [FontCatalog.importedFamilyOf('usr_a')]);
      expect(loader.loaded, {'usr_a'});
      expect(await loader.registerBytes('usr_a', Uint8List(4)), isTrue);
      expect(families, hasLength(1), reason: 'already registered');
      loader.forget('usr_a');
      expect(loader.isLoaded('usr_a'), isFalse);
    });
  });

  group('FontPicks', () {
    test('recent keeps 12, most recent first; bad values read as empty', () async {
      final prefs = EditorPrefs.memory({FontPrefKeys.favourites: 'not json'});
      final picks = FontPicks(prefs);
      expect(picks.favourites, isEmpty);
      for (var i = 0; i < 15; i++) {
        await picks.noteUsed('f$i');
      }
      await picks.noteUsed('f3');
      expect(picks.recent.first, 'f3');
      expect(picks.recent, hasLength(FontPicks.maxRecent));
      await picks.toggleFavourite('a');
      await picks.toggleFavourite('b');
      await picks.toggleFavourite('a');
      expect(picks.favourites, ['b']);
      await picks.forget('b');
      expect(prefs.readString(FontPrefKeys.favourites), isNull);
    });
  });

  test('without a wired library everything is off and the catalog is the bundled one', () {
    final c = ProviderContainer(overrides: [editorPrefsProvider.overrideWithValue(EditorPrefs.memory())]);
    addTearDown(c.dispose);
    expect(c.read(fontLibraryControllerProvider).available, isFalse);
    expect(identical(c.read(fontCatalogProvider), FontCatalog.instance), isTrue);
    expect(c.read(fontImportEnvironmentProvider), isNull);
  });
}
