import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import 'dovo_theme.dart';
import 'dovo_tokens.dart';

/// Paints the inner top-edge highlight of a depth border: a [highlightWidth] crescent in
/// [highlight] along the top of the outline, under the side.
mixin _TopHighlight on OutlinedBorder {
  Color get highlight;
  double get highlightWidth;

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (highlight.a > 0 && highlightWidth > 0 && rect.height > highlightWidth * 2) {
      final outer = getOuterPath(rect, textDirection: textDirection);
      final crescent = Path.combine(ui.PathOperation.difference, outer, outer.shift(Offset(0, highlightWidth)));
      canvas.drawPath(crescent, Paint()..color = highlight);
    }
    super.paint(canvas, rect, textDirection: textDirection);
  }
}

/// An iOS continuous-corner shape ([RoundedSuperellipseBorder]) that also paints the "hairline
/// depth" of §3: a near-transparent [side] and a [highlightWidth] inner line along the top edge in
/// [highlight]. The highlight follows the top corners and fades out down the sides.
///
/// Use it as the `shape` of a [ShapeDecoration] (see [DovoDepth]) or of a Material widget.
class DovoDepthBorder extends RoundedSuperellipseBorder with _TopHighlight {
  const DovoDepthBorder({
    super.side,
    super.borderRadius,
    this.highlight = const Color(0x00FFFFFF),
    this.highlightWidth = 1,
  });

  /// Inner top-edge highlight colour; transparent paints none.
  final Color highlight;
  final double highlightWidth;

  @override
  DovoDepthBorder copyWith({
    BorderSide? side,
    BorderRadiusGeometry? borderRadius,
    Color? highlight,
    double? highlightWidth,
  }) {
    return DovoDepthBorder(
      side: side ?? this.side,
      borderRadius: borderRadius ?? this.borderRadius,
      highlight: highlight ?? this.highlight,
      highlightWidth: highlightWidth ?? this.highlightWidth,
    );
  }

  @override
  ShapeBorder scale(double t) => DovoDepthBorder(
        side: side.scale(t),
        borderRadius: borderRadius * t,
        highlight: highlight,
        highlightWidth: highlightWidth * t,
      );

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is DovoDepthBorder) return _lerp(a, this, t);
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is DovoDepthBorder) return _lerp(this, b, t);
    return super.lerpTo(b, t);
  }

  static DovoDepthBorder _lerp(DovoDepthBorder a, DovoDepthBorder b, double t) => DovoDepthBorder(
        side: BorderSide.lerp(a.side, b.side, t),
        borderRadius: BorderRadiusGeometry.lerp(a.borderRadius, b.borderRadius, t),
        highlight: Color.lerp(a.highlight, b.highlight, t)!,
        highlightWidth: ui.lerpDouble(a.highlightWidth, b.highlightWidth, t)!,
      );

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) return false;
    return other is DovoDepthBorder &&
        other.side == side &&
        other.borderRadius == borderRadius &&
        other.highlight == highlight &&
        other.highlightWidth == highlightWidth;
  }

  @override
  int get hashCode => Object.hash(side, borderRadius, highlight, highlightWidth);

  @override
  String toString() => 'DovoDepthBorder($side, $borderRadius, highlight: $highlight)';
}

/// A circle with the same hairline and inner top highlight as [DovoDepthBorder]: round
/// toolbar buttons (34 pt) and other circular controls.
class DovoCircleDepthBorder extends CircleBorder with _TopHighlight {
  const DovoCircleDepthBorder({super.side, this.highlight = const Color(0x00FFFFFF), this.highlightWidth = 1});

  final Color highlight;
  final double highlightWidth;

  @override
  DovoCircleDepthBorder copyWith({BorderSide? side, double? eccentricity, Color? highlight}) =>
      DovoCircleDepthBorder(side: side ?? this.side, highlight: highlight ?? this.highlight, highlightWidth: highlightWidth);

  @override
  ShapeBorder scale(double t) =>
      DovoCircleDepthBorder(side: side.scale(t), highlight: highlight, highlightWidth: highlightWidth * t);

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is DovoCircleDepthBorder) {
      return DovoCircleDepthBorder(side: BorderSide.lerp(a.side, side, t), highlight: Color.lerp(a.highlight, highlight, t)!);
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is DovoCircleDepthBorder) {
      return DovoCircleDepthBorder(side: BorderSide.lerp(side, b.side, t), highlight: Color.lerp(highlight, b.highlight, t)!);
    }
    return super.lerpTo(b, t);
  }

  @override
  bool operator ==(Object other) =>
      other is DovoCircleDepthBorder &&
      other.runtimeType == runtimeType &&
      other.side == side &&
      other.highlight == highlight &&
      other.highlightWidth == highlightWidth;

  @override
  int get hashCode => Object.hash(side, highlight, highlightWidth);

  @override
  String toString() => 'DovoCircleDepthBorder($side, highlight: $highlight)';
}

/// Ready-made decorations for the §3 "hairline depth" recipes, all with continuous corners.
///
/// Feature code builds surfaces with these instead of hand-rolled [BoxDecoration]s:
/// `Container(decoration: DovoDepth.card(), ...)`. Clip content to the same shape with
/// [DovoDepth.clip] (or `ClipRSuperellipse(borderRadius: ...)`).
abstract final class DovoDepth {
  /// A plain continuous-corner shape with an optional [side]; no highlight.
  static OutlinedBorder shape(BorderRadiusGeometry borderRadius, {BorderSide side = BorderSide.none}) =>
      RoundedSuperellipseBorder(borderRadius: borderRadius, side: side);

  /// A continuous-corner shape with the hairline and the inner top highlight.
  static DovoDepthBorder border({
    BorderRadiusGeometry borderRadius = DovoRadius.cardAll,
    BorderSide side = DovoBorders.hairline,
    Color highlight = DovoColors.highlight,
  }) =>
      DovoDepthBorder(borderRadius: borderRadius, side: side, highlight: highlight);

  /// Card or panel on the black background: [DovoColors.surface], 7 % hairline, 6 % top
  /// highlight and the two-layer card shadow. Radius 16 by default; media cards pass
  /// [DovoRadius.mediaAll], grouped lists [DovoRadius.controlAll].
  static ShapeDecoration card({
    Color color = DovoColors.surface,
    BorderRadiusGeometry borderRadius = DovoRadius.cardAll,
    BorderSide side = DovoBorders.hairline,
    Color highlight = DovoColors.highlight,
    List<BoxShadow> shadows = DovoShadows.card,
  }) =>
      ShapeDecoration(
        color: color,
        shadows: shadows.isEmpty ? null : shadows,
        shape: DovoDepthBorder(borderRadius: borderRadius, side: side, highlight: highlight),
      );

  /// An item raised on a card (field, secondary button, idle pill, toast):
  /// [DovoColors.surfaceElevated], hairline and 6 % highlight, no shadow. Radius 12.
  static ShapeDecoration raised({
    Color color = DovoColors.surfaceElevated,
    BorderRadiusGeometry borderRadius = DovoRadius.controlAll,
    BorderSide side = DovoBorders.hairline,
    Color highlight = DovoColors.highlight,
    List<BoxShadow> shadows = DovoShadows.none,
  }) =>
      card(color: color, borderRadius: borderRadius, side: side, highlight: highlight, shadows: shadows);

  /// The one filled red control: [DovoColors.primary], 18 % top highlight and the raised
  /// shadow. Radius 12.
  static ShapeDecoration primary({
    Color color = DovoColors.primary,
    BorderRadiusGeometry borderRadius = DovoRadius.controlAll,
    List<BoxShadow> shadows = DovoShadows.raised,
  }) =>
      card(
        color: color,
        borderRadius: borderRadius,
        side: BorderSide.none,
        highlight: DovoColors.highlightStrong,
        shadows: shadows,
      );

  /// A round control (34 pt toolbar button): [color] circle with a 6 % top highlight and an
  /// optional hairline.
  static ShapeDecoration circle({
    Color color = DovoColors.surfaceElevated,
    BorderSide side = DovoBorders.hairline,
    Color highlight = DovoColors.highlight,
    List<BoxShadow> shadows = DovoShadows.none,
  }) =>
      ShapeDecoration(
        color: color,
        shadows: shadows.isEmpty ? null : shadows,
        shape: DovoCircleDepthBorder(side: side, highlight: highlight),
      );

  /// The neutral list icon tile (§7): [DovoColors.surfaceElevatedHigher], radius 8, 10 %
  /// hairline and 12 % top highlight.
  static ShapeDecoration iconTile({
    Color color = DovoColors.surfaceElevatedHigher,
    BorderRadiusGeometry borderRadius = DovoRadius.tileAll,
  }) =>
      card(
        color: color,
        borderRadius: borderRadius,
        side: DovoBorders.tile,
        highlight: DovoColors.highlightTile,
        shadows: DovoShadows.none,
      );

  /// The keyboard-only focus ring (2 pt, [DovoColors.focusRing]) as a foreground decoration
  /// on a control of [borderRadius]. When [focused] is false the ring is transparent, so an
  /// [AnimatedContainer] fades it in.
  static ShapeDecoration focusRing({
    required bool focused,
    BorderRadiusGeometry borderRadius = DovoRadius.controlAll,
    bool circle = false,
  }) {
    final side = focused ? DovoBorders.focus : DovoBorders.focus.copyWith(color: const Color(0x00FF5A62));
    return ShapeDecoration(
      shape: circle ? CircleBorder(side: side) : RoundedSuperellipseBorder(borderRadius: borderRadius, side: side),
    );
  }

  /// Clips [child] to a continuous-corner shape of [borderRadius]; use it for thumbnails and
  /// strips inside a card (inner radius = outer radius - padding).
  static Widget clip({required BorderRadius borderRadius, required Widget child}) =>
      ClipRSuperellipse(borderRadius: borderRadius, child: child);
}

/// [edge] (a hairline border) painted on the top and sides only, for a surface whose bottom
/// always meets the screen edge or the keyboard (a sheet, a docked panel): a line there would
/// show across the keyboard. The bottom [lineWidth] of [edge] is left unpainted.
class DovoOpenBottomDecoration extends Decoration {
  const DovoOpenBottomDecoration(this.edge, {this.lineWidth = DovoBorders.width});

  /// The border, drawn on all sides.
  final Decoration edge;

  /// How much of [edge]'s bottom is left unpainted: its line.
  final double lineWidth;

  @override
  EdgeInsetsGeometry get padding => edge.padding;

  @override
  bool hitTest(Size size, Offset position, {TextDirection? textDirection}) =>
      edge.hitTest(size, position, textDirection: textDirection);

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) =>
      _OpenBottomPainter(onChanged == null ? edge.createBoxPainter() : edge.createBoxPainter(onChanged), lineWidth);

  @override
  bool operator ==(Object other) =>
      other is DovoOpenBottomDecoration && other.edge == edge && other.lineWidth == lineWidth;

  @override
  int get hashCode => Object.hash(edge, lineWidth);
}

class _OpenBottomPainter extends BoxPainter {
  _OpenBottomPainter(this._edge, this._lineWidth);

  final BoxPainter _edge;
  final double _lineWidth;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final size = configuration.size;
    if (size == null) return _edge.paint(canvas, offset, configuration);
    canvas
      ..save()
      ..clipRect(Rect.fromLTRB(offset.dx - _lineWidth, offset.dy - _lineWidth, offset.dx + size.width + _lineWidth,
          offset.dy + size.height - _lineWidth));
    _edge.paint(canvas, offset, configuration);
    canvas.restore();
  }

  @override
  void dispose() {
    _edge.dispose();
    super.dispose();
  }
}
