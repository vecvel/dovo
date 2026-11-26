import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_pressable.dart';
import 'dovo_row_layout.dart';
import '../icons/dovo_icon.dart';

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
        final hasValue = value != null;
        // Value, control and chevron share the end; the inset follows the last of them.
        final endWidget = showChevron ? const DovoRowChevron() : trailing;
        final trailingGroup = (!hasValue && !showChevron)
            ? trailing
            : (!hasValue && trailing == null)
                ? endWidget
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (hasValue)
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
                      if (trailing != null) ...[
                        if (hasValue) const SizedBox(width: DovoRowMetrics.trailingGap),
                        trailing!,
                      ],
                      if (showChevron) ...[
                        const SizedBox(width: 6),
                        const DovoRowChevron(),
                      ],
                    ],
                  );
        // Outside a card in a sheet, the row's drawing reaches over the sheet's padding (its
        // semantics and taps stay the row's own box).
        return DovoRowBleed.wrap(context, dovoDimmed(
          enabled,
          AnimatedContainer(
            duration: DovoMotion.fast,
            curve: DovoMotion.curve,
            decoration: ShapeDecoration(color: background, shape: DovoDepth.shape(radius)),
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: radius),
            child: DovoRowFrame(
              twoLine: subtitle != null,
              dense: dense,
              padding: padding,
              leading: leading,
              trailing: trailingGroup,
              endBleedFrom: endWidget,
              content: Column(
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
          ),
        ));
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

/// The §7 "premium" list icon tile: a neutral [size] tile in
/// [DovoColors.surfaceElevatedHigher], radius 8, 10 % hairline, 12 % top highlight and a white
/// 15 pt glyph. Always neutral, never a coloured square. Use it as a [DovoListTile.leading].
class DovoIconTile extends StatelessWidget {
  const DovoIconTile(
    this.icon, {
    super.key,
    this.color = DovoColors.textPrimary,
    this.size,
    this.iconSize,
  });

  final IconData icon;

  /// Icon colour; white by default ([DovoColors.primaryLight] only for an active state).
  final Color color;

  /// The side; by default the row's leading size (28 pt beside one line, 40 pt beside two), or
  /// 28 pt outside a row.
  final double? size;

  /// Defaults to 15 at 28 pt and scales with [size].
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    // The radius scales with the tile so a 48 pt tile keeps the same corner shape (8 at 28 pt).
    final size = this.size ?? DovoRowLeadingScope.sizeOf(context) ?? 28;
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
/// 0.5 pt dividers (white 6 %) that each row draws under its text. Rows are usually
/// [DovoListTile]s with a [DovoIconTile] leading, a `value` and `showChevron`; a row's selection
/// fill follows the card (rounded only on the card's own corners).
class DovoGroupedList extends StatelessWidget {
  const DovoGroupedList({
    super.key,
    required this.children,
    this.color = DovoColors.surface,
    this.borderRadius = DovoRadius.controlAll,
    this.margin,
  });

  final List<Widget> children;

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
          for (var i = 0; i < children.length; i++)
            DovoGroupScope(
              corners: DovoGroupScope.cornersAt(i, children.length, radius: borderRadius),
              divided: i > 0,
              child: children[i],
            ),
        ],
      ),
    );
  }
}

/// Marks rows inside a grouped card ([DovoGroupedList], the library's group): their selection
/// and focus fills follow the card, square between rows and rounded only on the card's own
/// corners ([corners]: the first row's top, the last row's bottom, all four when alone).
class DovoGroupScope extends InheritedWidget {
  const DovoGroupScope({
    super.key,
    this.corners = BorderRadius.zero,
    this.divided = false,
    this.inCard = true,
    required super.child,
  });

  /// Whether the row sits in a card (false: a list on the page or in a sheet that only uses the
  /// scope for its dividers; such a row lines up with the sheet's content like any row outside a
  /// card, see DovoRowBleed).
  final bool inCard;

  /// Whether the row at [context] sits in a card.
  static bool inCardOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoGroupScope>()?.inCard ?? false;

  /// The row's corner radii inside its card.
  final BorderRadius corners;

  /// Whether the row draws the card's divider above it (every row but the first); rows draw it
  /// themselves so it starts under their text.
  final bool divided;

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

  /// Whether the row at [context] draws a divider above it.
  static bool dividedOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoGroupScope>()?.divided ?? false;

  @override
  bool updateShouldNotify(DovoGroupScope oldWidget) =>
      oldWidget.corners != corners || oldWidget.divided != divided || oldWidget.inCard != inCard;
}
