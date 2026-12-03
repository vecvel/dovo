// OWNER: UX-16
//
// One tile of an editor's tool strip, rail, grid or tray: icon over a one-line label, or the icon
// alone (labels move to the tooltip and semantics).
//
// * Width `clamp(measuredLabel + 16, 64, 112)` measured at the current text scale; icon-only tiles
//   are 52 wide. A tile given a narrower width scales its label down to fit: full names, never an
//   ellipsis.
// * Every tile carries its full name (plus the shortcut) as the tooltip, shown on a pointer hover,
//   also when the label is visible.
// * A disabled tile stays visible at 40 % opacity and stays tappable, so the tap can explain why it
//   is disabled. Semantics: button + label + hint (the reason when disabled, else the shortcut).
// * Standard rounded corners: tiles carry text, so they are never fully round. No hover or press
//   fill; only the active tool carries one.

import 'package:flutter/widgets.dart';

import '../components/dovo_pressable.dart';
import '../icons/dovo_icon.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_text_width.dart';

/// Copy of the editor chrome.
abstract final class DovoEditorStrings {
  /// Tile semantics hint of an enabled tool with a shortcut ("Shortcut S").
  static String shortcutHint(String shortcut) => 'Shortcut $shortcut';
}

/// What a tool tile shows and does.
@immutable
final class DovoToolTileData {
  /// Creates the data.
  const DovoToolTileData({
    required this.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.enabled = true,
    this.selected = false,
    this.tooltip,
    this.reason,
    this.shortcut,
  });

  /// Stable key (`split`, `text.font`, `tool.media`).
  final String key;

  /// Label.
  final String label;

  /// Icon.
  final IconData icon;

  /// Runs the tool, or explains why it is disabled.
  final VoidCallback onTap;

  /// Whether the tool can run now.
  final bool enabled;

  /// Whether the tool is active (its panel or tab is open).
  final bool selected;

  /// Tooltip ("Split (S)"); defaults to the label.
  final String? tooltip;

  /// Why the tool is disabled (null when enabled).
  final String? reason;

  /// The primary shortcut label, if any.
  final String? shortcut;

  @override
  bool operator ==(Object other) =>
      other is DovoToolTileData &&
      other.key == key &&
      other.label == label &&
      other.icon == icon &&
      other.enabled == enabled &&
      other.selected == selected &&
      other.tooltip == tooltip &&
      other.reason == reason &&
      other.shortcut == shortcut;

  @override
  int get hashCode => Object.hash(key, label, icon, enabled, selected, tooltip, reason, shortcut);

  @override
  String toString() => 'DovoToolTileData($key, enabled: $enabled${reason == null ? '' : ', $reason'})';
}

/// One tool tile.
class DovoToolTile extends StatelessWidget {
  /// Creates a tile [height] tall; [width] defaults to [widthFor].
  const DovoToolTile({super.key, required this.data, required this.height, this.width, this.iconOnly = false});

  /// What it shows.
  final DovoToolTileData data;

  /// Height.
  final double height;

  /// Width, or null for [widthFor].
  final double? width;

  /// Icon only.
  final bool iconOnly;

  /// Smallest tile width.
  static const double minWidth = 64;

  /// Largest tile width.
  static const double maxWidth = 112;

  /// Width of an icon-only tile.
  static const double iconOnlyWidth = 52;

  /// Icon size.
  static const double iconSize = 22;

  /// Inset of the icon and label from the tile's sides.
  static const double horizontalPadding = 4;

  /// Label style (Figtree).
  static final TextStyle labelStyle = DovoTextStyles.micro.copyWith(fontFamily: DovoFonts.family, height: 1.2);

  /// Width of a tile labelled [label] at [textScaler].
  static double widthFor(String label, TextScaler textScaler, {bool iconOnly = false}) {
    if (iconOnly) return iconOnlyWidth;
    return (measureTextWidth(label, labelStyle, textScaler: textScaler) + 16).clamp(minWidth, maxWidth).ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final textScaler = MediaQuery.textScalerOf(context);
    final w = width ?? widthFor(data.label, textScaler, iconOnly: iconOnly);
    final labelHeight = textScaler.scale(labelStyle.fontSize ?? 11) * (labelStyle.height ?? 1.2);
    // The label shows only when it fits under the icon with 6 px padding above and below.
    final showLabel = !iconOnly && height >= iconSize + 4 + labelHeight + 12;
    final fg = data.selected ? DovoColors.primaryLight : DovoColors.textSecondary;
    final hint = data.reason ?? (data.shortcut == null ? null : DovoEditorStrings.shortcutHint(data.shortcut!));
    final tooltip = data.tooltip ?? data.label;

    final tile = DovoPressable.builder(
      onTap: data.onTap,
      selected: data.selected,
      semanticLabel: data.label,
      // Always the full name (and shortcut), also when the label is visible.
      tooltip: tooltip,
      builder: (context, state) {
        final fill = data.selected ? DovoColors.primaryTonal : const Color(0x00000000);
        return Container(
          width: w,
          height: height,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: DovoRadius.controlAll,
            border: state.focused ? Border.fromBorderSide(DovoBorders.focus) : null,
          ),
          padding: const EdgeInsets.symmetric(horizontal: horizontalPadding),
          child: Opacity(
            opacity: data.enabled ? 1 : DovoColors.disabledOpacity,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                DovoIcon(data.icon, size: iconSize, color: fg),
                if (showLabel) ...[
                  const SizedBox(height: 4),
                  // A label wider than the tile scales down to fit, never ellipsizes.
                  ExcludeSemantics(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        data.label,
                        maxLines: 1,
                        softWrap: false,
                        textAlign: TextAlign.center,
                        style: labelStyle.copyWith(color: data.selected ? DovoColors.primaryLight : DovoColors.textSecondary),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
    return MergeSemantics(
      child: Semantics(
        hint: hint,
        child: tile,
      ),
    );
  }
}
