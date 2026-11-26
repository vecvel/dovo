import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_menu.dart';
import 'dovo_pressable.dart';
import '../icons/dovo_icon.dart';

/// The §8 pill look shared by [DovoChoiceChip] and [DovoTabPill]: a capsule; selected is
/// the [DovoColors.primary] fill with a 12 % hairline and an 18 % top highlight and a white
/// 600 label; idle is [DovoColors.surfaceElevated] with a [DovoColors.textSecondary] label.
ShapeDecoration _pillDecoration(bool selected, Color fill) {
  return ShapeDecoration(
    color: fill,
    shape: DovoDepthBorder(
      borderRadius: DovoRadius.capsuleAll,
      side: selected ? DovoBorders.bright : DovoBorders.hairline,
      highlight: selected ? DovoColors.highlightStrong : DovoColors.highlight,
    ),
  );
}

Widget _pill(
  BuildContext context, {
  required String label,
  required bool selected,
  required bool active,
  required VoidCallback? onTap,
  required IconData? icon,
  required double fontSize,
  required double minHeight,
  required EdgeInsets padding,
  String? semanticLabel,
}) {
  final fill = selected ? DovoColors.primary : DovoColors.surfaceElevated;
  final fg = selected ? DovoColors.foregroundOn(DovoColors.primary) : DovoColors.textSecondary;
  return DovoPressable.builder(
    onTap: active ? onTap : null,
    selected: selected,
    semanticLabel: semanticLabel,
    builder: (context, state) {
      final visual = AnimatedContainer(
        duration: DovoMotion.fast,
        curve: DovoMotion.curve,
        constraints: BoxConstraints(minHeight: minHeight),
        padding: padding,
        decoration: _pillDecoration(selected, dovoInteractiveFill(fill, state)),
        foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.capsuleAll),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              DovoIcon(icon, size: fontSize + 2, color: fg),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  height: 1.2,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      );
      return dovoDimmed(active, dovoTapTarget(context, visual));
    },
  );
}

/// A filter or sort chip: a §8 capsule pill, 32 pt visual inside a 44 pt target on touch.
class DovoChoiceChip extends StatelessWidget {
  const DovoChoiceChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.enabled = true,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return _pill(
      context,
      label: label,
      selected: selected,
      active: enabled && onTap != null,
      onTap: onTap,
      icon: icon,
      fontSize: 13,
      minHeight: 32,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
    );
  }
}

/// A tab in a capsule tab strip (§8, §10.2): padding 13 x 6, sized to its label, 15 pt label.
/// The visual is shorter than 44 pt, so touch platforms keep an invisible 44 pt hit area. The
/// strip that holds these scrolls sideways and owns arrow-key selection.
class DovoTabPill extends StatelessWidget {
  const DovoTabPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.enabled = true,
    this.semanticLabel,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool enabled;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    return _pill(
      context,
      label: label,
      selected: selected,
      active: enabled && onTap != null,
      onTap: onTap,
      icon: icon,
      fontSize: 15,
      minHeight: 32,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
      semanticLabel: semanticLabel,
    );
  }
}

class DovoChipGroup extends StatelessWidget {
  const DovoChipGroup({
    super.key,
    required this.children,
    this.spacing = 8,
    this.runSpacing,
    this.alignment = WrapAlignment.start,
  });

  final List<Widget> children;
  final double spacing;

  /// Defaults to 8 on desktop and 0 on touch, where chips already carry a 44pt hit area.
  final double? runSpacing;
  final WrapAlignment alignment;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: spacing,
      runSpacing: runSpacing ?? (context.isTouchPlatform ? 0 : 8),
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: children,
    );
  }
}

/// Equal-width segments. When the option icons would not fit the segments drop them, and when even
/// a bare label would not fit it falls back to wrapping [DovoChoiceChip]s.
class DovoSegmentedControl<T> extends StatelessWidget {
  const DovoSegmentedControl({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.enabled = true,
  });

  final T value;
  final List<DovoOption<T>> options;
  final ValueChanged<T> onChanged;
  final bool enabled;

  static const double _inset = 3;
  static const double _hPad = 10;
  static const double _iconWidth = 15 + 6;
  static const TextStyle _labelStyle = TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.2);

  double _neededSegmentWidth(BuildContext context, {required bool icons}) {
    final scaler = MediaQuery.textScalerOf(context);
    final base = DefaultTextStyle.of(context).style.merge(_labelStyle);
    var widest = 0.0;
    for (final option in options) {
      final painter = TextPainter(
        text: TextSpan(text: option.label, style: base),
        textDirection: Directionality.of(context),
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      widest = math.max(widest, painter.width + (icons && option.icon != null ? _iconWidth : 0));
      painter.dispose();
    }
    return widest + _hPad * 2;
  }

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    final needed = _neededSegmentWidth(context, icons: true);
    final bare = options.any((o) => o.icon != null) ? _neededSegmentWidth(context, icons: false) : needed;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final segment = width.isFinite ? (width - _inset * 2) / options.length : 0.0;
        if (!width.isFinite || segment < bare) return _buildChips();
        return _buildSegments(context, width, segment, icons: segment >= needed);
      },
    );
  }

  Widget _buildChips() {
    return DovoChipGroup(
      children: [
        for (final option in options)
          DovoChoiceChip(
            label: option.label,
            icon: option.icon,
            selected: option.value == value,
            enabled: enabled && option.enabled,
            onTap: () => onChanged(option.value),
          ),
      ],
    );
  }

  Widget _buildSegments(BuildContext context, double width, double segment, {required bool icons}) {
    final index = options.indexWhere((o) => o.value == value);
    final height = context.isTouchPlatform ? DovoSpacing.minTapTarget : 36.0;
    final selectedFg = DovoColors.foregroundOn(DovoColors.primary);
    return dovoDimmed(
      enabled,
      Container(
        width: width,
        height: height,
        // Horizontal inset only: the segments span the full height so each one is a full-height
        // tap target and screen-reader frame (44 px on touch); the vertical inset is drawn inside
        // the segment and the indicator, so the control looks the same.
        padding: const EdgeInsets.symmetric(horizontal: _inset),
        decoration: ShapeDecoration(color: DovoColors.surfaceElevated, shape: DovoDepth.shape(DovoRadius.capsuleAll)),
        foregroundDecoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.capsuleAll)),
        child: Stack(
          children: [
            if (index >= 0)
              AnimatedPositioned(
                duration: DovoMotion.normal,
                curve: DovoMotion.curve,
                left: segment * index,
                top: _inset,
                bottom: _inset,
                width: segment,
                child: DecoratedBox(decoration: _pillDecoration(true, DovoColors.primary)),
              ),
            Row(
              children: [
                for (var i = 0; i < options.length; i++)
                  Expanded(
                    child: _Segment(
                      option: options[i],
                      showIcon: icons,
                      selected: i == index,
                      foreground: i == index ? selectedFg : DovoColors.textSecondary,
                      onTap: enabled && options[i].enabled ? () => onChanged(options[i].value) : null,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Segment<T> extends StatelessWidget {
  const _Segment({
    required this.option,
    required this.showIcon,
    required this.selected,
    required this.foreground,
    required this.onTap,
  });

  final DovoOption<T> option;
  final bool showIcon;
  final bool selected;
  final Color foreground;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return DovoPressable.builder(
      onTap: onTap,
      selected: selected,
      semanticLabel: option.label,
      builder: (context, state) {
        // Owner rule: no hover or press tint; only hardware-keyboard focus tints.
        final tint = !selected && state.focused;
        final inner = AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: DovoSegmentedControl._hPad),
          decoration: ShapeDecoration(
            color: tint ? DovoColors.hover : const Color(0x00FFFFFF),
            shape: DovoDepth.shape(DovoRadius.capsuleAll),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showIcon && option.icon != null) ...[
                DovoIcon(option.icon, size: 15, color: foreground),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: AnimatedDefaultTextStyle(
                  duration: DovoMotion.fast,
                  style: DefaultTextStyle.of(context)
                      .style
                      .merge(DovoSegmentedControl._labelStyle.copyWith(color: foreground)),
                  // The pressable carries the label; the text is not read a second time.
                  child: ExcludeSemantics(
                    child: Text(
                      option.label,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: DovoSegmentedControl._inset),
          child: inner,
        );
      },
    );
  }
}

/// A compact switch between a few [options] shown as icons only: a capsule with a sliding red
/// thumb under the chosen icon (the segmented control's look in a size that fits a card's corner).
/// Each option's label is its screen-reader name.
class DovoIconSwitch<T> extends StatelessWidget {
  /// A switch over [options] with [value] chosen.
  const DovoIconSwitch({super.key, required this.value, required this.options, required this.onChanged});

  /// The chosen value.
  final T value;

  /// The options: each needs an icon; its label names it.
  final List<DovoOption<T>> options;

  /// Called with the tapped option's value.
  final ValueChanged<T> onChanged;

  static const double _segment = 44;
  static const double _height = 36;
  static const double _inset = 3;

  @override
  Widget build(BuildContext context) {
    final index = options.indexWhere((o) => o.value == value);
    final selectedFg = DovoColors.foregroundOn(DovoColors.primary);
    return Container(
      width: _segment * options.length + 2 * _inset,
      height: _height,
      padding: const EdgeInsets.symmetric(horizontal: _inset),
      decoration: ShapeDecoration(color: DovoColors.surfaceElevated, shape: DovoDepth.shape(DovoRadius.capsuleAll)),
      foregroundDecoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.capsuleAll)),
      child: Stack(
        children: [
          if (index >= 0)
            AnimatedPositioned(
              duration: DovoMotion.normal,
              curve: DovoMotion.curve,
              left: _segment * index,
              top: _inset,
              bottom: _inset,
              width: _segment,
              child: DecoratedBox(decoration: _pillDecoration(true, DovoColors.primary)),
            ),
          Row(
            children: [
              for (var i = 0; i < options.length; i++)
                SizedBox(
                  width: _segment,
                  height: _height,
                  child: Semantics(
                    button: true,
                    selected: i == index,
                    label: options[i].label,
                    excludeSemantics: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: options[i].enabled ? () => onChanged(options[i].value) : null,
                      child: Center(
                        child: TweenAnimationBuilder<Color?>(
                          duration: DovoMotion.normal,
                          tween: ColorTween(end: i == index ? selectedFg : DovoColors.textSecondary),
                          builder: (context, color, _) => DovoIcon(options[i].icon!, size: 18, color: color),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
