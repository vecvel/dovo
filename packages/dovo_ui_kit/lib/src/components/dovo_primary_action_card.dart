// OWNER: UI-KIT (owner 2026-11-22)
//
// The one red action card of a screen: a round "+" (or [icon]) badge, a title, a one- or two-line
// subtitle and a chevron on the primary fill. Used for "New project" on the Editor hub and the
// Projects screen.

import 'package:material_ui/material_ui.dart';

import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_pressable.dart';

/// A full-width primary action card.
class DovoPrimaryActionCard extends StatelessWidget {
  /// A card titled [title] with [subtitle]; [onTap] runs the action.
  const DovoPrimaryActionCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.icon = DovoIcons.add,
    this.semanticLabel,
  });

  /// The action's name.
  final String title;

  /// One or two lines under the title.
  final String subtitle;

  /// The glyph in the round badge.
  final IconData icon;

  /// Runs the action.
  final VoidCallback onTap;

  /// The spoken label ([title] when null).
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    return DovoPressable.builder(
      semanticLabel: semanticLabel ?? title,
      onTap: onTap,
      builder: (context, state) => Container(
        constraints: const BoxConstraints(minHeight: 72),
        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.lg, vertical: DovoSpacing.md),
        decoration: DovoDepth.primary(borderRadius: DovoRadius.cardAll),
        foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.cardAll),
        child: Row(
          children: [
            SizedBox.square(
              dimension: DovoControlSizes.md,
              child: DecoratedBox(
                decoration: const ShapeDecoration(color: Color(0x33FFFFFF), shape: CircleBorder()),
                child: DovoIcon(icon, size: DovoIconSizes.xxl, color: DovoColors.textPrimary),
              ),
            ),
            const SizedBox(width: DovoSpacing.md),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.body.copyWith(fontSize: 17, fontWeight: FontWeight.w600, color: DovoColors.textPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.caption.copyWith(color: const Color(0xD9FFFFFF)),
                  ),
                ],
              ),
            ),
            const DovoIcon(DovoIcons.chevronRight, size: DovoIconSizes.xl, color: Color(0xD9FFFFFF)),
          ],
        ),
      ),
    );
  }
}
