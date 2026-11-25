// The docked panel at the bottom edge: the home indicator's space scrolls with the body instead of
// sitting as a fixed band under it, and it replaces the bottom padding instead of adding to it.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const double _indicator = 34;
const double _height = 874;

Future<void> _pump(WidgetTester tester, Widget panel, {double bottom = _indicator}) async {
  tester.view.physicalSize = const Size(402, _height);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = FakeViewPadding(top: 62, bottom: bottom);
  tester.view.viewPadding = FakeViewPadding(top: 62, bottom: bottom);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: DovoTheme.darkTheme,
    home: Stack(children: [Positioned(left: 0, right: 0, bottom: 0, child: panel)]),
  ));
  await tester.pumpAndSettle();
}

Widget _rows() => Column(children: [for (var i = 0; i < 30; i++) SizedBox(height: 44, child: Text('row $i'))]);

void main() {
  testWidgets('a scrolling body runs to the bottom edge with the inset as scroll padding, once', (tester) async {
    await _pump(tester, DovoDockedPanel(child: _rows()));
    final scroll = find.descendant(of: find.byType(DovoDockedPanel), matching: find.byType(SingleChildScrollView));
    expect(tester.getRect(scroll).bottom, _height, reason: 'no fixed band under the body');
    expect((tester.widget<SingleChildScrollView>(scroll).padding! as EdgeInsets).bottom, _indicator,
        reason: 'the larger of the 16 padding and the indicator, not their sum');
  });

  testWidgets('without a home indicator the body keeps its bottom padding', (tester) async {
    await _pump(tester, DovoDockedPanel(child: _rows()), bottom: 0);
    final scroll = find.descendant(of: find.byType(DovoDockedPanel), matching: find.byType(SingleChildScrollView));
    expect((tester.widget<SingleChildScrollView>(scroll).padding! as EdgeInsets).bottom, 16);
  });

  testWidgets('a body that scrolls itself reaches the edge and reads the inset from MediaQuery', (tester) async {
    late double inset;
    await _pump(
      tester,
      DovoDockedPanel(
        scrollable: false,
        padding: EdgeInsets.zero,
        child: Builder(builder: (context) {
          inset = MediaQuery.paddingOf(context).bottom;
          return ListView(padding: EdgeInsets.only(bottom: inset), children: [_rows()]);
        }),
      ),
    );
    expect(inset, _indicator);
    expect(tester.getRect(find.byType(ListView)).bottom, _height);
  });
}
