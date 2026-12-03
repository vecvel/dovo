// OWNER: VED-01
//
// The bottom tool tray of an editor without a timeline (the photo editor): a row of tool tiles at
// [DovoToolTray.height]. When every tile fits they sit centred in one row (no sparse list on wide
// screens); otherwise the row scrolls horizontally, clipped to the tray. Tiles are at least 44 px
// tall and carry their full name as the semantics label.

import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_tool_tile.dart';

/// A bottom tray of tool tiles.
class DovoToolTray extends StatelessWidget {
  /// Creates the tray of [tools]; [semanticLabel] names the region.
  const DovoToolTray({super.key, required this.tools, required this.semanticLabel, this.tileKey, this.scrollKey});

  /// Height of the tray (tiles are this tall minus the vertical padding, ≥ 44 px).
  static const double height = 64;

  /// Vertical padding around the tiles.
  static const double verticalPadding = 4;

  /// Space between tiles.
  static const double gap = 2;

  /// The tools, in tray order.
  final List<DovoToolTileData> tools;

  /// Semantics label of the tray.
  final String semanticLabel;

  /// The key of a tool's tile, or null for none.
  final Key Function(DovoToolTileData tool)? tileKey;

  /// The key of the scroll view used when the tiles don't fit.
  final Key? scrollKey;

  @override
  Widget build(BuildContext context) {
    if (tools.isEmpty) return const SizedBox.shrink();
    final textScaler = MediaQuery.textScalerOf(context);
    const tileHeight = height - 2 * verticalPadding;
    final widths = [for (final tool in tools) DovoToolTile.widthFor(tool.label, textScaler)];
    final total = widths.fold<double>(0, (a, b) => a + b) + gap * (tools.length - 1);
    final tiles = [
      for (var i = 0; i < tools.length; i++)
        Padding(
          padding: EdgeInsets.only(left: i == 0 ? 0 : gap),
          child: DovoToolTile(key: tileKey?.call(tools[i]), height: tileHeight, width: widths[i], data: tools[i]),
        ),
    ];
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: semanticLabel,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          color: DovoColors.background,
          border: Border(top: DovoBorders.subtle),
        ),
        child: SizedBox(
          height: height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              const side = DovoSpacing.sm;
              final fits = total + 2 * side <= constraints.maxWidth;
              if (fits) {
                return Center(child: Row(mainAxisSize: MainAxisSize.min, children: tiles));
              }
              return ClipRect(
                child: SingleChildScrollView(
                  key: scrollKey,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: side, vertical: verticalPadding),
                  child: Row(children: tiles),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
