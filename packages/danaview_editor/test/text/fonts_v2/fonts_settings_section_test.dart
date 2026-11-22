// OWNER: AIS-25
//
// Settings › Video editor › Fonts (AI_STUDIO_PLAN U16, D-61): nothing while the library is
// unavailable, the empty state, rows with usage counted from every project's refs.json, rename
// (display name only), delete that warns with the usage count ("Used in 2 projects. Captions using
// it will show in Figtree.") and also forgets the favourite, and the 280 px @1.35 matrix.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart';
import 'package:danaview_editor/src/app/editor_prefs.dart';
import 'package:danaview_editor/src/app/strings/fonts_strings.dart';
import 'package:danaview_editor/src/editor/text/font_library_controller.dart';
import 'package:danaview_editor/src/settings/fonts_settings_section.dart';
import 'package:danaview_editor_core/store.dart' show LibraryFont;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../support/support.dart';
import 'fonts_v2_support.dart';

Future<void> pumpSection(WidgetTester tester, FontWorld w, {EditorSurface surface = const EditorSurface(Size(390, 1600)), EditorPrefs? prefs}) async {
  final harness = EditorTestHarness(prefs: prefs, overrides: w.overrides);
  await harness.pumpApp(
    tester,
    DefaultTextStyle(
      style: DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family),
      child: ColoredBox(
        color: DanaviewColors.background,
        child: SingleChildScrollView(padding: const EdgeInsets.all(16), child: const FontsSettingsSection()),
      ),
    ),
    surface: surface,
  );
  await settleLibrary(tester);
}

Future<void> tapKey(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.pump();
  await tester.tap(find.byKey(key));
  await settleLibrary(tester);
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> tapButton(WidgetTester tester, String label) async {
  await tester.tap(find.widgetWithText(DanaviewButton, label).last);
  await settleLibrary(tester);
  await tester.pump(const Duration(milliseconds: 400));
  await settleLibrary(tester);
}

void main() {
  setUp(enableFontsV2);

  testWidgets('fonts v2 off or no library: the section renders nothing', (tester) async {
    EditorFlags.debugAutoCaptionsOverride = false;
    await pumpSection(tester, FontWorld());
    expect(find.byKey(FontsSettingsSection.sectionKey), findsNothing);
  });

  testWidgets('empty library: the empty note and Import font…', (tester) async {
    await pumpSection(tester, FontWorld());
    expect(find.byKey(FontsSettingsSection.sectionKey), findsOneWidget);
    expect(find.text(FontsStrings.settingsEmpty), findsOneWidget);
    expect(find.text(FontsStrings.librarySummary(0)), findsOneWidget);
    expect(find.byKey(FontsSettingsSection.importKey), findsOneWidget);
    expectOwnerUiRules(tester);
  });

  testWidgets('rows show the name in the font and the usage; rename changes the display name', (tester) async {
    final w = FontWorld();
    final font = await w.seed('BebasNeue-Regular.ttf', displayName: 'Bebas');
    w
      ..projectUsing('pr_a', {font.id})
      ..projectUsing('pr_b', {font.id});
    await pumpSection(tester, w);
    final row = find.byKey(FontsSettingsSection.rowKey(font.id));
    expect(row, findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('Bebas')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.textContaining(FontsStrings.usedIn(2))), findsOneWidget);
    expect(find.text(FontsStrings.librarySummary(1)), findsOneWidget);
    expect(registered(w.registrar, font.id), isTrue, reason: 'the name is drawn in the font');

    await tapKey(tester, FontsSettingsSection.renameKey(font.id));
    expect(find.text(FontsStrings.renameTitle), findsOneWidget);
    await tester.enterText(find.byType(EditableText).last, '  Poster   Title ');
    await tester.pump();
    await tapButton(tester, FontsStrings.rename);
    expect(find.descendant(of: row, matching: find.text('Poster Title')), findsOneWidget);
    expect((await w.store.byId(font.id))!.displayName, 'Poster Title');
    expect(font.id, (await w.store.byId(font.id))!.id, reason: 'rename never changes the id');
  });

  testWidgets('delete warns with the usage count, deletes, and forgets the favourite', (tester) async {
    final w = FontWorld();
    final font = await w.seed('BebasNeue-Regular.ttf', displayName: 'Bebas');
    final keep = await w.seed('minimal.ttf', displayName: 'Mini');
    w
      ..projectUsing('pr_a', {font.id})
      ..projectUsing('pr_b', {font.id, keep.id});
    final prefs = EditorPrefs.memory({FontPrefKeys.favourites: '["${font.id}","lora"]', FontPrefKeys.recent: '["${font.id}"]'});
    await pumpSection(tester, w, prefs: prefs);

    await tapKey(tester, FontsSettingsSection.deleteKey(font.id));
    expect(find.text(FontsStrings.deleteTitle('Bebas')), findsOneWidget);
    expect(find.text('Used in 2 projects. Captions using it will show in the app’s default font.'), findsOneWidget);
    await tapButton(tester, FontsStrings.cancel);
    expect((await w.store.list()).map((f) => f.id), [font.id, keep.id], reason: 'Cancel keeps it');

    await tapKey(tester, FontsSettingsSection.deleteKey(font.id));
    await tapButton(tester, FontsStrings.delete);
    expect((await w.store.list()).map((f) => f.id), [keep.id]);
    expect(find.byKey(FontsSettingsSection.rowKey(font.id)), findsNothing);
    expect(prefs.readString(FontPrefKeys.favourites), '["lora"]');
    expect(prefs.readString(FontPrefKeys.recent), isNull);
    expect(find.text(FontsStrings.deleted('Bebas')), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('an unused font: delete says so', (tester) async {
    final w = FontWorld();
    final LibraryFont font = await w.seed('minimal.ttf', displayName: 'Mini');
    await pumpSection(tester, w);
    expect(find.textContaining(FontsStrings.usedIn(0)), findsOneWidget);
    await tapKey(tester, FontsSettingsSection.deleteKey(font.id));
    expect(find.text(FontsStrings.deleteMessage(0)), findsOneWidget);
    await tapButton(tester, FontsStrings.cancel);
  });

  testSurfaces('matrix: no overflow, owner UI rules, targets', (tester, surface) async {
    final w = FontWorld();
    final a = await w.seed('BebasNeue-Regular.ttf', displayName: 'A rather long imported font display name here');
    await w.seed('minimal.ttf');
    await w.seed('restricted.ttf');
    w.projectUsing('pr_a', {a.id});
    await pumpSection(tester, w, surface: surface);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    expect(tester.getSize(find.byKey(FontsSettingsSection.deleteKey(a.id))).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(find.byKey(FontsSettingsSection.renameKey(a.id))).width, greaterThanOrEqualTo(44));
  });
}
