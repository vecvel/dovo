// OWNER: UI-KIT (owner 2026-11-22)
//
// The one red action card of a screen: a round "+" (or [icon]) badge, a title, a one- or two-line
// subtitle and a chevron on the primary fill. Used for "New project" on the Editor hub and the
// Projects screen.

import 'package:material_ui/material_ui.dart';

import '../icons/danaview_icon.dart';
import '../icons/danaview_icons.dart';
import '../theme/danaview_depth.dart';
import '../theme/danaview_theme.dart';
import '../theme/danaview_tokens.dart';
import 'danaview_pressable.dart';

/// A full-width primary action card.
class DanaviewPrimaryActionCard extends StatelessWidget {
  /// A card titled [title] with [subtitle]; [onTap] runs the action.
  const DanaviewPrimaryActionCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.icon = DanaviewIcons.add,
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
    return DanaviewPressable.builder(
      semanticLabel: semanticLabel ?? title,
      onTap: onTap,
      builder: (context, state) => Container(
        constraints: const BoxConstraints(minHeight: 72),
        padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.lg, vertical: DanaviewSpacing.md),
        decoration: DanaviewDepth.primary(borderRadius: DanaviewRadius.cardAll),
        foregroundDecoration: DanaviewDepth.focusRing(focused: state.focused, borderRadius: DanaviewRadius.cardAll),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 40,
              child: DecoratedBox(
                decoration: const ShapeDecoration(color: Color(0x33FFFFFF), shape: CircleBorder()),
                child: DanaviewIcon(icon, size: 24, color: DanaviewColors.textPrimary),
              ),
            ),
            const SizedBox(width: DanaviewSpacing.md),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.body.copyWith(fontSize: 17, fontWeight: FontWeight.w600, color: DanaviewColors.textPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.caption.copyWith(color: const Color(0xD9FFFFFF)),
                  ),
                ],
              ),
            ),
            const DanaviewIcon(DanaviewIcons.chevronRight, size: 22, color: Color(0xD9FFFFFF)),
          ],
        ),
      ),
    );
  }
}
