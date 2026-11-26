// Sheets (owner 2026-11-23): the home indicator's space scrolls with the content instead of sitting
// as a fixed band under it, and the header shows the shared bar line once the content scrolls.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const double _indicator = 34;

Future<BuildContext> _pumpHost(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = const FakeViewPadding(top: 62, bottom: _indicator);
  tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: _indicator);
  addTearDown(tester.view.reset);
  late BuildContext host;
  await tester.pumpWidget(MaterialApp(
    theme: DovoTheme.darkTheme,
    home: Builder(builder: (context) {
      host = context;
      return const SizedBox.expand();
    }),
  ));
  return host;
}

Widget _rows() => Column(children: [for (var i = 0; i < 60; i++) SizedBox(height: 44, child: Text('row $i'))]);

BorderSide _headerLine(WidgetTester tester) {
  final edge = find.ancestor(of: find.byType(DovoSheetHeader).first, matching: find.byType(DovoBarEdge));
  final header = find.descendant(of: find.byType(DovoBarEdge), matching: find.byType(DecoratedBox)).first;
  expect(edge, findsNothing, reason: 'the line is inside the header');
  final box = tester.widget<DecoratedBox>(header);
  return ((box.decoration as BoxDecoration).border! as Border).bottom;
}

void main() {
  testWidgets('a scrolling sheet runs its content to the bottom edge; the inset scrolls with it', (tester) async {
    final context = await _pumpHost(tester);
    showDovoSheet<void>(context, title: 'Options', builder: (_) => _rows());
    await tester.pumpAndSettle();
    final scroll = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView));
    expect((scroll.padding! as EdgeInsets).bottom, _indicator, reason: 'the inset is scroll padding, once: not added to the 16');
    final view = tester.getRect(find.byType(SingleChildScrollView));
    expect(view.bottom, 874, reason: 'no fixed band under the scrolling content');
  });

  testWidgets('a sheet with its own scroll view reads the inset from dovoSheetBottomInset', (tester) async {
    final context = await _pumpHost(tester);
    late double inset;
    showDovoSheet<void>(
      context,
      title: 'Queue',
      isScrollControlled: false,
      padding: EdgeInsets.zero,
      builder: (context) {
        inset = dovoSheetBottomInset(context);
        return ListView(shrinkWrap: true, padding: EdgeInsets.only(bottom: inset), children: [_rows()]);
      },
    );
    await tester.pumpAndSettle();
    expect(inset, _indicator);
    expect(tester.getRect(find.byType(ListView)).bottom, 874);
  });

  testWidgets('without a home indicator the sheet keeps its own bottom padding', (tester) async {
    final context = await _pumpHost(tester);
    tester.view.padding = const FakeViewPadding(top: 62);
    tester.view.viewPadding = const FakeViewPadding(top: 62);
    await tester.pump();
    showDovoSheet<void>(context, title: 'Options', builder: (_) => _rows());
    await tester.pumpAndSettle();
    final scroll = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView));
    expect((scroll.padding! as EdgeInsets).bottom, 16);
  });

  testWidgets('a sheet with its own scroll view and bottom padding gets the larger of the two, nothing fixed', (tester) async {
    final context = await _pumpHost(tester);
    late double inset;
    showDovoSheet<void>(
      context,
      title: 'Queue',
      isScrollControlled: false,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 48),
      builder: (context) {
        inset = dovoSheetBottomInset(context);
        return ListView(shrinkWrap: true, padding: EdgeInsets.only(bottom: inset), children: [_rows()]);
      },
    );
    await tester.pumpAndSettle();
    expect(inset, 48);
    expect(tester.getRect(find.byType(ListView)).bottom, 874, reason: 'no fixed band under the list');
  });

  testWidgets('the header always shows the bar line, at the top and scrolled', (tester) async {
    final context = await _pumpHost(tester);
    showDovoSheet<void>(context, title: 'Options', builder: (_) => _rows());
    await tester.pumpAndSettle();
    expect(_headerLine(tester).color, DovoColors.barSeparator, reason: 'shown at the top');
    expect(_headerLine(tester).width, DovoBorders.width);
    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(_headerLine(tester).color, DovoColors.barSeparator);
  });

  testWidgets('a header the content draws runs over the content padding, edge to edge', (tester) async {
    final context = await _pumpHost(tester);
    showDovoSheet<void>(context, builder: (_) => Column(children: [const DovoSheetHeader(title: 'Markers'), _rows()]));
    await tester.pumpAndSettle();
    final sheet = tester.getRect(find.byType(DovoSheetHeader));
    final bar = tester.getRect(find.descendant(of: find.byType(DovoSheetHeader), matching: find.byType(DovoBarEdge)));
    expect(bar.width, sheet.width + 32, reason: 'widened over the 16 pt padding on both sides');
    expect(tester.getTopLeft(find.text('Markers')).dx, bar.left + 16, reason: 'the title keeps the 16 pt content edge');
  });
}
