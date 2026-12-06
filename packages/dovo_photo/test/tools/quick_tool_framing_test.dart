// Moving a photo in its slot and looking closer at a preview: the part of a photo a framing cuts
// (always filling the slot, never past the photo's edges), how a drag and a pinch change it, the
// fingers on a slot as one gesture (a second finger landing off the slot or late still pinches the
// photo, not the band; a finger lifting doesn't make the photo jump; one live gesture from the
// first finger down to the last up), and the band's zoom (a pinch zooms, a tap still reaches the
// tool, a double tap goes back to fit).

import 'package:dovo_photo/tools.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoSwatchGroup;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Counts the live gestures a stage brackets.
final class _Link implements QuickToolLink {
  int begun = 0, ended = 0;

  @override
  void beginLive() => begun++;

  @override
  void endLive() => ended++;

  @override
  ValueListenable<bool> get live => ValueNotifier(false);

  @override
  Future<Color?> pickColour() async => null;

  @override
  ValueListenable<List<DovoSwatchGroup>> get photoColours => ValueNotifier(const []);
}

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

  group('the fingers on a slot', () {
    // A 600 x 400 band showing a picture of the same shape, its slot the middle half (300 x 200,
    // 3:2) showing a 4000 x 2000 photo.
    const photoW = 4000, photoH = 2000, ratio = 1.5;
    const slotRect = Rect.fromLTWH(150, 100, 300, 200);

    Future<({List<QuickFraming> moves, _Link link, ScrollController page, double Function() bandScale})> pumpStage(WidgetTester tester) async {
      final moves = <QuickFraming>[];
      final link = _Link();
      final page = ScrollController();
      addTearDown(page.dispose);
      var scale = 1.0;
      var framing = QuickFraming.centred;
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: QuickToolScope(
          link: link,
          child: ListView(controller: page, children: [
            Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                height: 400,
                child: QuickZoomView(builder: (context, s) {
                  scale = s;
                  return StatefulBuilder(
                    builder: (context, setState) => QuickFramingStage(aspect: 1.5, label: 'stage', slots: [
                      QuickFrameSlot<QuickFraming>(
                        rect: const Rect.fromLTWH(0.25, 0.25, 0.5, 0.5),
                        value: framing,
                        move: (f, g) => f.moved(photoW, photoH, ratio, dx: g.dx, dy: g.dy, zoomBy: g.zoomBy, focal: g.focal),
                        centred: QuickFraming.centred,
                        onChanged: (f) => setState(() => moves.add(framing = f)),
                      ),
                    ]),
                  );
                }),
              ),
            ),
            const SizedBox(height: 2000),
          ]),
        ),
      ));
      return (moves: moves, link: link, page: page, bandScale: () => scale);
    }

    testWidgets('a drag moves the photo exactly with the finger', (tester) async {
      final s = await pumpStage(tester);
      final g = await tester.startGesture(slotRect.center);
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(-10, 0));
        await tester.pump();
      }
      // The first step crosses the slop: the photo follows from the finger's landing point.
      final expected = QuickFraming.centred.moved(photoW, photoH, ratio, dx: -60 / slotRect.width);
      expect(s.moves.last.x, closeTo(expected.x, 1e-9));
      expect(s.moves.last.zoom, 1);
      await g.up();
      await tester.pump(const Duration(seconds: 1));
      expect((s.link.begun, s.link.ended), (1, 1));
    });

    testWidgets('a second finger landing off the slot, after the first moved, pinches the photo about the fingers; the band and page stay put', (tester) async {
      final s = await pumpStage(tester);
      final a = await tester.startGesture(slotRect.center);
      await a.moveBy(const Offset(-10, 0));
      await tester.pump();
      final dragged = s.moves.last;
      // Off the slot, on the device around it.
      final b = await tester.startGesture(slotRect.centerRight + const Offset(40, 0), pointer: 99);
      await tester.pump();
      // The fingers' middle, as a point of the slot, and the photo's pixel under it.
      final focal = Offset((390 - slotRect.left) / slotRect.width, 0.5);
      final before = dragged.windowOf(photoW, photoH, ratio);
      for (var i = 0; i < 5; i++) {
        await a.moveBy(const Offset(-10, 0));
        await b.moveBy(const Offset(10, 0));
        await tester.pump();
      }
      final pinched = s.moves.last;
      expect(pinched.zoom, closeTo(1.5, 1e-9), reason: 'the fingers spread from 200 to 300 points apart');
      final after = pinched.windowOf(photoW, photoH, ratio);
      expect(after.left + focal.dx * after.width, closeTo(before.left + focal.dx * before.width, 1e-6), reason: 'the photo’s point under the fingers stays under them');
      expect(after.top + focal.dy * after.height, closeTo(before.top + focal.dy * before.height, 1e-6));
      expect(s.bandScale(), 1, reason: 'no finger of it zoomed the band');
      expect(s.page.offset, 0, reason: 'nor scrolled the page');

      // One finger lifts: the photo stays where it is, then follows the finger left.
      await b.up();
      await tester.pump();
      expect(s.moves.last, pinched, reason: 'a finger lifting moves nothing');
      await a.moveBy(const Offset(12, 0));
      await tester.pump();
      final followed = pinched.moved(photoW, photoH, ratio, dx: 12 / slotRect.width);
      expect(s.moves.last.x, closeTo(followed.x, 1e-9), reason: 'no jump: the step is the finger’s own');
      expect((s.link.begun, s.link.ended), (1, 0), reason: 'one live gesture while any finger is down');
      await a.up();
      await tester.pump(const Duration(seconds: 1));
      expect((s.link.begun, s.link.ended), (1, 1), reason: 'rendered once, when the last finger lifts');
    });

    testWidgets('fingers starting off the slot zoom the band, not the photo', (tester) async {
      final s = await pumpStage(tester);
      final a = await tester.startGesture(const Offset(60, 200));
      final b = await tester.startGesture(const Offset(100, 200), pointer: 98);
      for (var i = 0; i < 5; i++) {
        await a.moveBy(const Offset(-8, 0));
        await b.moveBy(const Offset(8, 0));
        await tester.pump();
      }
      await a.up();
      await b.up();
      await tester.pump(const Duration(seconds: 1));
      expect(s.moves, isEmpty);
      expect(s.bandScale(), greaterThan(1));
      expect(s.link.begun, 0);
    });
  });
}
