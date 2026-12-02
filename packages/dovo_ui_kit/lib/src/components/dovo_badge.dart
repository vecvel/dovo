import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import '../icons/dovo_icon.dart';

class DovoBadge extends StatelessWidget {
  const DovoBadge(
    this.label, {
    super.key,
    this.color = DovoColors.primaryLight,
    this.icon,
    this.solid = false,
  });

  final String label;

  final Color color;
  final IconData? icon;
  final bool solid;

  /// The tinted fill behind a non-solid badge: [color] at 10 %, the same strength as
  /// [DovoColors.destructiveSoft]. At 16 % the red ([DovoColors.primaryLight]) and grey
  /// ([DovoColors.textSecondary]) labels fell to 4.2–4.4:1 on raised cards; at 10 % every badge
  /// colour keeps 4.5:1 on [DovoColors.surfaceElevated].
  static Color tintFor(Color color) => color.withValues(alpha: 0.10);

  @override
  Widget build(BuildContext context) {
    final fg = solid ? DovoColors.foregroundOn(color) : color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: solid ? color : tintFor(color),
        borderRadius: DovoRadius.xsAll,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            DovoIcon(icon, size: 12, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                height: 1.3,
                letterSpacing: 0.1,
                color: fg,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
