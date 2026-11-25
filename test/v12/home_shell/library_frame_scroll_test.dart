// The library frame's header on scroll (owner 2026-11-25), as on iOS: it overlays the body, which
// keeps one layout and a constant top inset; it follows the scroll 1:1 once the body has scrolled
// past the header's height, settles shown or hidden when the scroll ends, and stays put near the
// top, on short pages, through overscroll and for jumps made in code. Pinned slivers (the Photos
// tab's month) sit under the header and never above the status bar.

// The root package reaches dovo_features' frame through its src.
// ignore_for_file: implementation_imports

import 'package:dovo_features/src/library/library_widgets.dart'
    show DovoFrameTopInsetSliver, DovoLibraryFrame, DovoLibraryFrameScope;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const double _statusBar = 47;
const double _barHeight = 60;
const double _extent = _statusBar + _barHeight;
const Size _screen = Size(402, 874);
const ValueKey<String> _bar = ValueKey('bar');
const ValueKey<String> _list = ValueKey('list');
const ValueKey<String> _pin = ValueKey('pin');

Widget _app({required Widget Function(BuildContext context) body, Object? contentKey}) => Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: _screen, padding: EdgeInsets.only(top: _statusBar)),
        child: DovoLibraryFrame(
          contentKey: contentKey,
          topBar: const SizedBox(key: _bar, height: _barHeight),
          body: Builder(builder: body),
        ),
      ),
    );

Widget Function(BuildContext) _rows(int count, {ScrollController? controller}) => (context) => ListView(
      key: _list,
      controller: controller,
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
      children: [for (var i = 0; i < count; i++) SizedBox(height: 40, child: Text('row $i'))],
    );

/// How far the header has slid up.
double _hidden(WidgetTester tester) => _statusBar - tester.getTopLeft(find.byKey(_bar)).dy;

double _pixels(WidgetTester tester) => tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels;

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 2));
  await tester.pump();
}

void main() {

  testWidgets('the body runs under the header with its height as a constant inset', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(body: _rows(80)));
    await tester.pump();
    final list = find.byKey(_list);
    expect(tester.getRect(list), Offset.zero & _screen, reason: 'full height, under the header');
    expect(MediaQuery.paddingOf(tester.element(list)).top, _extent);
    expect(DovoLibraryFrameScope.maybeOf(tester.element(list))!.topInset, _extent);
    expect(tester.getTopLeft(find.text('row 0')).dy, _extent, reason: 'the first row starts under the header');
  });

  testWidgets('the header leaves with the content from the first pixel, 1:1, and the layout never changes', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(body: _rows(80)));
    await tester.pump();
    final viewport = tester.getRect(find.byKey(_list));
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(_list)));
    for (var i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(0, -10));
      await tester.pump();
      final pixels = _pixels(tester);
      expect(_hidden(tester), closeTo(pixels.clamp(0.0, _extent), 0.001), reason: 'at $pixels');
      expect(tester.getRect(find.byKey(_list)), viewport, reason: 'the scroll view keeps its layout');
    }
    // Back toward the top past the finger's slop: the whole header returns at once (quick return)
    // while the content only moves by the drag; still no layout change.
    final pixelsBefore = _pixels(tester);
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_hidden(tester), 0, reason: 'the header is back whole');
    expect(_pixels(tester), closeTo(pixelsBefore - 30, 0.001), reason: 'the content moved only by the drag');
    expect(tester.getRect(find.byKey(_list)), viewport);
    await gesture.up();
    await _settle(tester);
    expect(_hidden(tester), 0, reason: 'last moved toward the top: settles shown');
  });

  testWidgets('a scroll that stops part way settles hidden after moving on; moving back brings it back whole at once', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(_app(body: _rows(80, controller: controller)));
    await tester.pump();
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(_list)));
    // Past the reveal zone, then part of the header's height.
    await gesture.moveBy(const Offset(0, -20));
    await gesture.moveBy(const Offset(0, -(3 * _extent)));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 20));
    await gesture.moveBy(const Offset(0, -10));
    await tester.pump();
    await gesture.up();
    await _settle(tester);
    expect(_hidden(tester), _extent, reason: 'moving on: hidden');

    final back = await tester.startGesture(tester.getCenter(find.byKey(_list)));
    // Within the finger's slop toward the top: nothing yet (a wobble while reading).
    await back.moveBy(const Offset(0, 5));
    await tester.pump();
    expect(_hidden(tester), _extent, reason: 'a wobble keeps it hidden');
    // A deliberate move toward the top: the whole header comes back at once.
    await back.moveBy(const Offset(0, 30));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_hidden(tester), 0, reason: 'quick return while dragging');
    await back.up();
    await _settle(tester);
    expect(_hidden(tester), 0, reason: 'moving back: shown');
  });

  testWidgets('near the top it moves with the content; on a short page, through overscroll and for jumps in code it stays', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(_app(body: _rows(80, controller: controller)));
    await tester.pump();

    // Within the header's height of the top it stays attached to the content: hidden exactly as
    // far as the content scrolled, with no settle animation.
    await tester.drag(find.byKey(_list), const Offset(0, -(_extent - 10)));
    await _settle(tester);
    expect(_hidden(tester), closeTo(_pixels(tester), 0.001));
    controller.jumpTo(0);
    await tester.pump();
    await tester.pump();
    expect(_hidden(tester), 0);

    // Pulled past the top: the bounce never moves it.
    controller.jumpTo(0);
    await tester.pump();
    await tester.drag(find.byKey(_list), const Offset(0, 300));
    await tester.pump();
    expect(_hidden(tester), 0);
    await _settle(tester);

    // A jump in code doesn't slide it away; a jump back to the top keeps it.
    controller.jumpTo(1200);
    await tester.pump();
    await tester.pump();
    expect(_hidden(tester), 0);

    // A page whose scroll range is under twice the header's height never hides it.
    await tester.pumpWidget(_app(body: _rows((_screen.height - _extent + 1.5 * _extent) ~/ 40)));
    await tester.pump();
    await tester.drag(find.byKey(_list), const Offset(0, -600));
    await tester.pump();
    expect(_hidden(tester), 0);
    await _settle(tester);
    expect(_hidden(tester), 0);
  });

  testWidgets('scrolling back to the top always brings it back; new content shows it at once', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(_app(body: _rows(80, controller: controller), contentKey: 'a'));
    await tester.pump();
    await tester.drag(find.byKey(_list), const Offset(0, -900));
    await _settle(tester);
    expect(_hidden(tester), _extent);

    // Scroll-to-top (the status bar tap) animates the list in code: the header follows it back.
    controller.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    await _settle(tester);
    expect(controller.offset, 0);
    expect(_hidden(tester), 0);

    await tester.drag(find.byKey(_list), const Offset(0, -900));
    await _settle(tester);
    expect(_hidden(tester), _extent);
    await tester.pumpWidget(_app(body: _rows(80, controller: controller), contentKey: 'b'));
    await tester.pump();
    expect(_hidden(tester), 0, reason: 'another tab or a search');
  });

  testWidgets('a pinned sliver stays under the header while it slides, and under the status bar', (tester) async {
    tester.view
      ..physicalSize = _screen
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(
      body: (context) => CustomScrollView(
        key: _list,
        slivers: [
          const DovoFrameTopInsetSliver(extra: 16),
          SliverMainAxisGroup(slivers: [
            const PinnedHeaderSliver(child: SizedBox(key: _pin, height: 30)),
            SliverList.list(children: [for (var i = 0; i < 80; i++) SizedBox(height: 40, child: Text('row $i'))]),
          ]),
        ],
      ),
    ));
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(_pin)).dy, _extent + 16, reason: 'at rest, after the page gap');

    final gesture = await tester.startGesture(tester.getCenter(find.byKey(_list)));
    for (var i = 0; i < 40; i++) {
      await gesture.moveBy(const Offset(0, -8));
      await tester.pump();
      final headerBottom = tester.getBottomLeft(find.byKey(_bar)).dy;
      final pin = tester.getTopLeft(find.byKey(_pin)).dy;
      expect(pin, greaterThanOrEqualTo(_statusBar), reason: 'never under the status bar');
      // Never under the header or the status bar; once it reaches them it stays against them.
      final floor = headerBottom < _statusBar ? _statusBar : headerBottom;
      expect(pin, greaterThanOrEqualTo(floor - 0.001), reason: 'below the header');
      final natural = _extent + 16 - _pixels(tester);
      expect(pin, closeTo(natural > floor ? natural : floor, 0.001), reason: 'pinned once it reaches it');
    }
    await gesture.up();
    await _settle(tester);
    expect(_hidden(tester), _extent);
    expect(tester.getTopLeft(find.byKey(_pin)).dy, _statusBar, reason: 'header away: under the status bar');
  });
}
