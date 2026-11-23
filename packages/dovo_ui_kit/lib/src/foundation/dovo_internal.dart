import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

import '../components/dovo_pressable.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

// Owner rule: hover and press paint nothing on controls. Only hardware-keyboard focus
// (onShowFocusHighlight) tints the fill. Brighter fills (primary, accents) darken so their white
// labels keep >= 4.5:1; dark surfaces lighten, which only increases contrast.
Color dovoInteractiveFill(Color base, DovoPressState state) {
  if (!state.focused) return base;
  final darken = Color.alphaBlend(base, DovoColors.background).computeLuminance() > 0.1;
  // A 3 % lift on dark fills: the 2 pt focus ring carries the state, and secondary text on the
  // brightest fill (fieldActive) keeps 4.5:1.
  return Color.alphaBlend(darken ? const Color(0x1A000000) : const Color(0x08FFFFFF), base);
}

/// Grows the layout to the 44pt minimum height on touch platforms; the visual stays centered.
Widget dovoTapTarget(BuildContext context, Widget child) {
  if (!context.isTouchPlatform) return child;
  return DovoMinHeightCenter(minHeight: DovoSpacing.minTapTarget, child: child);
}

Widget dovoDimmed(bool enabled, Widget child) {
  return enabled ? child : Opacity(opacity: DovoColors.disabledOpacity, child: child);
}

/// Overlays and routes sit outside any Scaffold, so they need their own text defaults.
Widget dovoOverlayScope(BuildContext context, Widget child) {
  final base = Theme.of(context).textTheme.bodyLarge ?? DovoTextStyles.body;
  return Material(
    type: MaterialType.transparency,
    textStyle: base.merge(DovoTextStyles.body),
    child: child,
  );
}

/// Passes width constraints through untouched and centers the child in at least [minHeight].
class DovoMinHeightCenter extends SingleChildRenderObjectWidget {
  const DovoMinHeightCenter({super.key, required this.minHeight, super.child});

  final double minHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderMinHeightCenter(minHeight);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderMinHeightCenter).minHeight = minHeight;
  }
}

class _RenderMinHeightCenter extends RenderShiftedBox {
  _RenderMinHeightCenter(this._minHeight) : super(null);

  double _minHeight;
  set minHeight(double value) {
    if (value == _minHeight) return;
    _minHeight = value;
    markNeedsLayout();
  }

  BoxConstraints _childConstraints(BoxConstraints constraints) => constraints.copyWith(minHeight: 0);

  Size _sizeFor(BoxConstraints constraints, Size childSize) {
    return constraints.constrain(Size(childSize.width, math.max(childSize.height, _minHeight)));
  }

  @override
  double computeMinIntrinsicWidth(double height) => child?.getMinIntrinsicWidth(height) ?? 0;

  @override
  double computeMaxIntrinsicWidth(double height) => child?.getMaxIntrinsicWidth(height) ?? 0;

  @override
  double computeMinIntrinsicHeight(double width) =>
      math.max(_minHeight, child?.getMinIntrinsicHeight(width) ?? 0);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      math.max(_minHeight, child?.getMaxIntrinsicHeight(width) ?? 0);

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    final childSize = child?.getDryLayout(_childConstraints(constraints)) ?? Size.zero;
    return _sizeFor(constraints, childSize);
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = _sizeFor(constraints, Size.zero);
      return;
    }
    child.layout(_childConstraints(constraints), parentUsesSize: true);
    size = _sizeFor(constraints, child.size);
    (child.parentData! as BoxParentData).offset = Offset(
      (size.width - child.size.width) / 2,
      (size.height - child.size.height) / 2,
    );
  }
}
