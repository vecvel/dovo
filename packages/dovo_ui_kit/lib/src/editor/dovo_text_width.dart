// OWNER: UX-07
//
// One-line text measurement for editor chrome that sizes itself to its labels (tool tiles, bars
// planned by priority). Widths are measured at the current text scale, never guessed.

import 'package:flutter/painting.dart';

/// Width of [text] in [style] under [textScaler] (one line), rounded up to whole pixels.
double measureTextWidth(String text, TextStyle style,
    {TextScaler textScaler = TextScaler.noScaling, TextDirection textDirection = TextDirection.ltr}) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width.ceilToDouble();
}
