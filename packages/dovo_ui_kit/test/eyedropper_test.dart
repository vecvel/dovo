// The kit's eyedropper and the colour field around it: the sampler's throttle (latest point wins,
// release samples once and drops what is pending), the layer (a drag reports the release colour,
// Cancel reports none), the recent colours, the picker's labelled swatch rows and eyedropper button,
// and a colour field whose eyedropper closes the sheet, picks, and opens the sheet again.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

const Surface _phone = Surface('phone', Size(390, 800), 1.0, TargetPlatform.iOS);

void main() {
  group('DovoEyedropperSampler', () {
    testWidgets('samples at most 15 times a second while dragging and once more on release', (tester) async {
      var asked = 0;
      final colors = <Color>[];
      final sampler = DovoEyedropperSampler(
        sample: (p) async {
          asked++;
          return Color(0xFF000000 | (asked & 0xFF));
        },
        onColor: colors.add,
      );
      for (var i = 0; i < 60; i++) {
        sampler.move(Offset(i / 60, 0.5));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(asked, inInclusiveRange(14, 16));
      expect(sampler.requests, asked);
      Color? result;
      unawaited(sampler.release(const Offset(0.9, 0.5)).then((c) => result = c));
      await tester.pump(const Duration(milliseconds: 200));
      expect(asked, inInclusiveRange(15, 17), reason: 'release samples once and drops pending samples');
      expect(result, colors.last);
      sampler.dispose();
    });

    testWidgets('the latest point wins inside a window; points off the picture are skipped', (tester) async {
      final points = <Offset>[];
      final sampler = DovoEyedropperSampler(sample: (p) async {
        points.add(p);
        return const Color(0xFF112233);
      }, onColor: (_) {});
      sampler.move(const Offset(0.1, 0.1));
      sampler.move(const Offset(0.2, 0.2));
      sampler.move(null);
      sampler.move(const Offset(0.3, 0.3));
      await tester.pump(const Duration(milliseconds: 70));
      expect(points, [const Offset(0.1, 0.1), const Offset(0.3, 0.3)]);
      sampler.dispose();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('a zero interval samples every move', (tester) async {
      var asked = 0;
      final sampler = DovoEyedropperSampler(sample: (p) async => Color(0xFF000000 | ++asked), onColor: (_) {}, interval: Duration.zero);
      for (var i = 0; i < 10; i++) {
        sampler.move(Offset(i.toDouble(), 0));
      }
      await tester.pump();
      expect(asked, 10);
      sampler.dispose();
    });
  });

  group('DovoEyedropperLayer', () {
    Future<List<Color?>> pumpLayer(WidgetTester tester, {required Future<Color?> Function(Offset) sample}) async {
      final done = <Color?>[];
      await pumpKit(tester, _phone, SizedBox(width: 300, height: 300, child: DovoEyedropperLayer(sample: sample, onDone: done.add, interval: Duration.zero)));
      return done;
    }

    testWidgets('a drag shows the reticle and reports the colour under the finger when it lifts', (tester) async {
      final asked = <Offset>[];
      final done = await pumpLayer(tester, sample: (p) async {
        asked.add(p);
        return p.dx < 150 ? const Color(0xFFFF0000) : const Color(0xFF0000FF);
      });
      final box = tester.getRect(find.byType(DovoEyedropperLayer));
      final g = await tester.startGesture(box.topLeft + const Offset(100, 200));
      await tester.pump();
      await g.moveBy(const Offset(120, 0));
      await tester.pump();
      final state = tester.state<DovoEyedropperLayerState>(find.byType(DovoEyedropperLayer));
      expect(state.finger, isNotNull);
      expect(state.color, const Color(0xFF0000FF));
      await g.up();
      await tester.pump();
      expect(done, [const Color(0xFF0000FF)]);
      expect(asked.last.dx, closeTo(220, 1e-6), reason: 'layer points, not screen points');
      expect(state.done, isTrue);
    });

    testWidgets('Cancel ends the pick without a colour', (tester) async {
      final done = await pumpLayer(tester, sample: (p) async => const Color(0xFF00FF00));
      await tester.tap(find.byKey(const ValueKey<String>('eyedropper.cancel')));
      await tester.pump();
      expect(done, [null]);
      final state = tester.state<DovoEyedropperLayerState>(find.byType(DovoEyedropperLayer));
      expect(state.cancel(), isFalse, reason: 'already ended');
    });

    test('the swatch sits above the finger, or below it at the top edge', () {
      const size = Size(300, 300);
      expect(DovoEyedropperPainter.swatchCenter(const Offset(150, 200), size).dy, lessThan(200));
      expect(DovoEyedropperPainter.swatchCenter(const Offset(150, 10), size).dy, greaterThan(10));
      expect(DovoEyedropperPainter.swatchCenter(const Offset(2, 200), size).dx, DovoEyedropperLayer.swatchSize / 2);
    });
  });

  group('DovoRecentColors', () {
    test('puts a colour first, once, and keeps the limit', () {
      final r = DovoRecentColors(limit: 3);
      r.add(const Color(0xFF000001));
      r.add(const Color(0xFF000002));
      r.add(const Color(0xFF000001));
      expect(r.value, [const Color(0xFF000001), const Color(0xFF000002)]);
      r.add(const Color(0xFF000003));
      r.add(const Color(0xFF000004));
      expect(r.value, [const Color(0xFF000004), const Color(0xFF000003), const Color(0xFF000001)]);
    });

    test('colours kept from an earlier run go after those picked since, once each, within the limit', () {
      final r = DovoRecentColors(limit: 3)..add(const Color(0xFF000002));
      r.restore(const [Color(0xFF000001), Color(0xFF000002), Color(0xFF000001), Color(0xFF000003), Color(0xFF000004)]);
      expect(r.value, [const Color(0xFF000002), const Color(0xFF000001), const Color(0xFF000003)]);
    });
  });

  group('DovoColorPicker swatch rows', () {
    testWidgets('labelled rows above the default swatches; a tap picks; the eyedropper button shows', (tester) async {
      final changes = <Color>[];
      await pumpKit(
        tester,
        _phone,
        SingleChildScrollView(
          child: DovoColorPicker(
            color: const Color(0xFF3366CC),
            swatchGroups: const [
              DovoSwatchGroup('Colours in this photo', [Color(0xFFAA0000), Color(0xFF00AA00)]),
              DovoSwatchGroup('Empty', []),
            ],
            onEyedropper: () => null,
            onChanged: changes.add,
          ),
        ),
      );
      expect(find.text('Colours in this photo'), findsOneWidget);
      expect(find.text('Empty'), findsNothing, reason: 'an empty row is left out');
      expect(find.byKey(const ValueKey<String>('dovo-color-picker-eyedropper')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('dovo-swatch-Colours in this photo-1')));
      await tester.pump();
      expect(changes.last.toARGB32(), 0xFF00AA00);
    });
  });

  group('DovoColorField', () {
    testWidgets('an eyedropper that hides the sheet closes it, picks, and opens it again; the colour joins the recents', (tester) async {
      final recents = DovoRecentColors();
      final photo = ValueNotifier<List<DovoSwatchGroup>>(const [DovoSwatchGroup('Colours in this photo', [Color(0xFF123456)])]);
      addTearDown(photo.dispose);
      final events = <String>[];
      var color = const Color(0xFFFFFFFF);
      final pick = Completer<Color?>();
      await pumpKit(
        tester,
        _phone,
        StatefulBuilder(
          builder: (context, setState) => Center(
            child: DovoColorField(
              color: color,
              eyedropperHidesSheet: true,
              swatchGroups: photo,
              recentColors: recents,
              onEyedropper: () => pick.future,
              onChangeStart: (_) => events.add('start'),
              onChangeEnd: (_) => events.add('end'),
              onChanged: (c) {
                events.add('change');
                setState(() => color = c);
              },
            ),
          ),
        ),
      );
      await tester.tap(find.byType(DovoColorField));
      await tester.pumpAndSettle();
      expect(find.text('Colours in this photo'), findsOneWidget);
      expect(find.text(DovoColorFieldStrings.recent), findsNothing, reason: 'nothing picked yet');
      await tester.tap(find.byKey(const ValueKey<String>('dovo-color-picker-eyedropper')));
      await tester.pumpAndSettle();
      expect(find.byType(DovoColorPicker), findsNothing, reason: 'the photo is in view while picking');
      pick.complete(const Color(0xFF808000));
      await tester.pumpAndSettle();
      expect(find.byType(DovoColorPicker), findsOneWidget, reason: 'the sheet comes back');
      expect(color, const Color(0xFF808000));
      expect(events, ['start', 'change', 'end'], reason: 'one edit, bracketed');
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.byType(DovoColorPicker), findsNothing);
      expect(recents.value, [const Color(0xFF808000)]);
    });
  });
}
