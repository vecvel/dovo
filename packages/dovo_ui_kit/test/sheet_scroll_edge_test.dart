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

  group('the gap under the header line is 12 pt to what is drawn first', () {
    double line(WidgetTester tester) =>
        tester.getBottomLeft(find.descendant(of: find.byType(DovoSheetHeader), matching: find.byType(DovoBarEdge))).dy;

    testWidgets('a card or picker sits 12 pt under the line', (tester) async {
      final context = await _pumpHost(tester);
      showDovoSheet<void>(context, title: 'Custom colour', builder: (_) => Container(key: const ValueKey('card'), height: 120, color: DovoColors.surfaceElevated));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(const ValueKey('card'))).dy - line(tester), closeTo(12, 0.5));
    });

    testWidgets('a row outside a card draws its icon 12 pt under the line', (tester) async {
      final context = await _pumpHost(tester);
      showDovoSheet<void>(
        context,
        title: 'File',
        builder: (_) => const DovoListTile(title: 'Rename', leading: DovoIconTile(DovoIcons.edit, key: ValueKey('icon'))),
      );
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(const ValueKey('icon'))).dy - line(tester), closeTo(12, 1));
    });

    testWidgets('a spacer or padding before the first card is part of the 12 pt, not added to it', (tester) async {
      final context = await _pumpHost(tester);
      showDovoSheet<void>(
        context,
        title: 'Spaced',
        builder: (_) => const Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(height: 20),
          Padding(padding: EdgeInsets.only(top: 6), child: ColoredBox(color: DovoColors.surfaceElevated, child: SizedBox(key: ValueKey('box'), height: 40))),
        ]),
      );
      await tester.pumpAndSettle();
      // A coloured box doesn't paint with a public render object; the walk reaches its sized child.
      expect(tester.getTopLeft(find.byKey(const ValueKey('box'))).dy - line(tester), lessThanOrEqualTo(12 + 26.5));
    });

    testWidgets('a section header first: its title starts 12 pt under the line', (tester) async {
      final context = await _pumpHost(tester);
      showDovoSheet<void>(context, title: 'Sort', builder: (_) => const DovoSectionHeader('Sort by'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Sort by')).dy - line(tester), closeTo(12, 0.5));
    });
  });

  testWidgets('sheet inner MediaQuery clears top padding and max height keeps xs gap below status bar', (tester) async {
    final context = await _pumpHost(tester);
    double? innerTop;
    showDovoSheet<void>(
      context,
      title: 'Move to',
      maxHeightFactor: 1.0,
      builder: (sheetContext) {
        innerTop = MediaQuery.paddingOf(sheetContext).top;
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 1200),
          child: const Text('First item'),
        );
      },
    );
    await tester.pumpAndSettle();
    expect(innerTop, 0);
    // 874 - top(62) - DovoSpacing.xs(4) = 808 -> outer sheet container sits at y = 66.
    final sheetBox = find.byWidgetPredicate(
      (w) => w is ConstrainedBox && w.constraints.maxHeight == 874 - 62 - DovoSpacing.xs,
    );
    expect(tester.getTopLeft(sheetBox).dy, closeTo(62 + DovoSpacing.xs, 1.0));
  });

  testWidgets('sheet inside nested tab-bar Navigator stays below Dynamic Island (both root and nested)', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 62, bottom: _indicator);
    tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: _indicator);
    addTearDown(tester.view.reset);

    late BuildContext nestedContext;
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      home: Scaffold(
        bottomNavigationBar: const SizedBox(height: 83),
        body: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (context) {
              nestedContext = context;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    ));

    // Nested Navigator explicitly requested: height derives from constraints (791), not size.height (874).
    showDovoSheet<void>(
      nestedContext,
      title: 'Nested',
      useRootNavigator: false,
      maxHeightFactor: 1.0,
      builder: (_) => ConstrainedBox(constraints: const BoxConstraints(minHeight: 1200), child: const Text('Nested body')),
    );
    await tester.pumpAndSettle();
    final nestedRect = tester.getRect(find.ancestor(of: find.byType(DovoSheetHeader), matching: find.byType(ClipRSuperellipse)).first);
    expect(nestedRect.top, closeTo(62 + DovoSpacing.xs, 1.0));
    expect(nestedRect.bottom, closeTo(874 - 83, 1.0));
    await tester.tap(find.byIcon(DovoIcons.close));
    await tester.pumpAndSettle();

    // Default (root Navigator): spans over the tab bar down to screen bottom and clears the island.
    showDovoSheet<void>(
      nestedContext,
      title: 'Root',
      maxHeightFactor: 1.0,
      builder: (_) => ConstrainedBox(constraints: const BoxConstraints(minHeight: 1200), child: const Text('Root body')),
    );
    await tester.pumpAndSettle();
    final rootRect = tester.getRect(find.ancestor(of: find.byType(DovoSheetHeader), matching: find.byType(ClipRSuperellipse)).first);
    expect(rootRect.top, closeTo(62 + DovoSpacing.xs, 1.0));
    expect(rootRect.bottom, closeTo(874, 1.0));
  });

  testWidgets('sheet still clears Dynamic Island when ancestor stripped MediaQuery.padding.top', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 62, bottom: _indicator);
    tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: _indicator);
    addTearDown(tester.view.reset);

    late BuildContext strippedContext;
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      builder: (context, child) => MediaQuery.removePadding(context: context, removeTop: true, child: child!),
      home: Builder(builder: (context) {
        strippedContext = context;
        return const SizedBox.expand();
      }),
    ));

    showDovoSheet<void>(
      strippedContext,
      title: 'Stripped',
      maxHeightFactor: 1.0,
      builder: (_) => ConstrainedBox(constraints: const BoxConstraints(minHeight: 1200), child: const Text('Stripped body')),
    );
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.ancestor(of: find.byType(DovoSheetHeader), matching: find.byType(ClipRSuperellipse)).first);
    expect(rect.top, closeTo(62 + DovoSpacing.xs, 1.0));
  });
}
