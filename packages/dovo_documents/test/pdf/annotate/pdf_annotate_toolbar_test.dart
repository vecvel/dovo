// The annotate tool bar (option M2): tool tabs with the red line, one strip of actions and colours,
// the hint under it, and "+" adding any colour that every colour row then offers.

import 'package:dovo_documents/dovo_documents.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<PdfAnnotateModel> _pump(WidgetTester tester, {PdfColorMemory? colors, PdfAnnotateTool tool = PdfAnnotateTool.pen}) async {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final model = PdfAnnotateModel()..tool = tool;
  await tester.pumpWidget(MaterialApp(
    theme: DovoTheme.darkTheme,
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: ListenableBuilder(
          listenable: model,
          builder: (context, _) => PdfAnnotateToolbar(
            model: model,
            hasTextSelection: false,
            onMarkup: (_) {},
            onDeleteSelected: () {},
            onEditSelected: () {},
            colors: colors,
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return model;
}

Finder _key(String k) => find.byKey(ValueKey(k));

void main() {
  testWidgets('the active tool is a tab over the red line; the others have none', (tester) async {
    final model = await _pump(tester);
    PdfTabLine line(String tool) => tester.widget<PdfTabLine>(find.descendant(of: _key('pdf-annotate-tool-$tool'), matching: find.byType(PdfTabLine)));
    expect(line('pen').selected, isTrue);
    expect(line('select').selected, isFalse);
    await tester.tap(_key('pdf-annotate-tool-text'));
    await tester.pumpAndSettle();
    expect(model.tool, PdfAnnotateTool.text);
    expect(line('text').selected, isTrue);
    expect(line('pen').selected, isFalse);
  });

  testWidgets('select: the actions and colours share one strip, the hint sits under it', (tester) async {
    await _pump(tester, tool: PdfAnnotateTool.select);
    final strip = _key('pdf-annotate-strip');
    for (final k in ['pdf-annotate-highlight', 'pdf-annotate-markup-color-ffffd60a', 'pdf-annotate-markup-color-add']) {
      expect(find.descendant(of: strip, matching: _key(k)), findsOneWidget, reason: k);
    }
    expect(tester.getTopLeft(find.text('Select text to mark it')).dy, greaterThan(tester.getBottomLeft(strip).dy - 1));
    expect(find.descendant(of: strip, matching: find.byType(SingleChildScrollView)), findsOneWidget, reason: 'it scrolls when wider than the screen');
  });

  testWidgets('"+" adds a colour: every row offers it after the built-in ones and it is chosen', (tester) async {
    final colors = PdfColorMemory()..add(0xFF7A3FF2);
    final model = await _pump(tester, colors: colors);
    expect(_key('pdf-annotate-pen-color-ff7a3ff2'), findsOneWidget, reason: 'an added colour is offered');
    await tester.tap(_key('pdf-annotate-pen-color-ff7a3ff2'));
    await tester.pumpAndSettle();
    expect(model.penColor, 0xFF7A3FF2);

    // The strip runs past the screen: "+" is reached by scrolling it.
    await tester.ensureVisible(_key('pdf-annotate-pen-color-add'));
    await tester.pumpAndSettle();
    await tester.tap(_key('pdf-annotate-pen-color-add'));
    await tester.pumpAndSettle();
    expect(find.text('Custom colour'), findsWidgets, reason: 'the picker sheet');
    await tester.tap(_key('pdf-color-use'));
    await tester.pumpAndSettle();
    expect(colors.colors.first, 0xFF7A3FF2, reason: 'the picked colour (starting from the current one) is kept first');

    model.tool = PdfAnnotateTool.text;
    await tester.pumpAndSettle();
    expect(_key('pdf-annotate-text-color-ff7a3ff2'), findsOneWidget, reason: 'the text colours offer it too');
  });

  testWidgets('spacing: 12 from the tabs line to what is drawn, 8 to the hint, the first circle on the gutter', (tester) async {
    await _pump(tester, tool: PdfAnnotateTool.select);
    final line = tester.getBottomLeft(find.byType(PdfToolTabs)).dy;
    // The first item is Highlight: a 34 pt toolbar circle in its 44 pt target.
    final highlight = tester.getRect(_key('pdf-annotate-highlight'));
    final drawnTop = highlight.top + (highlight.height - 34) / 2;
    expect(drawnTop - line, closeTo(pdfToolRowGap, 0.5));
    expect(highlight.left + (highlight.width - 34) / 2, closeTo(DovoSpacing.pageGutter(402), 0.5));
    final hintTop = tester.getTopLeft(find.text('Select text to mark it')).dy;
    final drawnBottom = highlight.bottom - (highlight.height - 34) / 2;
    expect(hintTop - drawnBottom, closeTo(pdfToolHintGap, 0.5));
  });

  testWidgets('eraser: the hint alone sits 12 under the tabs line', (tester) async {
    await _pump(tester, tool: PdfAnnotateTool.eraser);
    final line = tester.getBottomLeft(find.byType(PdfToolTabs)).dy;
    expect(tester.getTopLeft(find.text('Tap a mark to remove it')).dy - line, closeTo(pdfToolRowGap, 0.5));
  });
}
