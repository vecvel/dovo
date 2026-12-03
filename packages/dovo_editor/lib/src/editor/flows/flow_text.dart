// Text styles of the editor's flow sheets (Auto captions, export): Figtree only (ARCH §1.3).

import 'package:flutter/widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// Text styles of the flow sheets.
abstract final class FlowText {
  /// Section label.
  static final TextStyle section = DovoTextStyles.label.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary);

  /// Body.
  static final TextStyle body = DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family);

  /// Secondary body.
  static final TextStyle secondary = DovoTextStyles.bodySecondary.copyWith(fontFamily: DovoFonts.family);

  /// Caption.
  static final TextStyle caption = DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, height: 1.35);

  /// Headline.
  static final TextStyle headline = DovoTextStyles.headline.copyWith(fontFamily: DovoFonts.family);

  /// Title.
  static final TextStyle title = DovoTextStyles.title.copyWith(fontFamily: DovoFonts.family);

  /// Big number.
  static final TextStyle big = DovoTextStyles.largeTitle.copyWith(fontFamily: DovoFonts.family, fontSize: 32);
}
