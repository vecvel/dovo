// The sheet route behind showDovoSheet: a handle on the route for hosts that keep one sheet at a
// time, a lighter barrier on request, DovoSheetHeader for content with a changing title, and a drag
// that moves the sheet without building the content again.
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'tooltip_finder.dart';

Future<BuildContext> _pumpHost(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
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

void main() {
  testWidgets('createDovoSheetRoute hands back the route, which the caller can close', (tester) async {
    final context = await _pumpHost(tester);
    final route = createDovoSheetRoute<void>(context, title: 'Options', builder: (_) => const Text('Body'));
    Navigator.of(context).push(route);
    await tester.pumpAndSettle();
    expect(route.isActive, isTrue);
    expect(find.text('Body'), findsOneWidget);
    expect(find.byType(DovoSheetHeader), findsOneWidget);
    Navigator.of(context).pop();
    expect(route.isActive, isFalse, reason: 'inactive as soon as it pops');
    await tester.pumpAndSettle();
    expect(find.text('Body'), findsNothing);
  });

  testWidgets('the barrier is the scrim unless a lighter one is asked for', (tester) async {
    final context = await _pumpHost(tester);
    final plain = createDovoSheetRoute<void>(context, builder: (_) => const Text('Body'));
    final light = createDovoSheetRoute<void>(context, barrierColor: DovoColors.scrimLight, builder: (_) => const Text('Body'));
    expect(plain.barrierColor, DovoColors.scrim);
    expect(light.barrierColor, DovoColors.scrimLight);
    expect(DovoColors.scrimLight.a, lessThan(DovoColors.scrim.a));
  });

  testWidgets('DovoSheetHeader: back control, subtitle, actions and a close that pops the sheet', (tester) async {
    final context = await _pumpHost(tester);
    var backs = 0;
    showDovoSheet<void>(
      context,
      isScrollControlled: false,
      padding: EdgeInsets.zero,
      builder: (_) => DovoSheetHeader(
        title: 'Color Adjustments',
        subtitle: '3 videos',
        closeSemanticLabel: 'Close settings',
        leading: DovoIconButton(icon: DovoIcons.back, tooltip: 'Back', onPressed: () => backs++),
        actions: [DovoIconButton(icon: DovoIcons.shuffle, tooltip: 'Shuffle off', onPressed: () {})],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Color Adjustments'), findsOneWidget);
    expect(find.text('3 videos'), findsOneWidget);
    expect(find.tooltip('Shuffle off'), findsOneWidget);
    await tester.tap(find.tooltip('Back'));
    expect(backs, 1);
    await tester.tap(find.bySemanticsLabel('Close settings'));
    await tester.pumpAndSettle();
    expect(find.byType(DovoSheetHeader), findsNothing);
  });

  testWidgets('dragging the sheet does not build its content again', (tester) async {
    final context = await _pumpHost(tester);
    var builds = 0;
    showDovoSheet<void>(
      context,
      title: 'Options',
      builder: (_) {
        builds++;
        return const SizedBox(height: 300, child: Text('Body'));
      },
    );
    await tester.pumpAndSettle();
    final before = builds;
    final top = tester.getTopLeft(find.text('Body')).dy;
    final gesture = await tester.startGesture(tester.getCenter(find.text('Options')));
    for (var i = 0; i < 5; i++) {
      await gesture.moveBy(const Offset(0, 10));
      await tester.pump();
    }
    expect(tester.getTopLeft(find.text('Body')).dy, greaterThan(top), reason: 'the sheet follows the finger');
    expect(builds, before, reason: 'no content rebuilds while dragging');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('Body')).dy, top, reason: 'a short drag settles back');
    expect(builds, before);
  });
}
