import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import 'dovo_row_layout.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_button.dart';

class DovoSectionHeader extends StatelessWidget {
  const DovoSectionHeader(
    this.title, {
    super.key,
    this.subtitle,
    this.action,
    EdgeInsetsGeometry? padding,
    this.large = false,
    this.actionLabel,
    this.onAction,
  }) : padding = padding ?? (large ? const EdgeInsets.fromLTRB(0, DovoSpacing.section, 0, 8) : const EdgeInsets.fromLTRB(0, 16, 0, 8));

  /// A §8 Home/tab section header: 20/700 white title, [DovoSpacing.section] (20) above and 8 below, with an optional
  /// `primaryLight` text action ("See all", "New", "Add").
  const DovoSectionHeader.large(
    this.title, {
    super.key,
    this.subtitle,
    this.action,
    this.actionLabel,
    this.onAction,
    this.padding = const EdgeInsets.fromLTRB(0, DovoSpacing.section, 0, 8),
  }) : large = true;

  final String title;
  final String? subtitle;

  /// Trailing widget (e.g. a small ghost DovoButton). It gets whatever the title doesn't
  /// need, and at least half the width. Takes precedence over [actionLabel].
  final Widget? action;
  final EdgeInsetsGeometry padding;

  /// Uses [DovoTextStyles.sectionHeader] (20/700 white) instead of the compact 13/600 grey
  /// group label.
  final bool large;

  /// Label of a `primaryLight` text action ([DovoButton.text]) at the end of the header.
  final String? actionLabel;
  final VoidCallback? onAction;

  TextStyle get _style => large ? DovoTextStyles.sectionHeader : _titleStyle;

  Widget? get _action {
    if (action != null) return action;
    if (actionLabel == null) return null;
    return DovoButton.text(label: actionLabel!, size: DovoButtonSize.sm, onPressed: onAction);
  }

  static const TextStyle _titleStyle = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.2,
    color: DovoColors.textSecondary,
  );

  double _titleWidth(BuildContext context) {
    final painter = TextPainter(
      text: TextSpan(text: title, style: DefaultTextStyle.of(context).style.merge(_style)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final action = _action;
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: _style),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 2),
          Text(
            subtitle!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: DovoTextStyles.caption,
          ),
        ],
      ],
    );

    final top = padding.resolve(Directionality.of(context)).top;
    final header = Padding(
      padding: padding,
      child: action == null
          ? Align(alignment: AlignmentDirectional.centerStart, child: text)
          : LayoutBuilder(
              builder: (context, constraints) {
                final available = constraints.maxWidth;
                final maxAction = available.isFinite
                    ? math.max(available / 2, available - 12 - _titleWidth(context))
                    : double.infinity;
                return Row(
                  children: [
                    Expanded(child: text),
                    const SizedBox(width: 12),
                    // Centred on the title without making the row taller (owner 2026-11-24): the
                    // title keeps its 8 pt to the content, the action its full touch area.
                    _ActionSlot(
                      child: ConstrainedBox(constraints: BoxConstraints(maxWidth: maxAction), child: action),
                    ),
                  ],
                );
              },
            ),
    );
    // What it draws starts after its top padding (a sheet measures the gap under its line to it).
    if (action == null) return DovoTopInset(inset: top, child: header);
    final insets = padding.resolve(Directionality.of(context));
    return DovoTopInset(inset: top, child: _HeaderHitSlop(top: insets.top, bottom: insets.bottom, child: header));
  }
}

/// Lays [child] out at its own height but takes no height in the row: it is centred on the row
/// and may reach above and below it, where it still paints and takes taps.
class _ActionSlot extends SingleChildRenderObjectWidget {
  const _ActionSlot({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderActionSlot();
}

class _RenderActionSlot extends RenderProxyBox {
  Offset get _childOffset => Offset(0, -child!.size.height / 2);

  @override
  double computeMinIntrinsicHeight(double width) => 0;

  @override
  double computeMaxIntrinsicHeight(double width) => 0;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(BoxConstraints(maxWidth: constraints.maxWidth), parentUsesSize: true);
    size = constraints.constrain(Size(child.size.width, 0));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child != null) context.paintChild(child!, offset + _childOffset);
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) =>
      transform.translateByDouble(_childOffset.dx, _childOffset.dy, 0, 1);

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null || position.dx < 0 || position.dx > size.width) return false;
    final hit = result.addWithPaintOffset(
      offset: _childOffset,
      position: position,
      hitTest: (result, transformed) => child.hitTest(result, position: transformed),
    );
    if (hit) result.add(BoxHitTestEntry(this, position));
    return hit;
  }
}

/// Sends a tap in the header's top or bottom padding to the row at the same x, so the action keeps
/// its full touch area although the row is only as tall as the title.
class _HeaderHitSlop extends SingleChildRenderObjectWidget {
  const _HeaderHitSlop({required this.top, required this.bottom, required super.child});

  final double top;
  final double bottom;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeaderHitSlop(top, bottom);

  @override
  void updateRenderObject(BuildContext context, _RenderHeaderHitSlop renderObject) => renderObject
    ..top = top
    ..bottom = bottom;
}

class _RenderHeaderHitSlop extends RenderProxyBox {
  _RenderHeaderHitSlop(this.top, this.bottom);

  double top;
  double bottom;

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (super.hitTestChildren(result, position: position)) return true;
    final rowTop = top;
    final rowBottom = size.height - bottom;
    if (rowBottom - rowTop < 1) return false;
    final y = position.dy.clamp(rowTop + 0.5, rowBottom - 0.5);
    if (y == position.dy) return false;
    return super.hitTestChildren(result, position: Offset(position.dx, y));
  }
}
