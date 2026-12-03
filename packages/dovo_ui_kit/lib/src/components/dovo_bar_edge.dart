import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// The one surface for every sticky title bar, top bar and tab strip: [color] behind [child] and
/// the shared line under it ([DovoBorders.bar], white at 14 %, 0.5 pt), always drawn from screen
/// edge to screen edge whatever the child's own width or padding.
///
/// [showLine] false keeps the same layout with the line transparent, so a bar that shows its line
/// only once content scrolls under it never changes height.
class DovoBarEdge extends StatelessWidget {
  const DovoBarEdge({
    super.key,
    required this.child,
    this.color = DovoColors.background,
    this.showLine = true,
    this.line = DovoBorders.bar,
  });

  final Widget child;

  /// The bar's background.
  final Color color;

  /// Whether the line shows (it keeps its space either way).
  final bool showLine;

  /// The line; [DovoBorders.bar] everywhere unless a screen has a reason to differ.
  final BorderSide line;

  @override
  Widget build(BuildContext context) {
    final side = showLine ? line : line.copyWith(color: line.color.withValues(alpha: 0));
    return SizedBox(
      width: double.infinity,
      child: DecoratedBox(
        decoration: BoxDecoration(color: color, border: Border(bottom: side)),
        child: child,
      ),
    );
  }
}
