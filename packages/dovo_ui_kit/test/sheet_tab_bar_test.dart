// Sheets opened from a tab page (a nested navigator under the phone tab bar) cover the bar, and a
// DovoSheetBody keeps its actions pinned under its scrolling content: the last button sits fully
// above the home indicator, short content hugs (no scroll), long content scrolls under the buttons.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const double _height = 874;
const double _indicator = 34;
const double _barHeight = 50;
const _bar = ValueKey('tab-bar');
const _choose = ValueKey('choose');
const _cancel = ValueKey('cancel');

/// How the tab bar sits over the tab's page.
enum _Shell {
  /// Scaffold.bottomNavigationBar: the page is laid out above the bar.
  scaffold,

  /// The bar is drawn over the page, which runs under it.
  overlay,
}

Widget _tabBar(VoidCallback onTap) => GestureDetector(
      key: _bar,
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: const ColoredBox(
        color: Color(0xFF202020),
        child: SafeArea(top: false, child: SizedBox(height: _barHeight)),
      ),
    );

/// A phone with a tab bar over a tab's nested navigator; returns the tab page's context.
Future<BuildContext> _pumpShell(WidgetTester tester, _Shell shell, {required VoidCallback onBarTap}) async {
  tester.view.physicalSize = const Size(402, _height);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = const FakeViewPadding(top: 62, bottom: _indicator);
  tester.view.viewPadding = const FakeViewPadding(top: 62, bottom: _indicator);
  addTearDown(tester.view.reset);
  late BuildContext page;
  final tab = Navigator(
    onGenerateRoute: (_) => MaterialPageRoute<void>(
      builder: (context) {
        page = context;
        return const ColoredBox(color: Color(0xFF000000), child: SizedBox.expand());
      },
    ),
  );
  await tester.pumpWidget(MaterialApp(
    theme: DovoTheme.darkTheme,
    home: switch (shell) {
      _Shell.scaffold => Scaffold(bottomNavigationBar: _tabBar(onBarTap), body: tab),
      _Shell.overlay => Stack(children: [
          Positioned.fill(child: tab),
          Positioned(left: 0, right: 0, bottom: 0, child: _tabBar(onBarTap)),
        ]),
    },
  ));
  return page;
}

Widget _actions() => DovoButton.primary(key: _choose, label: 'Choose 1', expand: true, onPressed: () {});

List<Widget> _rows(int n) => [for (var i = 0; i < n; i++) SizedBox(height: 44, child: Text('row $i'))];

Finder _scrollable() => find.descendant(of: find.byType(DovoSheetBody), matching: find.byType(Scrollable)).first;

ScrollPosition _position(WidgetTester tester) =>
    tester.state<ScrollableState>(find.descendant(of: find.byType(DovoSheetBody), matching: find.byType(Scrollable)).first).position;

void main() {
  for (final shell in _Shell.values) {
    testWidgets('${shell.name}: a sheet from a tab covers the tab bar', (tester) async {
      var barTaps = 0;
      final page = await _pumpShell(tester, shell, onBarTap: () => barTaps++);
      showDovoSheet<void>(page, title: 'Options', builder: (_) => Column(children: _rows(2)));
      await tester.pumpAndSettle();
      // The sheet runs to the screen's bottom edge, over the bar, which takes no taps under it.
      final bar = tester.getRect(find.byKey(_bar));
      final sheet = tester.getRect(find.ancestor(of: find.byType(DovoSheetHeader), matching: find.byType(ClipRSuperellipse)).first);
      expect(sheet.bottom, _height);
      expect(sheet.top, lessThan(bar.top));
      await tester.tapAt(Offset(20, bar.top + 10));
      await tester.pumpAndSettle();
      expect(barTaps, 0, reason: 'the bar is under the sheet');
      expect(find.text('row 0'), findsOneWidget);
    });

    testWidgets('${shell.name}: pinned actions sit above the home indicator; short content hugs', (tester) async {
      final page = await _pumpShell(tester, shell, onBarTap: () {});
      showDovoSheet<void>(
        page,
        title: 'Choose photos',
        builder: (_) => DovoSheetBody(
          top: const SizedBox(height: 44, child: Text('search')),
          actions: [_actions()],
          child: Column(children: _rows(3)),
        ),
      );
      await tester.pumpAndSettle();
      final button = tester.getRect(find.byKey(_choose));
      expect(button.bottom, _height - _indicator, reason: 'the indicator space sits under the buttons once');
      expect(_position(tester).maxScrollExtent, 0, reason: 'short content does not scroll');
      final sheet = tester.getRect(find.byType(DovoSheetBody));
      expect(sheet.top, greaterThan(_height * 0.5), reason: 'the sheet hugs its content: no empty space');
      expect(tester.getRect(find.text('row 2')).bottom, button.top - DovoSpacing.md, reason: 'one gap between content and buttons');
    });
  }

  testWidgets('a long list scrolls under the pinned buttons, which stay in view', (tester) async {
    final page = await _pumpShell(tester, _Shell.scaffold, onBarTap: () {});
    showDovoSheet<void>(
      page,
      title: 'Choose photos',
      builder: (_) => DovoSheetBody.list(
        builder: (_, shrinkWrap) => ListView(shrinkWrap: shrinkWrap, padding: EdgeInsets.zero, children: _rows(200)),
        actions: [_actions(), DovoButton.secondary(key: _cancel, label: 'Cancel', expand: true, onPressed: () {})],
      ),
    );
    await tester.pumpAndSettle();
    final choose = tester.getRect(find.byKey(_choose));
    final cancel = tester.getRect(find.byKey(_cancel));
    expect(cancel.bottom, _height - _indicator);
    expect(choose.bottom, cancel.top - DovoSpacing.sm, reason: 'the primary over the secondary');
    expect(_position(tester).maxScrollExtent, greaterThan(0));
    expect(find.text('row 199', skipOffstage: false), findsNothing, reason: 'the list builds lazily');
    await tester.drag(find.text('row 3'), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byKey(_cancel)), cancel, reason: 'the buttons do not move with the content');
    final list = tester.widget<ListView>(find.byType(ListView));
    expect(list.shrinkWrap, isFalse, reason: 'a list that outgrows the sheet fills it; scrolling relays out only the list');
  });

  testWidgets('on a short screen the buttons scroll with the content, without overflow', (tester) async {
    tester.view.physicalSize = const Size(568, 320);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext page;
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      home: Builder(builder: (context) {
        page = context;
        return const SizedBox.expand();
      }),
    ));
    showDovoSheet<void>(
      page,
      title: 'Export',
      builder: (_) => DovoSheetBody(top: const SizedBox(height: 44), actions: [_actions()], child: Column(children: _rows(6))),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(find.byKey(_choose), 100, scrollable: _scrollable());
    expect(tester.getRect(find.byKey(_choose)).bottom, lessThanOrEqualTo(320));
  });

  testWidgets('inside another scroll view the body lays out whole', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: DovoTheme.darkTheme,
      home: SingleChildScrollView(child: DovoSheetBody(actions: [_actions()], child: Column(children: _rows(3)))),
    ));
    expect(tester.takeException(), isNull);
    expect(find.byKey(_choose), findsOneWidget);
  });

  testWidgets('with the keyboard up the buttons sit on it, with the sheet padding under them', (tester) async {
    final page = await _pumpShell(tester, _Shell.scaffold, onBarTap: () {});
    showDovoSheet<void>(
      page,
      title: 'Rename',
      builder: (_) => DovoSheetBody(actions: [_actions()], child: Column(children: _rows(30))),
    );
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    final button = tester.getRect(find.byKey(_choose));
    expect(button.bottom, _height - 300 - 16);
    expect(_position(tester).maxScrollExtent, greaterThan(0));
  });

  testWidgets('a body in a sheet with isScrollControlled false pins the same way', (tester) async {
    final page = await _pumpShell(tester, _Shell.overlay, onBarTap: () {});
    showDovoSheet<void>(
      page,
      title: 'Options',
      isScrollControlled: false,
      builder: (_) => DovoSheetBody(actions: [_actions()], child: Column(children: _rows(60))),
    );
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byKey(_choose)).bottom, _height - _indicator);
    expect(_position(tester).maxScrollExtent, greaterThan(0));
  });

  testWidgets('without actions the indicator space scrolls with the content', (tester) async {
    final page = await _pumpShell(tester, _Shell.scaffold, onBarTap: () {});
    showDovoSheet<void>(page, title: 'Options', builder: (_) => DovoSheetBody(child: Column(children: _rows(60))));
    await tester.pumpAndSettle();
    final scroll = tester.widget<SingleChildScrollView>(
        find.descendant(of: find.byType(DovoSheetBody), matching: find.byType(SingleChildScrollView)));
    expect((scroll.padding! as EdgeInsets).bottom, _indicator);
    expect(tester.getRect(find.byType(DovoSheetBody)).bottom, _height, reason: 'no fixed band under the content');
  });

  testWidgets('useRootNavigator false keeps the sheet on the tab navigator', (tester) async {
    var barTaps = 0;
    final page = await _pumpShell(tester, _Shell.scaffold, onBarTap: () => barTaps++);
    showDovoSheet<void>(page, useRootNavigator: false, builder: (_) => const Text('inside'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_bar));
    expect(barTaps, 1);
    expect(find.text('inside'), findsOneWidget);
  });
}
