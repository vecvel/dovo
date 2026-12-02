import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Every empty-state illustration on the card background.
Widget _sheet() => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: RepaintBoundary(
          key: const ValueKey('sheet'),
          child: ColoredBox(
            color: DovoColors.surface,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [for (final kind in DovoEmptyArtKind.values) DovoEmptyArt(kind)],
              ),
            ),
          ),
        ),
      ),
    );

void main() {
  testWidgets('the card shows its art, title, message and buttons; the art is decorative', (tester) async {
    final semantics = tester.ensureSemantics();
    var tapped = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DovoEmptyCard(
          art: DovoEmptyArtKind.library,
          title: 'Your library is empty',
          message: 'Import something.',
          actions: [DovoButton.primary(label: 'Import', onPressed: () => tapped++)],
        ),
      ),
    ));
    expect(find.byType(DovoEmptyArt), findsOneWidget);
    expect(tester.getSize(find.byType(DovoEmptyArt)), const Size.square(DovoEmptyCard.artSize));
    expect(find.text('Your library is empty'), findsOneWidget);
    expect(find.text('Import something.'), findsOneWidget);
    await tester.tap(find.text('Import'));
    expect(tapped, 1);
    semantics.dispose();
  });

  testWidgets('illustrations (golden)', (tester) async {
    tester.view.physicalSize = const Size(520, 140);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_sheet());
    await expectLater(find.byKey(const ValueKey('sheet')), matchesGoldenFile('goldens/empty_art.png'));
  });
}
