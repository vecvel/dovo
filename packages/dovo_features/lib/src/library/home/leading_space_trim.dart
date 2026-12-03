// OWNER: HOM-05 (EXTENDED: owner 2026-11-22, one top gap on every tab)
//
// Trims space above a page's first content so it starts exactly at the page's top inset: a fixed
// amount, or everything above the first line of text (a section title sits a few points inside its
// header row, which is as tall as its action).

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Drops the top spacing [amount] of a page's first content, so the page's own top padding
/// ([homeTabTopInset]) alone places it: the child is laid out as is and drawn [amount] higher, and
/// its height shrinks by as much. Wrapped around the Home's sections, whichever section shows
/// first is the one trimmed (hidden sections take no space). The child keeps its own pixels: this
/// is a repaint boundary whose paint bounds include the trimmed band, so a section still captures
/// exactly as it does elsewhere.
class LeadingSpaceTrim extends SingleChildRenderObjectWidget {
  const LeadingSpaceTrim({super.key, required this.amount, required super.child})
      : toText = false,
        fallback = 0;

  /// Trims everything above the first line of text inside [child] (a section's title), so the
  /// title, not its header row, starts where the page's inset says. A header row is as tall as
  /// its action and centres the title, so a fixed amount can't do this at every text scale.
  /// [fallback] is trimmed instead when the content leads with something else (an icon, a card).
  const LeadingSpaceTrim.toFirstText({super.key, required super.child, this.fallback = 0})
      : amount = 0,
        toText = true;

  final double amount;
  final bool toText;
  final double fallback;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderLeadingSpaceTrim(amount)
    ..toText = toText
    ..fallback = fallback;

  @override
  void updateRenderObject(BuildContext context, RenderLeadingSpaceTrim renderObject) => renderObject
    ..amount = amount
    ..toText = toText
    ..fallback = fallback;
}

/// Figtree's capital height as a share of the font size.
const double _capHeight = 0.7;

class RenderLeadingSpaceTrim extends RenderProxyBox {
  RenderLeadingSpaceTrim(this._amount);

  double _amount;
  set amount(double value) {
    if (value == _amount) return;
    _amount = value;
    markNeedsLayout();
  }

  double fallback = 0;

  bool _toText = false;
  set toText(bool value) {
    if (value == _toText) return;
    _toText = value;
    markNeedsLayout();
  }

  /// The top of the first paragraph at or below [root], relative to [root]; null when there is none.
  static double? _firstTextTop(RenderBox root) {
    RenderParagraph? found;
    void visit(RenderObject node) {
      if (found != null) return;
      if (node is RenderParagraph) {
        found = node;
        return;
      }
      node.visitChildren(visit);
    }

    visit(root);
    final paragraph = found;
    if (paragraph == null || !paragraph.hasSize) return null;
    final top = MatrixUtils.transformPoint(paragraph.getTransformTo(root), Offset.zero).dy;
    // The capitals' top, not the line box's: a line box has leading and ascent above its
    // capitals, so its title would sit visibly lower than a card edge at the same inset.
    final baseline = paragraph.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final fontSize = paragraph.text.style?.fontSize;
    if (fontSize == null) return top;
    return top + baseline - paragraph.textScaler.scale(fontSize) * _capHeight;
  }

  Offset get _shift => Offset(0, -_amount);

  double _trimmed(double height) => height - _amount < 0 ? 0 : height - _amount;

  @override
  bool get isRepaintBoundary => true;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.loosen().copyWith(minWidth: constraints.minWidth, maxHeight: double.infinity),
        parentUsesSize: true);
    if (_toText) {
      // A section header's title sits a few points inside its row; anything leading with more
      // above its first text (the empty state's icon) keeps the plain section spacing.
      final text = _firstTextTop(child);
      _amount = text != null && text <= fallback + DovoSpacing.lg ? text : fallback;
    }
    size = constraints.constrain(Size(child.size.width, _trimmed(child.size.height)));
  }

  @override
  Rect get paintBounds => Rect.fromLTWH(0, -_amount, size.width, size.height + _amount);

  @override
  double computeMinIntrinsicHeight(double width) => _trimmed(super.computeMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) => _trimmed(super.computeMaxIntrinsicHeight(width));

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child case final child?) context.paintChild(child, offset + _shift);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null) return false;
    return result.addWithPaintOffset(
      offset: _shift,
      position: position,
      hitTest: (result, transformed) => child.hitTest(result, position: transformed),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) => transform.translateByDouble(_shift.dx, _shift.dy, 0, 1);
}
