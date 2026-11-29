import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'dovo_row_layout.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_pressable.dart';
import '../icons/dovo_icon.dart';

/// [toolbar] is the §7 round toolbar button: a 34 pt `surfaceElevated` circle with a 6 % top
/// highlight and a 17 pt glyph (use `DovoIconButton.toolbar`).
enum DovoIconButtonVariant { plain, filled, tonal, primary, toolbar }

class DovoIconButton extends StatelessWidget implements DovoEdgeBleed {
  const DovoIconButton({
    super.key,
    required IconData this.icon,
    required this.onPressed,
    this.variant = DovoIconButtonVariant.plain,
    this.size = DovoControlSizes.md,
    this.iconSize,
    this.color,
    this.tooltip,
    this.semanticLabel,
    this.selected = false,
    this.onLongPress,
  }) : glyph = null;

  /// §7 round toolbar button: 34 pt [DovoColors.surfaceElevated] circle, 17 pt glyph, 44 pt
  /// hit area on touch. [accent] colours the glyph [DovoColors.primaryLight] (the add/import
  /// button). Give it a [tooltip].
  const DovoIconButton.toolbar({
    super.key,
    required IconData this.icon,
    required this.onPressed,
    this.tooltip,
    this.semanticLabel,
    this.selected = false,
    this.onLongPress,
    bool accent = false,
  })  : glyph = null,
        variant = DovoIconButtonVariant.toolbar,
        size = toolbarSize,
        iconSize = DovoIconSizes.toolbar,
        color = accent ? DovoColors.primaryLight : null;

  /// §7 round toolbar button carrying a custom [glyph] (e.g. animated painters) inside
  /// the same 34 pt raised `surfaceElevated` circle as [DovoIconButton.toolbar].
  const DovoIconButton.toolbarCustom({
    super.key,
    required Widget this.glyph,
    required this.onPressed,
    this.tooltip,
    this.semanticLabel,
    this.selected = false,
    this.onLongPress,
  })  : icon = null,
        variant = DovoIconButtonVariant.toolbar,
        size = toolbarSize,
        iconSize = DovoIconSizes.toolbar,
        color = null;

  /// Visual diameter of [DovoIconButton.toolbar].
  static const double toolbarSize = DovoControlSizes.toolbar;

  final IconData? icon;
  final Widget? glyph;
  final VoidCallback? onPressed;
  final DovoIconButtonVariant variant;

  /// Visual circle diameter; the hit area is at least 44 on touch platforms.
  final double size;
  final double? iconSize;

  final Color? color;
  final String? tooltip;
  final String? semanticLabel;
  final bool selected;
  final VoidCallback? onLongPress;

  Color get _background {
    if (selected && variant == DovoIconButtonVariant.plain) return DovoColors.primaryTonal;
    return switch (variant) {
      DovoIconButtonVariant.plain => const Color(0x00FFFFFF),
      DovoIconButtonVariant.filled || DovoIconButtonVariant.toolbar => DovoColors.surfaceElevated,
      DovoIconButtonVariant.tonal => DovoColors.primaryTonal,
      DovoIconButtonVariant.primary => DovoColors.primary,
    };
  }

  Color get _foreground {
    if (color != null) return color!;
    return switch (variant) {
      DovoIconButtonVariant.plain => selected ? DovoColors.primaryLight : DovoColors.textPrimary,
      DovoIconButtonVariant.tonal => DovoColors.primaryLight,
      DovoIconButtonVariant.filled || DovoIconButtonVariant.primary => DovoColors.foregroundOn(_background),
      DovoIconButtonVariant.toolbar => selected ? DovoColors.primaryLight : DovoColors.textPrimary,
    };
  }

  /// Raised circles (filled, toolbar) get the hairline and top highlight; primary gets the
  /// strong highlight; plain and tonal are a bare fill.
  ShapeDecoration _decoration(Color fill) {
    return switch (variant) {
      DovoIconButtonVariant.filled || DovoIconButtonVariant.toolbar => DovoDepth.circle(color: fill),
      DovoIconButtonVariant.primary =>
        DovoDepth.circle(color: fill, side: BorderSide.none, highlight: DovoColors.highlightStrong),
      _ => ShapeDecoration(color: fill, shape: const CircleBorder()),
    };
  }

  /// What a row insets from its end: the glyph of a plain button, else its circle.
  @override
  double edgeBleed(BuildContext context) => dovoIconButtonBleed(context, variant: variant, size: size, iconSize: iconSize);

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null || onLongPress != null;
    final hit = context.isTouchPlatform ? math.max(size, DovoSpacing.minTapTarget) : size;
    final background = _background;
    final foreground = _foreground;

    return DovoPressable.builder(
      onTap: onPressed,
      onLongPress: onLongPress,
      tooltip: tooltip,
      semanticLabel: semanticLabel ?? tooltip,
      selected: selected ? true : null,
      builder: (context, state) {
        final circle = AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: _decoration(dovoInteractiveFill(background, state)),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
          child: glyph ?? DovoIcon(icon!, size: iconSize ?? size * 0.5, color: foreground),
        );
        return dovoDimmed(
          enabled,
          SizedBox(width: hit, height: hit, child: Center(child: circle)),
        );
      },
    );
  }
}

/// How far an icon button's tap target reaches past what it draws: the glyph of a plain button,
/// the circle of the others.
double dovoIconButtonBleed(BuildContext context,
        {required DovoIconButtonVariant variant, required double size, double? iconSize}) =>
    DovoRowMetrics.targetBleed(context, variant == DovoIconButtonVariant.plain ? iconSize ?? size * 0.5 : size);
