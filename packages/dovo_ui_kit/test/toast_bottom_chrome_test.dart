// Toasts never cover a bottom bar on screen (owner 2026-11-23): above the tab bar while it shows,
// back at the bottom once a pushed page covers it.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a toast sits above the tab bar, and at the bottom when a page covers the bar', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      theme: DovoTheme.darkTheme,
      home: const Scaffold(
        body: SizedBox.expand(),
        bottomNavigationBar: DovoBottomChrome(child: SizedBox(key: ValueKey('bar'), height: 84)),
      ),
    ));
    final bar = tester.getRect(find.byKey(const ValueKey('bar')));
    expect(DovoBottomChrome.visibleHeight(), 84);

    DovoToast.show(tester.element(find.byType(Scaffold).last), 'Saving… 42 %');
    await tester.pump(const Duration(milliseconds: 400));
    final toast = tester.getRect(find.text('Saving… 42 %'));
    expect(toast.bottom, lessThanOrEqualTo(bar.top), reason: 'above the bar, never over it');
    DovoToast.dismiss();
    await tester.pumpAndSettle();

    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: SizedBox.expand())));
    await tester.pumpAndSettle();
    expect(DovoBottomChrome.visibleHeight(), 0, reason: 'the page covers the bar');
    DovoToast.show(tester.element(find.byType(Scaffold).last), 'Copied');
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getRect(find.text('Copied')).bottom, greaterThan(bar.top), reason: 'back at the bottom');
    DovoToast.dismiss();
    await tester.pumpAndSettle();
  });
}
