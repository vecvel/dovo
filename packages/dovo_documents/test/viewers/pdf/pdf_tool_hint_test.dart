// The hint under a PDF tool's strip keeps the strip's own side space, so it lines up with the
// strip on every width (owner 2026-12-03: no extra padding of its own).
import 'package:dovo_documents/src/viewers/pdf/pdf_tool_palette.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  for (final gutter in [16.0, 24.0, 32.0]) {
    testWidgets('the hint sits inside a $gutter pt gutter, like the strip', (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: DovoTheme.darkTheme,
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: PdfToolRows(gutter: gutter, hint: 'Tap where the signature goes'),
          ),
        ),
      ));
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final hint = tester.getRect(find.byType(PdfToolHint));
      final text = tester.getRect(find.descendant(of: find.byType(PdfToolHint), matching: find.byType(Text)));
      expect(text.left - hint.left, gutter);
      expect(hint.right - text.right, gutter);
      expect(hint.width, screen.width);
    });
  }
}
