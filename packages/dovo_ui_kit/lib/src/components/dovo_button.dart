import 'package:material_ui/material_ui.dart';

import 'dovo_row_layout.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_pressable.dart';
import '../icons/dovo_icon.dart';

/// §8 buttons. [primary] is the one filled red control per view; [secondary] is the neutral
/// raised sibling; [text] is the `primaryLight` text action ("See all", "New", "Add").
enum DovoButtonVariant { primary, secondary, tonal, ghost, destructive, text }

enum DovoButtonSize {
  sm,
  md,
  lg,

  /// Matches a text or search field beside it: [DovoSpacing.controlHeight] tall with the
  /// field's corner radius and md typography.
  field,
}

class DovoButton extends StatelessWidget implements DovoEdgeBleed {
  const DovoButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.variant = DovoButtonVariant.secondary,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  });

  const DovoButton.primary({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.primary;

  const DovoButton.secondary({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.secondary;

  const DovoButton.tonal({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.tonal;

  const DovoButton.ghost({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.ghost;

  /// Text action (§8): `primaryLight` 15/600 label, no background. Keeps the 44 pt target.
  const DovoButton.text({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.text;

  const DovoButton.destructive({
    super.key,
    required this.label,
    required this.onPressed,
    this.size = DovoButtonSize.md,
    this.icon,
    this.trailingIcon,
    this.expand = false,
    this.tooltip,
    this.semanticLabel,
  }) : variant = DovoButtonVariant.destructive;

  final String label;
  final VoidCallback? onPressed;
  final DovoButtonVariant variant;
  final DovoButtonSize size;
  final IconData? icon;

  final IconData? trailingIcon;

  /// Fills the available width; requires bounded width constraints.
  final bool expand;
  final String? tooltip;
  final String? semanticLabel;

  static ({Color fill, Color foreground}) _colorsFor(DovoButtonVariant variant) {
    return switch (variant) {
      DovoButtonVariant.primary => (
          fill: DovoColors.primary,
          foreground: DovoColors.foregroundOn(DovoColors.primary),
        ),
      DovoButtonVariant.secondary => (
          fill: DovoColors.surfaceElevated,
          foreground: DovoColors.foregroundOn(DovoColors.surfaceElevated),
        ),
      DovoButtonVariant.tonal => (fill: DovoColors.primaryTonal, foreground: DovoColors.primaryLight),
      DovoButtonVariant.ghost => (fill: const Color(0x00FFFFFF), foreground: DovoColors.textPrimary),
      DovoButtonVariant.destructive => (fill: DovoColors.destructiveSoft, foreground: DovoColors.destructive),
      DovoButtonVariant.text => (fill: const Color(0x00FFFFFF), foreground: DovoColors.primaryLight),
    };
  }

  /// The resting frame of [variant]: hairline depth on secondary, the raised highlight and shadow
  /// on primary, a bare continuous-corner fill on the rest.
  static ShapeDecoration _frame(DovoButtonVariant variant, Color fill, BorderRadius radius) {
    return switch (variant) {
      DovoButtonVariant.primary => DovoDepth.primary(color: fill, borderRadius: radius),
      DovoButtonVariant.secondary => DovoDepth.raised(color: fill, borderRadius: radius),
      _ => ShapeDecoration(color: fill, shape: DovoDepth.shape(radius)),
    };
  }

  /// A button without a fill draws only its label: its padding is target, not drawing.
  @override
  double edgeBleed(BuildContext context) => switch (variant) {
        DovoButtonVariant.text => _textPadding,
        DovoButtonVariant.ghost => _metrics.hPad,
        _ => 0,
      };

  /// A text action's side padding: it sits close to its edge (section headers, toasts).
  static const double _textPadding = 6;

  ({double height, double hPad, double fontSize, double iconSize, double gap, BorderRadius radius}) get _metrics =>
      switch (size) {
        DovoButtonSize.sm => (height: DovoControlSizes.compact, hPad: 12.0, fontSize: 13.0, iconSize: DovoIconSizes.sm, gap: 6.0, radius: DovoRadius.thumbAll),
        DovoButtonSize.md => (height: DovoControlSizes.md, hPad: 16.0, fontSize: 15.0, iconSize: DovoIconSizes.md, gap: 8.0, radius: DovoRadius.controlAll),
        DovoButtonSize.lg => (height: DovoControlSizes.lg, hPad: 20.0, fontSize: 15.0, iconSize: DovoIconSizes.lg, gap: 8.0, radius: DovoRadius.controlAll),
        DovoButtonSize.field =>
          (height: DovoSpacing.controlHeight, hPad: 16.0, fontSize: 15.0, iconSize: DovoIconSizes.md, gap: 8.0, radius: DovoRadius.controlAll),
      };

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final colors = _colorsFor(variant);
    final (:height, :hPad, :fontSize, :iconSize, :gap, :radius) = _metrics;
    final fg = colors.foreground;

    return DovoPressable.builder(
      onTap: onPressed,
      tooltip: tooltip,
      semanticLabel: semanticLabel,
      builder: (context, state) {
        Widget visual = AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          constraints: BoxConstraints(minHeight: height, minWidth: height),
          padding: EdgeInsets.symmetric(horizontal: variant == DovoButtonVariant.text ? _textPadding : hPad, vertical: 4),
          decoration: _frame(variant, dovoInteractiveFill(colors.fill, state), radius),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: radius),
          child: Row(
            mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                DovoIcon(icon, size: iconSize, color: fg),
                SizedBox(width: gap),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                    letterSpacing: -0.1,
                    color: fg,
                  ),
                ),
              ),
              if (trailingIcon != null) ...[
                SizedBox(width: gap),
                DovoIcon(trailingIcon, size: iconSize, color: fg),
              ],
            ],
          ),
        );
        visual = expand
            ? SizedBox(width: double.infinity, child: visual)
            : ConstrainedBox(
                constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width),
                child: visual,
              );
        return dovoDimmed(enabled, dovoTapTarget(context, visual));
      },
    );
  }
}
