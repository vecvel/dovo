// Steps the layout and viewing tools' tests share: reading a canvas chain's size, a chip's state,
// moving a slider row and dragging a photo in the strip.

import 'dart:typed_data';

import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_tool_harness.dart';

/// The canvas size a chain starts from (its recipe's first record).
(int, int) canvasOf(ImageChain chain) {
  final d = ByteData.sublistView(chain.encode());
  expect(d.getUint8(8), 0x01);
  expect(d.getUint8(13), 1, reason: 'a canvas');
  return (d.getUint32(14, Endian.little), d.getUint32(18, Endian.little));
}

/// The canvas colour a chain starts from (red, green, blue, alpha).
List<double> canvasColourOf(ImageChain chain) {
  final d = ByteData.sublistView(chain.encode());
  return [for (var i = 0; i < 4; i++) d.getFloat32(22 + i * 4, Endian.little)];
}

/// Whether the chip [key] is chosen.
Future<bool> chipSelected(WidgetTester tester, QuickToolHarness h, Key key) async {
  await h.reveal(tester, find.byKey(key));
  return tester.widget<DovoChoiceChip>(find.byKey(key)).selected;
}

/// Taps the slider of the row [key] at [fraction] of its track.
Future<void> slideTo(WidgetTester tester, QuickToolHarness h, Key key, double fraction) async {
  final slider = find.descendant(of: find.byKey(key), matching: find.byType(DovoSlider));
  await h.reveal(tester, slider);
  final box = tester.getRect(slider);
  await tester.tapAt(Offset(box.left + box.width * fraction.clamp(0.002, 0.998), box.center.dy));
  await h.settle(tester);
}

/// Scrolls the tool's page back to its top (the preview).
Future<void> scrollToTop(WidgetTester tester, QuickToolHarness h) async {
  await tester.drag(find.byType(Scrollable).first, const Offset(0, 4000));
  await h.settle(tester);
}

/// Holds the strip's photo [from] and drags it left onto photo [to]; the caller settles.
Future<void> dragPhoto(WidgetTester tester, int from, int to) async {
  final start = tester.getCenter(find.byKey(QuickToolKeys.photo(from)));
  final end = tester.getCenter(find.byKey(QuickToolKeys.photo(to)));
  final gesture = await tester.startGesture(start);
  await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
  for (var x = start.dx; x > end.dx - 30; x -= 10) {
    await gesture.moveTo(Offset(x, start.dy));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pump(const Duration(milliseconds: 300));
  await gesture.up();
}
