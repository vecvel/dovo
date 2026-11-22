import 'dart:io';

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('DanaviewIcons', () {
    test('every icon has one drawing, a unique name and a unique code point', () {
      final names = <String>{};
      final codePoints = <int>{};
      for (final icon in DanaviewIcons.values) {
        expect(icon.fontFamily, danaviewIconFontFamily);
        expect(DanaviewIconData.drawingOf(icon), isNotNull, reason: '0x${icon.codePoint.toRadixString(16)}');
        expect(names.add(icon.name), isTrue, reason: 'duplicate name ${icon.name}');
        expect(codePoints.add(icon.codePoint), isTrue, reason: 'duplicate code point ${icon.name}');
        expect(icon.drawing.paths, isNotEmpty, reason: icon.name);
      }
      expect(DanaviewIcons.drawings.length, DanaviewIcons.values.length);
    });

    test('each constant is named like its drawing', () {
      final source = File('lib/src/icons/danaview_icons.dart').readAsStringSync();
      final constants = {
        for (final m in RegExp(r'static const DanaviewIconData (\w+) = DanaviewIconData\(IconData\(0x([0-9A-F]+)').allMatches(source))
          int.parse(m[2]!, radix: 16): m[1]!,
      };
      expect(constants.length, DanaviewIcons.values.length);
      for (final MapEntry(key: codePoint, value: name) in constants.entries) {
        expect(DanaviewIcons.drawings[codePoint]?.name, name);
      }
    });

    test('every path parses', () {
      for (final icon in DanaviewIcons.values) {
        for (final p in icon.drawing.paths) {
          expect(() => parseSvgPath(p.data), returnsNormally, reason: '${icon.name}: ${p.data}');
        }
      }
    });

    test('only Danaview icons have a drawing', () {
      expect(DanaviewIconData.drawingOf(Icons.add_rounded), isNull);
      expect(DanaviewIconData.drawingOf(null), isNull);
      expect(DanaviewIconData.drawingOf(const IconData(0xE100)), isNull);
    });
  });

  group('DanaviewIcon', () {
    Widget host(Widget child, {TextDirection direction = TextDirection.ltr, IconThemeData? theme}) => Directionality(
          textDirection: direction,
          child: Center(child: IconTheme(data: theme ?? const IconThemeData(), child: child)),
        );

    DanaviewIconPainter painterOf(WidgetTester tester) => tester
        .widget<CustomPaint>(find.descendant(of: find.byType(DanaviewIcon), matching: find.byType(CustomPaint)))
        .painter! as DanaviewIconPainter;

    testWidgets('takes its size and colour from the icon theme, like Icon', (tester) async {
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.play),
          theme: const IconThemeData(size: 30, color: Color(0xFF112233), opacity: 0.5)));
      expect(tester.getSize(find.byType(DanaviewIcon)), const Size(30, 30));
      final painter = painterOf(tester);
      expect(painter.drawing.name, 'play');
      expect(painter.color, const Color(0xFF112233).withValues(alpha: 0.5));

      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.play, size: 17, color: Color(0xFFFF0000))));
      expect(tester.getSize(find.byType(DanaviewIcon)), const Size(17, 17));
      expect(painterOf(tester).color, const Color(0xFFFF0000));
    });

    testWidgets('a parent that forces a larger box centres it at its own size, like Icon', (tester) async {
      await tester.pumpWidget(host(const SizedBox.square(dimension: 40, child: DanaviewIcon(DanaviewIcons.add, size: 24))));
      final paint = find.descendant(of: find.byType(DanaviewIcon), matching: find.byType(CustomPaint));
      expect(tester.getSize(paint), const Size(24, 24));
      expect(tester.getCenter(paint), tester.getCenter(find.byType(DanaviewIcon)));
    });

    testWidgets('scales with text only when asked', (tester) async {
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2)),
        child: host(const DanaviewIcon(DanaviewIcons.play, size: 10, applyTextScaling: true)),
      ));
      expect(tester.getSize(find.byType(DanaviewIcon)), const Size(20, 20));
    });

    testWidgets('is decorative unless it has a label', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.share)));
      expect(find.bySemanticsLabel('Share'), findsNothing);
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.share, semanticLabel: 'Share')));
      expect(find.bySemanticsLabel('Share'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('mirrors direction-dependent icons in right-to-left text', (tester) async {
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.back), direction: TextDirection.rtl));
      expect(painterOf(tester).mirror, isTrue);
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.back)));
      expect(painterOf(tester).mirror, isFalse);
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.play), direction: TextDirection.rtl));
      expect(painterOf(tester).mirror, isFalse);
    });

    testWidgets('draws any other IconData the way Icon does', (tester) async {
      await tester.pumpWidget(host(const DanaviewIcon(Icons.add_rounded, size: 20)));
      expect(find.byType(CustomPaint), findsNothing);
      expect(find.byType(RichText), findsOneWidget);
    });

    testWidgets('find.byIcon finds it', (tester) async {
      await tester.pumpWidget(host(const DanaviewIcon(DanaviewIcons.delete)));
      expect(find.byIcon(DanaviewIcons.delete), findsOneWidget);
    });

    testWidgets('paints inside its box, in its colour', (tester) async {
      final key = GlobalKey();
      await tester.pumpWidget(host(RepaintBoundary(
        key: key,
        child: const ColoredBox(color: Color(0xFF000000), child: DanaviewIcon(DanaviewIcons.stop, size: 24, color: Color(0xFFFFFFFF))),
      )));
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      final image = (await tester.runAsync(() => boundary.toImage()))!;
      final data = (await tester.runAsync(() => image.toByteData()))!;
      int red(int x, int y) => data.getUint8((y * image.width + x) * 4);
      expect(red(12, 12), 255, reason: 'the middle of the stop square');
      expect(red(2, 2), 0, reason: 'outside the square');
      image.dispose();
    });
  });
}
