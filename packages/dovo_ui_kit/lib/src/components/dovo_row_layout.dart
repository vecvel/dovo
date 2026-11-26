// The one layout every list row follows (owner 2026-11-26): 12 pt from the card's edges to what
// the row draws on all four sides, a 28 pt leading on one line and 40 pt on two (both make the
// same 12 pt above and below), and a divider that starts under the text.

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_list_tile.dart' show DovoGroupScope;

/// A trailing control whose tap target reaches past what it draws (a 44 pt target around a
/// 20 pt glyph, a text button's padding). A row insets what the control draws, not its target,
/// from its end edge.
abstract interface class DovoEdgeBleed {
  /// How far the tap target reaches past the drawn control at its end side.
  double edgeBleed(BuildContext context);
}

/// The numbers of the row layout.
abstract final class DovoRowMetrics {
  /// From the card's edges to what the row draws, on every side.
  static const double inset = 12;

  /// Between the leading and the text.
  static const double gap = 12;

  /// Between the text and the trailing control.
  static const double trailingGap = 8;

  /// The leading picture or icon tile: 28 pt beside one line, 40 pt beside two.
  static double leadingSize({required bool twoLine}) => twoLine ? 40 : 28;

  /// The row's end padding for [trailing]: [inset] less the part of its target past what it draws.
  static double endInset(BuildContext context, Widget? trailing) => switch (trailing) {
        final DovoEdgeBleed control => math.max(0, inset - control.edgeBleed(context)),
        _ => inset,
      };

  /// The tap target past a 44 pt-target icon of [drawn] size.
  static double targetBleed(BuildContext context, double drawn) {
    final hit = context.isTouchPlatform ? math.max(drawn, DovoSpacing.minTapTarget) : drawn;
    return (hit - drawn) / 2;
  }
}

/// The size a row gives its leading; a [DovoIconTile] without its own size takes it.
class DovoRowLeadingScope extends InheritedWidget {
  const DovoRowLeadingScope({super.key, required this.size, required super.child});

  /// The leading's side.
  final double size;

  /// The leading size of the row at [context], or null outside a row.
  static double? sizeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoRowLeadingScope>()?.size;

  @override
  bool updateShouldNotify(DovoRowLeadingScope oldWidget) => oldWidget.size != size;
}

/// The chevron of a row that opens another page.
class DovoRowChevron extends StatelessWidget {
  const DovoRowChevron({super.key});

  @override
  Widget build(BuildContext context) =>
      const DovoIcon(DovoIcons.chevronRight, size: 20, color: DovoColors.chevron);
}

/// The frame of a list row: [leading] in its square slot, [content] (the texts) and [trailing],
/// with the row insets, [minHeight] and the divider above it inside a grouped card. [padding]
/// replaces the insets for rows laid out differently (an indented folder tree).
class DovoRowFrame extends StatelessWidget {
  const DovoRowFrame({
    super.key,
    required this.content,
    required this.twoLine,
    this.leading,
    this.trailing,
    this.dense = false,
    this.padding,
    this.endBleedFrom,
  });

  final Widget content;

  /// Whether the texts take two lines (title and subtitle): it sets the leading's size.
  final bool twoLine;
  final Widget? leading;
  final Widget? trailing;

  /// A compact row (sheets and menus): 8 pt above and below.
  final bool dense;
  final EdgeInsetsGeometry? padding;

  /// The control at the very end when [trailing] is a group (a value before a button): the end
  /// inset follows what it draws. Defaults to [trailing].
  final Widget? endBleedFrom;

  @override
  Widget build(BuildContext context) {
    final leadingSize = DovoRowMetrics.leadingSize(twoLine: twoLine);
    final vertical = dense ? DovoSpacing.sm : DovoRowMetrics.inset;
    final custom = padding != null;
    final end = custom ? 0.0 : DovoRowMetrics.endInset(context, endBleedFrom ?? trailing);
    // The text side: texts, then the trailing control outside the vertical insets (its 44 pt
    // target never makes the row taller than the texts and leading do), then the end inset. It
    // is never shorter than the row, so the divider on its top edge is the row's top edge and
    // starts under the text whatever the leading's width.
    Widget side = ConstrainedBox(
      constraints: BoxConstraints(minHeight: leadingSize + 2 * vertical),
      child: Row(
        children: [
          Expanded(
            child: Padding(
              padding: custom ? EdgeInsets.zero : EdgeInsets.symmetric(vertical: vertical),
              child: content,
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: DovoRowMetrics.trailingGap),
            trailing!,
          ],
          SizedBox(width: end),
        ],
      ),
    );
    if (DovoGroupScope.dividedOf(context)) {
      side = Stack(
        children: [
          side,
          const PositionedDirectional(
            top: 0,
            start: 0,
            end: 0,
            child: SizedBox(height: DovoBorders.width, child: ColoredBox(color: DovoColors.divider)),
          ),
        ],
      );
    }
    return Padding(
      padding: padding ?? const EdgeInsetsDirectional.only(start: DovoRowMetrics.inset),
      child: Row(
        children: [
          if (leading != null) ...[
            // At least the leading size; a wider picture (a signature) keeps its width.
            ConstrainedBox(
              constraints: BoxConstraints(minWidth: leadingSize, minHeight: leadingSize),
              child: Center(widthFactor: 1, child: DovoRowLeadingScope(size: leadingSize, child: leading!)),
            ),
            const SizedBox(width: DovoRowMetrics.gap),
          ],
          Expanded(child: side),
        ],
      ),
    );
  }
}

/// The side padding of a sheet or panel whose content holds rows outside any card. A row there
/// reaches over that padding by its own inset, so its icon and text line up with the rest of the
/// content (the title, chips and notes) instead of sitting 12 pt further in; its selection fill
/// then spans nearly the sheet's width. Rows inside a card ([DovoGroupScope]) keep their inset.
class DovoRowBleed extends InheritedWidget {
  const DovoRowBleed({super.key, required this.padding, required super.child});

  /// The content's side padding (the most a row may reach over).
  final double padding;

  /// How far a row outside a card reaches over the padding at [context] (0 outside a sheet).
  static double of(BuildContext context) {
    if (DovoGroupScope.inCardOf(context)) return 0;
    final padding = context.dependOnInheritedWidgetOfExactType<DovoRowBleed>()?.padding ?? 0;
    return math.min(DovoRowMetrics.inset, padding);
  }

  /// [row], widened by [of] on both sides.
  static Widget wrap(BuildContext context, Widget row) {
    final bleed = of(context);
    return bleed <= 0 ? row : _RowBleedBox(bleed: bleed, child: row);
  }

  /// [child] widened over the whole side padding at [context], so a bar inside the content (a
  /// sheet header drawn by the content itself) runs from edge to edge of the sheet.
  static Widget edgeToEdge(BuildContext context, Widget child) {
    final padding = context.dependOnInheritedWidgetOfExactType<DovoRowBleed>()?.padding ?? 0;
    return padding <= 0 ? child : _RowBleedBox(bleed: padding, child: child);
  }

  @override
  bool updateShouldNotify(DovoRowBleed oldWidget) => oldWidget.padding != padding;
}

class _RowBleedBox extends SingleChildRenderObjectWidget {
  const _RowBleedBox({required this.bleed, required super.child});

  final double bleed;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRowBleed(bleed);

  @override
  void updateRenderObject(BuildContext context, _RenderRowBleed renderObject) => renderObject.bleed = bleed;
}

/// Lays its child out [bleed] wider on both sides and paints it shifted by -[bleed]; it takes the
/// parent's width and the child's height. Taps in the widened margins don't reach the child.
class _RenderRowBleed extends RenderProxyBox {
  _RenderRowBleed(this._bleed);

  double _bleed;
  set bleed(double value) {
    if (value == _bleed) return;
    _bleed = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final width = constraints.maxWidth;
    child.layout(
      BoxConstraints(
        minWidth: width.isFinite ? width + 2 * _bleed : 0,
        maxWidth: width.isFinite ? width + 2 * _bleed : double.infinity,
        minHeight: constraints.minHeight,
        maxHeight: constraints.maxHeight,
      ),
      parentUsesSize: true,
    );
    size = constraints.constrain(Size(width.isFinite ? width : child.size.width - 2 * _bleed, child.size.height));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child != null) context.paintChild(child, offset.translate(-_bleed, 0));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null) return false;
    return result.addWithPaintOffset(
      offset: Offset(-_bleed, 0),
      position: position,
      hitTest: (result, transformed) => child.hitTest(result, position: transformed),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) => transform.translateByDouble(-_bleed, 0, 0, 1);
}
