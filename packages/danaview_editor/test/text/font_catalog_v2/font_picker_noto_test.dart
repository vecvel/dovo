// OWNER: AIS-22
//
// The v1 font picker (UX-30) is unchanged by FontCatalog v2: it lists the ten curated families of
// 1.1 and none of the bundled Noto families, with the rich-subtitles flag off or on (outside the
// editor's ProviderScope the v1 picker is shown either way), and stays within the owner UI rules
// at every surface (280–1280 px, text scale 0.85–1.35). Picker v2 lists the Noto families; its
// expectations live in AIS-25's test/text/fonts_v2/font_picker_v2_test.dart.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/editor/panels/font_picker.dart';
import 'package:danaview_editor/src/editor/text/font_catalog.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../support/support.dart';

Future<void> pump(WidgetTester tester, EditorSurface surface, {List<String>? picks}) async {
  applySurface(tester, surface);
  await tester.pumpWidget(surfaceApp(
    surface,
    DefaultTextStyle(
      style: DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family),
      child: ColoredBox(
        color: DanaviewColors.surfaceElevated,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: FontPicker(catalog: FontCatalog.instance, selectedId: 'figtree', onSelected: (id) => picks?.add(id)),
        ),
      ),
    ),
  ));
  await tester.pump();
}

void expectCuratedOnly() {
  for (final f in contentFontFamilies) {
    expect(find.byKey(FontPicker.rowKey(f.id)), findsOneWidget, reason: f.id);
  }
  for (final f in notoFontFamilies) {
    expect(find.byKey(FontPicker.rowKey(f.id)), findsNothing, reason: f.id);
  }
}

void main() {
  tearDown(() => EditorFlags.debugAutoCaptionsOverride = null);

  for (final flag in [false, true]) {
    testWidgets('rich subtitles ${flag ? 'on' : 'off'}: the v1 picker lists only the curated families', (tester) async {
      EditorFlags.debugAutoCaptionsOverride = flag;
      final picks = <String>[];
      await pump(tester, const EditorSurface(Size(390, 1600)), picks: picks);
      expectCuratedOnly();
      await tester.enterText(find.byKey(FontPicker.searchKey), 'arabic');
      await tester.pump();
      expect(find.byKey(FontPicker.rowKey('noto-sans-arabic')), findsNothing);
      expect(find.byKey(FontPicker.emptyKey), findsOneWidget);
      await tester.enterText(find.byKey(FontPicker.searchKey), '');
      await tester.pump();
      await tester.tap(find.byKey(FontPicker.rowKey('lora')));
      await tester.pump();
      expect(picks, ['lora']);
      expectOwnerUiRules(tester);
    });
  }

  testSurfaces('no overflow, owner UI rules', (tester, surface) async {
    EditorFlags.debugAutoCaptionsOverride = true;
    await pump(tester, surface);
    expectCuratedOnly();
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
  });
}
