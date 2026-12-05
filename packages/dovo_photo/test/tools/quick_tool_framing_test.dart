// Moving a photo in its slot and looking closer at a preview: the part of a photo a framing cuts
// (always filling the slot, never past the photo's edges), how a drag and a pinch change it, and
// the band's zoom (a pinch zooms, a tap still reaches the tool, a double tap goes back to fit).

import 'package:dovo_photo/tools.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('QuickFraming', () {
    test('centred: the largest part of the slot’s shape from the middle', () {
      final w = QuickFraming.centred.windowOf(4000, 3000, 1);
      expect((w.left, w.top, w.width, w.height), (500.0, 0.0, 3000.0, 3000.0));
      final tall = QuickFraming.centred.windowOf(3000, 4000, 16 / 9);
      expect((tall.left, tall.top, tall.width, tall.height), (0.0, 1156.25, 3000.0, 1687.5));
    });

    test('moved to an edge and zoomed in, it stays on the photo', () {
      final left = const QuickFraming(x: -1).windowOf(4000, 3000, 1);
      expect(left.left, 0);
      final right = const QuickFraming(x: 1).windowOf(4000, 3000, 1);
      expect(right.left + right.width, 4000);
      final zoomed = const QuickFraming(zoom: 2, y: 1).windowOf(4000, 3000, 1);
      expect((zoomed.left, zoomed.top, zoomed.width, zoomed.height), (1250.0, 1500.0, 1500.0, 1500.0));
    });

    test('a drag moves the photo with the finger, as far as its edge', () {
      // A tenth of the slot to the right shows 300 more pixels of the photo's left.
      final f = QuickFraming.centred.moved(4000, 3000, 1, dx: 0.1);
      expect(f.windowOf(4000, 3000, 1).left, closeTo(200, 1e-9));
      expect(QuickFraming.centred.moved(4000, 3000, 1, dx: 10).x, -1);
      expect(QuickFraming.centred.moved(4000, 3000, 1, dy: 0.5).y, 0, reason: 'no room up or down at zoom 1');
    });

    test('a pinch keeps the photo’s point under the fingers; it zooms out no further than filling', () {
      final f = QuickFraming.centred.moved(4000, 3000, 1, zoomBy: 2, focal: const Offset(0.25, 0.25));
      final w = f.windowOf(4000, 3000, 1);
      expect(f.zoom, 2);
      expect(w.left + 0.25 * w.width, closeTo(500 + 0.25 * 3000, 1e-9));
      expect(w.top + 0.25 * w.height, closeTo(0.25 * 3000, 1e-9));
      expect(f.moved(4000, 3000, 1, zoomBy: 0.1).zoom, 1);
    });

    test('it zooms in until the part is a few of the photo’s pixels', () {
      final w = const QuickFraming(zoom: 1e9).windowOf(4000, 3000, 1);
      expect(w.width, QuickFraming.fewestPixels);
    });
  });

  group('QuickZoomView', () {
    Widget band({required ValueChanged<double> onScale, VoidCallback? onTap}) => Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 300,
              height: 200,
              child: QuickZoomView(
                builder: (context, scale) {
                  onScale(scale);
                  return GestureDetector(key: const ValueKey('tool'), behavior: HitTestBehavior.opaque, onTap: onTap);
                },
              ),
            ),
          ),
        );

    testWidgets('a pinch zooms in, a tap still reaches the tool, a double tap goes back to fit', (tester) async {
      var scale = 1.0, taps = 0;
      await tester.pumpWidget(band(onScale: (s) => scale = s, onTap: () => taps++));
      final centre = tester.getCenter(find.byKey(const ValueKey('tool')));
      final a = await tester.startGesture(centre - const Offset(20, 0));
      final b = await tester.startGesture(centre + const Offset(20, 0), pointer: 7);
      for (var i = 0; i < 6; i++) {
        await a.moveBy(const Offset(-10, 0));
        await b.moveBy(const Offset(10, 0));
        await tester.pump();
      }
      await a.up();
      await b.up();
      await tester.pump();
      expect(scale, greaterThan(2));

      await tester.pump(const Duration(seconds: 1));
      await tester.tapAt(centre);
      await tester.pump(const Duration(milliseconds: 400));
      expect(taps, 1, reason: 'one tap still reaches the tool');

      await tester.tapAt(centre);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(centre);
      await tester.pumpAndSettle();
      expect(scale, 1);
    });

    testWidgets('at fit a one-finger drag doesn’t zoom or move the picture', (tester) async {
      var scale = 1.0;
      await tester.pumpWidget(band(onScale: (s) => scale = s));
      await tester.drag(find.byKey(const ValueKey('tool')), const Offset(80, 60));
      await tester.pump();
      expect(scale, 1);
    });
  });
}
