// OWNER: HOM-29
//
// A row of the PDF tool bars (annotate, sign; owner's padding rule 2026-11-26): the page gutter at its sides, measured to what the
// first item draws. Swatches, width dots and toolbar buttons sit in 44 pt targets larger than what
// they draw, so the row starts that much earlier and the first visible circle lines up with the
// rows above and below.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

/// A [Wrap] of [children] whose first visible item starts [gutter] in.
class PdfToolbarRow extends StatelessWidget {
  /// A row of [children] [gutter] in.
  const PdfToolbarRow({super.key, required this.gutter, required this.children, this.leadBleed});

  /// The page gutter the first visible item lines up with.
  final double gutter;

  /// The row's items.
  final List<Widget> children;

  /// How far the first child's tap target reaches past what it draws (by default read from a
  /// [DovoEdgeBleed] child, else 0).
  final double? leadBleed;

  @override
  Widget build(BuildContext context) {
    final first = children.isEmpty ? null : children.first;
    final bleed = leadBleed ?? (first is DovoEdgeBleed ? (first as DovoEdgeBleed).edgeBleed(context) : 0.0);
    return Padding(
      padding: EdgeInsetsDirectional.only(start: (gutter - bleed).clamp(0, gutter), end: gutter - DovoSpacing.sm),
      child: Wrap(
        spacing: DovoSpacing.xs,
        runSpacing: DovoSpacing.xxs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      ),
    );
  }
}
