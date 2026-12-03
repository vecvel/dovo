// OWNER: UX-07
//
// measureTextWidth: one-line widths at the current text scale, in whole pixels.

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

void main() {
  test('measureTextWidth grows with the text scale and rounds up to whole pixels', () {
    final style = DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family);
    final w1 = measureTextWidth('00:12:15 / 01:30:00', style);
    final w135 = measureTextWidth('00:12:15 / 01:30:00', style, textScaler: const TextScaler.linear(1.35));
    expect(w1, greaterThan(0));
    expect(w1, w1.roundToDouble());
    expect(w135, greaterThan(w1));
  });
}
