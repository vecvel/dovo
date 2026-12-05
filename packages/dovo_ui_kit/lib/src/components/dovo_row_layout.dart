// The one layout every list row follows (owner 2026-11-26): 12 pt from the card's edges to what
// the row draws on all four sides, a 28 pt leading on one line and 40 pt on two (both make the
// same 12 pt above and below), and a divider that starts under the text.

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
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
  static double leadingSize({required bool twoLine}) =>
      twoLine ? DovoControlSizes.md : DovoControlSizes.compactLogo;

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
      const DovoIcon(DovoIcons.chevronRight, size: DovoIconSizes.lg, color: DovoColors.chevron);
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
            // At least the leading size; a wider or taller picture (a signature) keeps its size and
            // the row's inset above and below it, so the row grows rather than the inset shrinking.
            // A bare icon keeps the one-line slot beside two lines too: only tiles and pictures
            // grow, so every icon and text in a list starts at the same x.
            Padding(
              padding: EdgeInsets.symmetric(vertical: custom ? 0 : vertical),
              child: ConstrainedBox(
                constraints: leading is Icon
                    ? BoxConstraints(minWidth: DovoRowMetrics.leadingSize(twoLine: false), minHeight: leadingSize)
                    : BoxConstraints(minWidth: leadingSize, minHeight: leadingSize),
                child: Center(widthFactor: 1, child: DovoRowLeadingScope(size: leadingSize, child: leading!)),
              ),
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

/// The side padding a sideways strip (a row of chips) scrolls over, so it runs to the panel's
/// edges while its first item lines up with the content. A sheet's [DovoRowBleed] gives it; a page
/// with its own side padding provides this.
class DovoStripBleed extends InheritedWidget {
  const DovoStripBleed({super.key, required this.padding, required super.child});

  /// The content's side padding.
  final double padding;

  /// How far a strip at [context] may reach over the padding on each side.
  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoStripBleed>()?.padding ??
      context.dependOnInheritedWidgetOfExactType<DovoRowBleed>()?.padding ??
      0;

  /// [child] widened by [of] on both sides.
  static Widget wrap(BuildContext context, Widget child) {
    final bleed = of(context);
    return bleed <= 0 ? child : _RowBleedBox(bleed: bleed, strip: true, child: child);
  }

  @override
  bool updateShouldNotify(DovoStripBleed oldWidget) => oldWidget.padding != padding;
}

class _RowBleedBox extends SingleChildRenderObjectWidget {
  const _RowBleedBox({required this.bleed, this.strip = false, required super.child});

  final double bleed;

  /// A sideways strip (a row of pills) rather than a list row: a sheet's top gap measures the
  /// pills it draws instead of a row's inset.
  final bool strip;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRowBleed(bleed, strip: strip);

  @override
  void updateRenderObject(BuildContext context, _RenderRowBleed renderObject) => renderObject
    ..bleed = bleed
    ..strip = strip;
}

/// Lays its child out [bleed] wider on both sides and paints it shifted by -[bleed]; it takes the
/// parent's width and the child's height. Taps in the widened margins don't reach the child.
class _RenderRowBleed extends RenderProxyBox {
  _RenderRowBleed(this._bleed, {this.strip = false});

  bool strip;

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


/// Marks what [child] draws as starting [inset] below its top edge (a section header's top
/// padding), so [DovoSheetTopGap] can measure the gap under a sheet's header line to it.
class DovoTopInset extends SingleChildRenderObjectWidget {
  const DovoTopInset({super.key, required this.inset, required super.child});

  /// From the child's top to what it draws.
  final double inset;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTopInset(inset);

  @override
  void updateRenderObject(BuildContext context, _RenderTopInset renderObject) => renderObject.inset = inset;
}

class _RenderTopInset extends RenderProxyBox {
  _RenderTopInset(this._inset);

  double _inset;
  double get inset => _inset;
  set inset(double value) {
    if (value == _inset) return;
    _inset = value;
    markParentNeedsLayout();
  }
}

/// The space between a sheet's header line and its content: [gap] (12 pt, the padding rule)
/// measured to what the content draws first. A row outside a card draws its icon and text 12 pt
/// inside its own frame, and a section header after its top padding, so they get no more space;
/// a card, picker, field or note sits [gap] under the line. Content is never moved up.
class DovoSheetTopGap extends SingleChildRenderObjectWidget {
  const DovoSheetTopGap({super.key, this.gap = DovoRowMetrics.inset, required super.child});

  /// Line to what is drawn.
  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSheetTopGap(gap);

  @override
  void updateRenderObject(BuildContext context, _RenderSheetTopGap renderObject) => renderObject.gap = gap;
}

class _RenderSheetTopGap extends RenderProxyBox {
  _RenderSheetTopGap(this._gap);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  /// Where the child sits under this box's top (negative only to tuck a section header's top
  /// padding under the line).
  double _shift = 0;

  /// How far below the child's top its first drawn thing starts, as measured after the last frame
  /// (null: not measured yet, or nothing to tell), and whether that is a section header (whose
  /// empty top padding may go under the line).
  ({double top, bool headerOnly})? _drawn;
  bool _measureScheduled = false;

  /// How far below the child's top its first drawn thing starts (a row's icon and text, a section
  /// header's title, a card's edge, a picture or a line of text, after any padding or spacer
  /// above them), or null when that can't be told. Only called once the frame is laid out.
  ({double top, bool headerOnly})? _firstDrawn(RenderBox child) {
    double topOf(RenderObject node) => MatrixUtils.transformPoint(node.getTransformTo(child), Offset.zero).dy;
    // Depth first, children in order: the first marked row or header, or the first thing that
    // paints; empty spacers (a SizedBox, a Padding with nothing in it) are passed over, and so is a
    // background as tall as the whole content (a panel's fill), whose children are looked at.
    ({double top, bool headerOnly})? visit(RenderObject node, int depth) {
      if (depth > 64 || !node.attached) return null;
      if (node is RenderBox && !node.hasSize) return null;
      if (node is _RenderRowBleed && !node.strip) return (top: topOf(node) + DovoRowMetrics.inset, headerOnly: false);
      if (node is _RenderTopInset) return (top: topOf(node) + node.inset, headerOnly: true);
      final paints = node is RenderDecoratedBox || node is RenderPhysicalModel || node is RenderPhysicalShape ||
          node is RenderParagraph || node is RenderImage || node is RenderCustomPaint || node is RenderEditable ||
          node is RenderClipRRect || node is RenderClipRSuperellipse;
      bool isPlainFill(RenderObject n) {
        if (n is! RenderDecoratedBox) return false;
        final d = n.decoration;
        return d is BoxDecoration &&
            d.border == null &&
            d.borderRadius == null &&
            d.boxShadow == null &&
            d.shape == BoxShape.rectangle;
      }

      final background =
          node is RenderBox && node.size.height >= child.size.height - 0.5 && node is! RenderParagraph && isPlainFill(node);
      if (paints && !background) return (top: topOf(node), headerOnly: false);
      ({double top, bool headerOnly})? found;
      node.visitChildren((c) => found ??= visit(c, depth + 1));
      // Content in a scroll view (a sheet that scrolls under pinned buttons) is measured where it
      // rests, not where it has scrolled to, or the gap would follow the scroll.
      if (found case (:final top, :final headerOnly) when node is RenderAbstractViewport) {
        double scrolled = 0;
        if (node is RenderViewportBase) {
          if (node.axis == Axis.vertical) scrolled = node.axisDirection == AxisDirection.down ? node.offset.pixels : -node.offset.pixels;
        } else {
          // A single-child scroll view: its child's top sits the scrolled distance above its own.
          node.visitChildren((c) => scrolled = topOf(node) - topOf(c));
        }
        return (top: top + scrolled, headerOnly: headerOnly);
      }
      return found;
    }

    return visit(child, 0);
  }

  /// Measures what the child draws first once the frame is done, and lays out again when the
  /// gap has to change (the content moves; it isn't laid out again).
  void _scheduleMeasure() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      final child = this.child;
      if (!attached || child == null || !child.hasSize) return;
      final drawn = _firstDrawn(child);
      if (drawn?.headerOnly != _drawn?.headerOnly || ((drawn?.top ?? -1) - (_drawn?.top ?? -1)).abs() > 0.25) {
        _drawn = drawn;
        markNeedsLayout();
      }
    });
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final drawn = _drawn;
    // Only ever adds space: content that already starts 12 pt or more down (a row, a section
    // header, its own padding) stays where it is.
    _shift = switch (drawn) {
      null => _gap,
      // A section header's empty top padding may go under the line, so its title sits 12 pt down.
      (:final top, headerOnly: true) => _gap - top,
      (:final top, headerOnly: false) => (_gap - top).clamp(0.0, _gap),
    };
    // In a bounded space (a panel) the child gets the height the shift leaves, so its foot stays at
    // the bottom.
    final inner = constraints.hasBoundedHeight
        ? constraints.copyWith(minHeight: 0, maxHeight: math.max(0.0, constraints.maxHeight - _shift))
        : constraints.copyWith(minHeight: 0);
    child.layout(inner, parentUsesSize: true);
    (child.parentData! as BoxParentData).offset = Offset(0, _shift);
    size = constraints.constrain(Size(child.size.width, math.max(0.0, child.size.height + _shift)));
    _scheduleMeasure();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child != null) context.paintChild(child, offset.translate(0, _shift));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null) return false;
    return result.addWithPaintOffset(
      offset: Offset(0, _shift),
      position: position,
      hitTest: (result, transformed) => child.hitTest(result, position: transformed),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) => transform.translateByDouble(0, _shift, 0, 1);

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! BoxParentData) child.parentData = BoxParentData();
  }
}
