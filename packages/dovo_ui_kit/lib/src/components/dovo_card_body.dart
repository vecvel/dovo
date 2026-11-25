// The body of a media card (owner 2026-11-26): the picture on top at the card's width, the details
// under it at their own height. When the card is given more height than that (a grid tile, a row
// of cards made as tall as its tallest), the details sit centred in what is left under the picture
// rather than pinned to its edge; given no height (a list), the card is exactly as tall as both.
//
// Unlike a LayoutBuilder or an Expanded, it measures its intrinsic sizes, so rows that size their
// cards with IntrinsicHeight keep working.

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// [picture] over [details], the details centred in any height left under the picture.
class DovoCardBody extends MultiChildRenderObjectWidget {
  /// The body of a card.
  DovoCardBody({super.key, required Widget picture, required Widget details}) : super(children: [picture, details]);

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCardBody();
}

class _CardBodyParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCardBody extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CardBodyParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CardBodyParentData> {
  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CardBodyParentData) child.parentData = _CardBodyParentData();
  }

  RenderBox get _picture => firstChild!;
  RenderBox get _details => childAfter(firstChild!)!;

  @override
  double computeMinIntrinsicWidth(double height) =>
      math.max(_picture.getMinIntrinsicWidth(double.infinity), _details.getMinIntrinsicWidth(double.infinity));

  @override
  double computeMaxIntrinsicWidth(double height) =>
      math.max(_picture.getMaxIntrinsicWidth(double.infinity), _details.getMaxIntrinsicWidth(double.infinity));

  @override
  double computeMinIntrinsicHeight(double width) =>
      _picture.getMinIntrinsicHeight(width) + _details.getMinIntrinsicHeight(width);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _picture.getMaxIntrinsicHeight(width) + _details.getMaxIntrinsicHeight(width);

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final width = constraints.maxWidth;
    final inner = BoxConstraints(minWidth: width, maxWidth: width);
    final natural = _picture.getDryLayout(inner).height + _details.getDryLayout(inner).height;
    return constraints.constrain(Size(width, natural));
  }

  @override
  void performLayout() {
    final width = constraints.maxWidth;
    final inner = BoxConstraints(minWidth: width, maxWidth: width);
    _picture.layout(inner, parentUsesSize: true);
    _details.layout(inner, parentUsesSize: true);
    final natural = _picture.size.height + _details.size.height;
    size = constraints.constrain(Size(width, natural));
    // The height left under the picture, the details centred in it (never above the picture).
    final room = size.height - _picture.size.height;
    (_picture.parentData! as _CardBodyParentData).offset = Offset.zero;
    (_details.parentData! as _CardBodyParentData).offset =
        Offset(0, _picture.size.height + math.max(0, room - _details.size.height) / 2);
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
