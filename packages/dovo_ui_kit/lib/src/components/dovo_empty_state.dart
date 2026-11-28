import 'package:material_ui/material_ui.dart';

import '../icons/dovo_icon.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

class DovoEmptyState extends StatelessWidget {
  const DovoEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.actions = const [],
    this.iconColor = DovoColors.textPrimary,
  });

  final IconData icon;
  final String title;
  final String? message;

  /// Use one secondary button (§8); the view's one primary button lives elsewhere.
  final List<Widget> actions;

  /// Icon colour inside the neutral tile; white by default.
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    // Full width (owner rule: no max-width caps); the text wraps inside the page gutter.
    final content = Padding(
        padding: const EdgeInsets.all(DovoSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // §8: a 48 pt neutral icon tile, never a coloured square.
            Container(
              width: DovoControlSizes.lg,
              height: DovoControlSizes.lg,
              alignment: Alignment.center,
              decoration: DovoDepth.iconTile(borderRadius: DovoRadius.controlAll),
              child: DovoIcon(icon, size: DovoIconSizes.xxl, color: iconColor),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: DovoTextStyles.rowTitle,
            ),
            if (message != null) ...[
              const SizedBox(height: 6),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: DovoTextStyles.subhead,
              ),
            ],
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 20),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: actions,
              ),
            ],
          ],
        ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedHeight) return Center(child: content);
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight,
              minWidth: constraints.hasBoundedWidth ? constraints.maxWidth : 0,
            ),
            child: Center(child: content),
          ),
        );
      },
    );
  }
}
