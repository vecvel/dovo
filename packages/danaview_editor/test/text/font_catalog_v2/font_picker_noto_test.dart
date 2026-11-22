// OWNER: AIS-22
//
// The font picker (UX-30, picker v2 is AIS-25) offers the bundled Noto families of FontCatalog v2
// after the curated ones; the longer list stays within the owner UI rules at every surface
// (280–1280 px, text scale 0.85–1.35) and a Noto pick reports its id.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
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

void main() {
  testWidgets('the Noto families follow the curated ones and report their ids', (tester) async {
    final picks = <String>[];
    await pump(tester, const EditorSurface(Size(390, 3200)), picks: picks);
    for (final f in [...contentFontFamilies, ...notoFontFamilies]) {
      expect(find.byKey(FontPicker.rowKey(f.id)), findsOneWidget, reason: f.id);
    }
    final lastCurated = tester.getTopLeft(find.byKey(FontPicker.rowKey('jetbrains'))).dy;
    expect(tester.getTopLeft(find.byKey(FontPicker.rowKey('noto-sans-arabic'))).dy, greaterThan(lastCurated));
    await tester.tap(find.byKey(FontPicker.rowKey('noto-sans-thai')));
    await tester.pump();
    expect(picks, ['noto-sans-thai']);
    expectOwnerUiRules(tester);
  });

  testSurfaces('no overflow, owner UI rules', (tester, surface) async {
    await pump(tester, surface);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
  });
}
