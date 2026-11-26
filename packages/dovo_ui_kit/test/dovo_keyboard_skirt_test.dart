// A surface resting on the keyboard paints its colour on behind it, so the keyboard's rounded
// corners never show empty wedges (owner 2026-11-27); nothing is drawn without a keyboard.

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

Widget _host(double keyboard) => MediaQuery(
      data: MediaQueryData(size: const Size(400, 800), viewInsets: EdgeInsets.only(bottom: keyboard)),
      child: const Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topCenter,
          child: DovoKeyboardSkirt(color: Color(0xFF141414), child: SizedBox(key: ValueKey('bar'), width: 400, height: 60)),
        ),
      ),
    );

void main() {
  testWidgets('with the keyboard up the colour runs from the surface down behind the keyboard', (tester) async {
    await tester.pumpWidget(_host(300));
    final bar = tester.getRect(find.byKey(const ValueKey('bar')));
    final skirt = tester.getRect(find.byType(ColoredBox));
    expect(skirt.top, bar.bottom);
    expect(skirt.height, 300);
    expect(skirt.width, bar.width);
    expect(find.descendant(of: find.byType(DovoKeyboardSkirt), matching: find.byType(IgnorePointer)), findsWidgets, reason: 'never hit');
  });

  testWidgets('no keyboard, nothing drawn', (tester) async {
    await tester.pumpWidget(_host(0));
    expect(find.byType(ColoredBox), findsNothing);
  });
}
