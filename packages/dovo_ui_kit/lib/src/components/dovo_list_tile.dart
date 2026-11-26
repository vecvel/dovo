import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_pressable.dart';
import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';

class DovoListTile extends StatelessWidget {
  const DovoListTile({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.selected = false,
    this.dense = false,
    this.enabled = true,
    this.destructive = false,
    this.showChevron = false,
    this.titleMaxLines = 1,
    this.subtitleMaxLines = 1,
    this.padding,
    this.semanticLabel,
    this.toggled,
    this.value,
    this.borderRadius,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;

  /// Keep compact (icon, switch, short text); it is not width-constrained.
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool selected;
  final bool dense;
  final bool enabled;
  final bool destructive;
  final bool showChevron;
  final int titleMaxLines;
  final int subtitleMaxLines;
  final EdgeInsetsGeometry? padding;
  final String? semanticLabel;
  final bool? toggled;

  /// Trailing value in [DovoColors.textSecondary] before the chevron (a count, a size, the
  /// current setting), as in a §8 grouped-list row.
  final String? value;

  /// Shape of the selection and focus fill. Defaults to [DovoRadius.controlAll]; rows inside a
  /// [DovoGroupedList] are square because the list clips them.
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final interactive = enabled && (onTap != null || onLongPress != null);
    final titleColor = destructive ? DovoColors.destructive : DovoColors.textPrimary;
    // Inside a grouped card the fill follows the card: rounded only on its own corners.
    final radius = borderRadius ?? DovoGroupScope.cornersOf(context) ?? DovoRadius.controlAll;

    return DovoPressable.builder(
      onTap: enabled ? onTap : null,
      onLongPress: enabled ? onLongPress : null,
      enabled: enabled,
      isButton: interactive,
      selected: selected ? true : null,
      toggled: toggled,
      semanticLabel: semanticLabel,
      builder: (context, state) {
        final background = selected
            ? DovoColors.primarySoft
            // Owner rule: no hover or press fill; only hardware-keyboard focus tints.
            : state.focused
                ? DovoColors.hairlineSubtle
                : const Color(0x00FFFFFF);
        return dovoDimmed(
          enabled,
          AnimatedContainer(
            duration: DovoMotion.fast,
            curve: DovoMotion.curve,
            constraints: BoxConstraints(minHeight: dense ? 44 : 52),
            padding: padding ?? EdgeInsets.symmetric(horizontal: 12, vertical: dense ? 6 : 8),
            decoration: ShapeDecoration(color: background, shape: DovoDepth.shape(radius)),
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: radius),
            child: Row(
              children: [
                if (leading != null) ...[
                  leading!,
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: titleMaxLines,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: dense ? 15 : 17,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                          letterSpacing: -0.2,
                          height: 1.25,
                          color: titleColor,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle!,
                          maxLines: subtitleMaxLines,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: dense ? 12 : 13,
                            height: 1.3,
                            color: DovoColors.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (value != null) ...[
                  const SizedBox(width: 8),
                  // Sized to its text (at most 40 % of the screen), so the title keeps the rest.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.4),
                    child: Text(
                      value!,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: DovoTextStyles.subhead.copyWith(
                        fontSize: dense ? 15 : 17,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
                if (trailing != null) ...[
                  const SizedBox(width: 8),
                  trailing!,
                ],
                if (showChevron) ...[
                  const SizedBox(width: 6),
                  const DovoIcon(DovoIcons.chevronRight, size: 20, color: DovoColors.chevron),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// A tinted square behind a coloured glyph. Kept for existing screens; §7 list tiles are neutral,
/// so new and restyled rows use [DovoIconTile].
class DovoTileIcon extends StatelessWidget {
  const DovoTileIcon(
    this.icon, {
    super.key,
    this.color = DovoColors.primaryLight,
    this.backgroundColor,
    this.size = 32,
  });

  final IconData icon;
  final Color color;

  final Color? backgroundColor;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: backgroundColor ?? color.withValues(alpha: 0.16),
        borderRadius: DovoRadius.smAll,
      ),
      child: DovoIcon(icon, size: size * 0.56, color: color),
    );
  }
}

/// The §7 "premium" list icon tile: a neutral [size] (28 pt) tile in
/// [DovoColors.surfaceElevatedHigher], radius 8, 10 % hairline, 12 % top highlight and a white
/// 15 pt glyph. Always neutral, never a coloured square. Use it as a [DovoListTile.leading].
class DovoIconTile extends StatelessWidget {
  const DovoIconTile(
    this.icon, {
    super.key,
    this.color = DovoColors.textPrimary,
    this.size = 28,
    this.iconSize,
  });

  final IconData icon;

  /// Icon colour; white by default ([DovoColors.primaryLight] only for an active state).
  final Color color;
  final double size;

  /// Defaults to 15 at 28 pt and scales with [size].
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    // The radius scales with the tile so a 48 pt tile keeps the same corner shape (8 at 28 pt).
    final radius = BorderRadius.all(Radius.circular(DovoRadius.tile * size / 28));
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: DovoDepth.iconTile(borderRadius: radius),
      child: DovoIcon(icon, size: iconSize ?? size * 15 / 28, color: color),
    );
  }
}

/// A §8 grouped list: a [DovoColors.surface] card, radius 12, holding rows separated by
/// 0.5 pt inset dividers (white 6 %) that start after the icon tile. Rows are usually
/// [DovoListTile]s with a [DovoIconTile] leading, a `value` and `showChevron`; a row's selection
/// fill follows the card (rounded only on the card's own corners).
class DovoGroupedList extends StatelessWidget {
  const DovoGroupedList({
    super.key,
    required this.children,
    this.dividerIndent = 52,
    this.color = DovoColors.surface,
    this.borderRadius = DovoRadius.controlAll,
    this.margin,
  });

  final List<Widget> children;

  /// Start inset of each divider: row padding 12 + icon tile 28 + gap 12. Use 12 for rows
  /// without a leading tile.
  final double dividerIndent;
  final Color color;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: margin,
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(color: color, shape: DovoDepth.shape(borderRadius)),
      foregroundDecoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: borderRadius)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Padding(
                padding: EdgeInsetsDirectional.only(start: dividerIndent),
                child: const SizedBox(
                  height: DovoBorders.width,
                  child: ColoredBox(color: DovoColors.divider),
                ),
              ),
            DovoGroupScope(corners: DovoGroupScope.cornersAt(i, children.length, radius: borderRadius), child: children[i]),
          ],
        ],
      ),
    );
  }
}

/// Marks rows inside a grouped card ([DovoGroupedList], the library's group): their selection
/// and focus fills follow the card, square between rows and rounded only on the card's own
/// corners ([corners]: the first row's top, the last row's bottom, all four when alone).
class DovoGroupScope extends InheritedWidget {
  const DovoGroupScope({super.key, this.corners = BorderRadius.zero, required super.child});

  /// The row's corner radii inside its card.
  final BorderRadius corners;

  /// A row's corners at [index] of [count] in a card of [radius].
  static BorderRadius cornersAt(int index, int count, {BorderRadius radius = DovoRadius.controlAll}) {
    final first = index == 0, last = index == count - 1;
    return BorderRadius.only(
      topLeft: first ? radius.topLeft : Radius.zero,
      topRight: first ? radius.topRight : Radius.zero,
      bottomLeft: last ? radius.bottomLeft : Radius.zero,
      bottomRight: last ? radius.bottomRight : Radius.zero,
    );
  }

  /// The corners of the row at [context] inside a grouped card, or null outside one.
  static BorderRadius? cornersOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoGroupScope>()?.corners;

  @override
  bool updateShouldNotify(DovoGroupScope oldWidget) => oldWidget.corners != corners;
}
