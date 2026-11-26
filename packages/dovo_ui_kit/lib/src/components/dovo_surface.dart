import 'package:material_ui/material_ui.dart';

import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_row_layout.dart';

/// A rounded surface with §3 hairline depth: continuous corners, a 0.5 pt near-transparent
/// hairline and a 1 px inner top highlight, drawn over the content so clipped thumbnails keep it.
///
/// Use [DovoSurface.card] for a card or panel on the black background (§8).
///
/// Rows inside keep the card's own 12 pt inset: a surface ends the sheet's row bleed
/// ([DovoRowBleed]) for everything it holds.
class DovoSurface extends StatelessWidget {
  const DovoSurface({
    super.key,
    required this.child,
    this.color = DovoColors.surfaceElevated,
    this.borderRadius = DovoRadius.lgAll,
    this.border = true,
    this.borderColor = DovoColors.hairline,
    this.shadow = DovoShadow.none,
    this.padding,
    this.margin,
    this.clip = true,
    this.width,
    this.height,
    this.constraints,
    this.highlight = DovoColors.highlight,
  });

  /// A card or panel on the background: [DovoColors.surface], radius 16 (pass
  /// [DovoRadius.mediaAll] for media cards, [DovoRadius.controlAll] for grouped lists)
  /// and the two-layer card shadow.
  const DovoSurface.card({
    super.key,
    required this.child,
    this.color = DovoColors.surface,
    this.borderRadius = DovoRadius.cardAll,
    this.border = true,
    this.borderColor = DovoColors.hairline,
    this.shadow = DovoShadow.card,
    this.padding,
    this.margin,
    this.clip = true,
    this.width,
    this.height,
    this.constraints,
    this.highlight = DovoColors.highlight,
  });

  final Widget child;

  /// Must be opaque; the default text/icon color is derived from it.
  final Color color;
  final BorderRadius borderRadius;
  final bool border;
  final Color borderColor;
  final DovoShadow shadow;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final bool clip;
  final double? width;
  final double? height;
  final BoxConstraints? constraints;

  /// Inner top-edge highlight; drawn only with [border]. Transparent turns it off.
  final Color highlight;

  @override
  Widget build(BuildContext context) {
    final foreground = DovoColors.foregroundOn(color);
    final shadows = shadow.boxShadows;
    return Container(
      width: width,
      height: height,
      margin: margin,
      constraints: constraints,
      clipBehavior: clip ? Clip.antiAlias : Clip.none,
      decoration: ShapeDecoration(
        color: color,
        shape: DovoDepth.shape(borderRadius),
        shadows: shadows.isEmpty ? null : shadows,
      ),
      foregroundDecoration: border
          ? ShapeDecoration(
              shape: DovoDepthBorder(
                borderRadius: borderRadius,
                side: BorderSide(color: borderColor, width: DovoBorders.width),
                highlight: highlight,
              ),
            )
          : null,
      padding: padding,
      child: IconTheme.merge(
        data: IconThemeData(color: foreground),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: foreground),
          child: DovoRowBleed(padding: 0, child: child),
        ),
      ),
    );
  }
}
