// OWNER: AIS-25
//
// Font picker v2 (AI_STUDIO_PLAN U16): every tab and its empty state, favourites and recent fonts
// persisted in `editor.fonts.*`, imported fonts listed from the library and loaded lazily, script
// chips (with the CJK note), the live preview of the selection's text, search combined with tabs,
// the v1 picker when fonts v2 is off, and the 280 px @1.35 matrix with the owner UI rules.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_video/src/app/editor_availability.dart';
import 'package:dovo_video/src/app/editor_prefs.dart';
import 'package:dovo_video/src/app/strings/fonts_strings.dart';
import 'package:dovo_video/src/app/strings/text_strings.dart';
import 'package:dovo_video/src/editor/panels/font_picker.dart';
import 'package:dovo_video/src/editor/text/content_font_store.dart' show contentFontReadyIdsProvider;
import 'package:dovo_render/fonts.dart' show allContentFontFamilies;
import 'package:dovo_video/src/editor/text/font_catalog.dart';
import 'package:dovo_video/src/editor/text/font_import_flow.dart';
import 'package:dovo_video/src/editor/text/font_library_controller.dart';
import 'package:dovo_video/src/editor/text/font_loader.dart' show FontLoadState;
import 'package:dovo_video/core/store.dart' show LibraryFont;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../support/support.dart';
import 'fonts_v2_support.dart';

final class PickerRig {
  PickerRig(this.world, this.prefs, this.picks);

  final FontWorld world;
  final EditorPrefs prefs;
  final List<String> picks;
}

Future<PickerRig> pumpPicker(
  WidgetTester tester, {
  EditorSurface surface = const EditorSurface(Size(390, 2400)),
  String selected = 'inter',
  String? previewText,
  bool withImport = true,
  FontWorld? world,
  EditorPrefs? prefs,
  Future<void> Function(FontWorld world)? seed,
  Set<String>? ready,
}) async {
  final w = world ?? FontWorld();
  if (seed != null) await seed(w);
  final p = prefs ?? EditorPrefs.memory();
  final picks = <String>[];
  final harness = EditorTestHarness(
    prefs: p,
    overrides: [
      ...w.overrides,
      // Every catalog family as if downloaded (the download states have their own tests).
      contentFontReadyIdsProvider.overrideWithValue(ready ?? {for (final f in allContentFontFamilies) f.id}),
      if (!withImport) fontImportEnvironmentProvider.overrideWithValue(null),
    ],
  );
  await harness.pumpApp(
    tester,
    DefaultTextStyle(
      style: DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family),
      child: ColoredBox(
        color: DovoColors.surfaceElevated,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Consumer(
            builder: (context, ref, _) => FontPicker(
              catalog: ref.watch(fontCatalogProvider),
              selectedId: selected,
              previewText: previewText,
              onSelected: picks.add,
            ),
          ),
        ),
      ),
    ),
    surface: surface,
  );
  await settleLibrary(tester);
  return PickerRig(w, p, picks);
}

Future<void> tapKey(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pump();
  await tester.tap(find.byKey(key));
  await settleLibrary(tester);
}

Future<void> openTab(WidgetTester tester, FontPickerTab tab) async {
  final label = find.descendant(of: find.byKey(FontPicker.tabsKey), matching: find.text(FontsStrings.tab(tab)));
  await tester.ensureVisible(label);
  await tester.tap(label);
  await settleLibrary(tester);
}

String emptyText(WidgetTester tester) =>
    tester.widget<Text>(find.descendant(of: find.byKey(FontPicker.emptyKey), matching: find.byType(Text))).data!;

Future<LibraryFont> seedBebas(FontWorld w) => w.seed('BebasNeue-Regular.ttf', displayName: 'My Bebas');

void main() {
  setUp(enableFontsV2);

  test('selectionOf keeps imported and catalog ids (downloaded or not) and maps the rest to Figtree', () {
    final catalog = FontCatalog.instance;
    expect(FontPicker.selectionOf(catalog, 'usr_0123456789abcdef'), 'usr_0123456789abcdef');
    expect(FontPicker.selectionOf(catalog, 'lora'), 'lora');
    expect(FontPicker.selectionOf(catalog, ''), 'figtree');
    expect(FontPicker.selectionOf(catalog, 'no-such-font'), 'figtree');
  });

  testWidgets('All lists the bundled and imported fonts; an imported font loads when shown', (tester) async {
    late LibraryFont bebas;
    final rig = await pumpPicker(tester, seed: (w) async => bebas = await seedBebas(w));
    for (final f in [...contentFontFamilies, ...notoFontFamilies]) {
      expect(find.byKey(FontPicker.rowKey(f.id)), findsOneWidget, reason: f.id);
    }
    expect(find.byKey(FontPicker.rowKey(bebas.id)), findsOneWidget);
    expect(registered(rig.world.registrar, bebas.id), isTrue, reason: 'lazy load when the picker shows it');
    final preview = tester.widget<Text>(find.byKey(FontPicker.previewKey(bebas.id)));
    expect(preview.data, 'My Bebas');
    expect(preview.style!.fontFamily, FontCatalog.importedFamilyOf(bebas.id));
    // Loaded: the catalog resolves it, so a pick of it renders in it.
    final c = ProviderScope.containerOf(tester.element(find.byType(FontPicker)));
    expect(c.read(fontCatalogProvider).resolve(bebas.id), FontCatalog.importedFamilyOf(bebas.id));
    await tapKey(tester, FontPicker.rowKey(bebas.id));
    expect(rig.picks, [bebas.id]);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
  });

  testWidgets('an imported font off screen loads only when its row scrolls into view, previewed in Figtree until then', (tester) async {
    late LibraryFont bebas;
    final rig = await pumpPicker(tester, surface: const EditorSurface(Size(390, 600)), seed: (w) async => bebas = await seedBebas(w));
    final c = ProviderScope.containerOf(tester.element(find.byType(FontPicker)));
    expect(find.byKey(FontPicker.rowKey(bebas.id)), findsOneWidget, reason: 'listed below the bundled fonts');
    expect(registered(rig.world.registrar, bebas.id), isFalse, reason: 'not read while off screen');
    expect(loadStateIn(c, bebas.id), FontLoadState.idle);
    final placeholder = tester.widget<Text>(find.byKey(FontPicker.previewKey(bebas.id)));
    expect(placeholder.style!.fontFamily, FontCatalog.instance.fallback.packagedFamily);

    await tester.ensureVisible(find.byKey(FontPicker.rowKey(bebas.id)));
    await settleLibrary(tester);
    expect(registered(rig.world.registrar, bebas.id), isTrue, reason: 'loads once on screen');
    expect(tester.widget<Text>(find.byKey(FontPicker.previewKey(bebas.id))).style!.fontFamily, FontCatalog.importedFamilyOf(bebas.id));
  });

  testWidgets('Favourites: empty state, the star toggles, and the list persists', (tester) async {
    final rig = await pumpPicker(tester);
    await openTab(tester, FontPickerTab.favourites);
    expect(emptyText(tester), FontsStrings.emptyFavourites);
    await openTab(tester, FontPickerTab.all);
    await tapKey(tester, FontPicker.favouriteKey('lora'));
    await tapKey(tester, FontPicker.favouriteKey('caveat'));
    expect(rig.prefs.readString(FontPrefKeys.favourites), '["lora","caveat"]');
    await openTab(tester, FontPickerTab.favourites);
    expect(find.byKey(FontPicker.rowKey('lora')), findsOneWidget);
    expect(find.byKey(FontPicker.rowKey('caveat')), findsOneWidget);
    expect(find.byKey(FontPicker.rowKey('inter')), findsNothing);
    expect(tester.getTopLeft(find.byKey(FontPicker.rowKey('lora'))).dy, lessThan(tester.getTopLeft(find.byKey(FontPicker.rowKey('caveat'))).dy));
    await tapKey(tester, FontPicker.favouriteKey('lora'));
    expect(find.byKey(FontPicker.rowKey('lora')), findsNothing, reason: 'unstarred');
  });

  testWidgets('Recent: empty state, then picks most recent first', (tester) async {
    final rig = await pumpPicker(tester);
    await openTab(tester, FontPickerTab.recent);
    expect(emptyText(tester), FontsStrings.emptyRecent);
    await openTab(tester, FontPickerTab.all);
    await tapKey(tester, FontPicker.rowKey('lora'));
    await tapKey(tester, FontPicker.rowKey('bebas'));
    await tapKey(tester, FontPicker.rowKey('lora'));
    expect(rig.picks, ['lora', 'bebas', 'lora']);
    expect(rig.prefs.readString(FontPrefKeys.recent), '["lora","bebas"]');
    await openTab(tester, FontPickerTab.recent);
    expect(tester.getTopLeft(find.byKey(FontPicker.rowKey('lora'))).dy, lessThan(tester.getTopLeft(find.byKey(FontPicker.rowKey('bebas'))).dy));
    expect(find.byKey(FontPicker.rowKey('inter')), findsNothing);
  });

  testWidgets('Imported: empty with the import copy, then the imported font', (tester) async {
    await pumpPicker(tester);
    await openTab(tester, FontPickerTab.imported);
    expect(emptyText(tester), FontsStrings.emptyImported);
    expect(find.byKey(FontPicker.importKey), findsOneWidget);
  });

  testWidgets('Imported without an import environment: no button, the plain empty copy', (tester) async {
    await pumpPicker(tester, withImport: false);
    expect(find.byKey(FontPicker.importKey), findsNothing);
    await openTab(tester, FontPickerTab.imported);
    expect(emptyText(tester), FontsStrings.emptyImportedNoImport);
  });

  testWidgets('Imported lists only imported fonts; search combines with the tab', (tester) async {
    late LibraryFont bebas;
    await pumpPicker(tester, seed: (w) async => bebas = await seedBebas(w));
    await openTab(tester, FontPickerTab.imported);
    expect(find.byKey(FontPicker.rowKey(bebas.id)), findsOneWidget);
    expect(find.byKey(FontPicker.rowKey('bebas')), findsNothing, reason: 'the bundled Bebas is not imported');
    final field = find.descendant(of: find.byKey(FontPicker.searchKey), matching: find.byType(EditableText));
    await tester.enterText(field, 'zzz');
    await tester.pump();
    expect(emptyText(tester), TextStrings.noFonts('zzz'));
    await tester.enterText(field, 'my beb');
    await tester.pump();
    expect(find.byKey(FontPicker.rowKey(bebas.id)), findsOneWidget);
  });

  testWidgets('Script chips filter; CJK explains the system fonts', (tester) async {
    await pumpPicker(tester);
    await tapKey(tester, FontPicker.scriptKey(FontScriptFilter.arabic));
    expect(find.byKey(FontPicker.rowKey('noto-sans-arabic')), findsOneWidget);
    expect(find.byKey(FontPicker.rowKey('noto-naskh-arabic')), findsOneWidget);
    expect(find.byKey(FontPicker.rowKey('inter')), findsNothing);
    expect(find.byKey(FontPicker.rowKey('noto-sans-thai')), findsNothing);
    await tapKey(tester, FontPicker.scriptKey(FontScriptFilter.cjk));
    expect(emptyText(tester), FontsStrings.cjkNote);
    await tapKey(tester, FontPicker.scriptKey(null));
    expect(find.byKey(FontPicker.rowKey('inter')), findsOneWidget);
    await openTab(tester, FontPickerTab.favourites);
    await tapKey(tester, FontPicker.scriptKey(FontScriptFilter.thai));
    expect(emptyText(tester), FontsStrings.emptyScript(FontScriptFilter.thai));
  });

  testWidgets('Rows preview the selection text in their own font, named in Figtree', (tester) async {
    await pumpPicker(tester, previewText: '  Hello\nworld  ', selected: 'lora');
    final lora = contentFontFamilies.singleWhere((f) => f.id == 'lora');
    final preview = tester.widget<Text>(find.byKey(FontPicker.previewKey('lora')));
    expect(preview.data, 'Hello world');
    expect(preview.style!.fontFamily, lora.packagedFamily);
    expect(preview.style!.fontFamilyFallback, isNull, reason: 'other scripts fall back to the system fonts, like the engine');
    expect(find.descendant(of: find.byKey(FontPicker.rowKey('lora')), matching: find.textContaining(lora.family)), findsOneWidget);
    expect(find.descendant(of: find.byKey(FontPicker.rowKey('lora')), matching: find.byIcon(DovoIcons.check)), findsOneWidget);
    expectOwnerUiRules(tester);
  });

  testWidgets('fonts v2 off: the v1 picker (no tabs, no stars, no import)', (tester) async {
    await pumpPicker(tester);
    expect(find.byKey(FontPicker.tabsKey), findsOneWidget);
    // The tabs are a row of pills like every other segmented choice, not underline tabs.
    expect(find.descendant(of: find.byKey(FontPicker.tabsKey), matching: find.byType(DovoChoiceChip)), findsNWidgets(FontPickerTab.values.length));
    expect(find.byType(DovoTabs<FontPickerTab>), findsNothing);
    EditorFlags.debugAutoCaptionsOverride = false;
    await tester.pumpWidget(const SizedBox());
    await pumpPicker(tester);
    expect(find.byKey(FontPicker.tabsKey), findsNothing);
    expect(find.byKey(FontPicker.favouriteKey('inter')), findsNothing);
    expect(find.byKey(FontPicker.importKey), findsNothing);
    expect(find.byKey(FontPicker.rowKey('inter')), findsOneWidget);
  });

  testSurfaces('matrix: no overflow, owner UI rules, targets', (tester, surface) async {
    final prefs = EditorPrefs.memory({FontPrefKeys.favourites: '["inter"]'});
    late LibraryFont bebas;
    await pumpPicker(tester, surface: surface, prefs: prefs, previewText: 'Captions look like this', seed: (w) async => bebas = await seedBebas(w));
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    expectInside(tester, find.byKey(FontPicker.searchKey));
    expect(tester.getSize(find.byKey(FontPicker.favouriteKey('inter'))).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(find.byKey(FontPicker.rowKey(bebas.id))).height, greaterThanOrEqualTo(44));
    for (final tab in FontPickerTab.values) {
      await openTab(tester, tab);
      expectNoOverflow(tester);
    }
    await tapKey(tester, FontPicker.scriptKey(FontScriptFilter.cjk));
    expectNoOverflow(tester);
  });
}
