import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_menu.dart';
import 'dovo_pressable.dart';
import 'dovo_row_layout.dart' show DovoTopInset;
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

/// Equal-width text tabs, the chosen one white with a brand-red underline. When the option icons
/// would not fit the tabs drop them, and when even a bare label would not fit the tabs take their
/// labels' own widths in a row that scrolls sideways (the chosen one scrolled into view).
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
        if (!width.isFinite || segment < bare) return _ScrollingTabs<T>(control: this);
        return _buildSegments(context, width, segment, icons: segment >= needed);
      },
    );
  }

  /// The underline under the chosen label: its thickness and how far above the control's bottom.
  static const double _underline = 2;
  static const double _underlineGap = 6;
  static const BoxDecoration _underlineDecoration =
      BoxDecoration(color: DovoColors.primary, borderRadius: BorderRadius.all(Radius.circular(1)));

  /// How big the label of [option] is drawn: its width (with its icon when shown), for the
  /// underline, and its line height.
  Size _labelSize(BuildContext context, DovoOption<T> option, {required bool icons}) {
    final painter = TextPainter(
      text: TextSpan(text: option.label, style: DefaultTextStyle.of(context).style.merge(_labelStyle)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final size = Size(painter.width + (icons && option.icon != null ? _iconWidth : 0), painter.height);
    painter.dispose();
    return size;
  }

  /// Text tabs (owner 2026-12-03): no track or border; the labels are grey, the chosen one white
  /// with a short brand-red underline that slides to it.
  Widget _buildSegments(BuildContext context, double width, double segment, {required bool icons}) {
    final index = options.indexWhere((o) => o.value == value);
    final height = context.isTouchPlatform ? DovoSpacing.minTapTarget : 36.0;
    final label = _labelSize(context, options[index < 0 ? 0 : index], icons: icons);
    final line = index < 0 ? 0.0 : math.min(segment - _hPad * 2, label.width);
    // Nothing is drawn above the labels (they sit in the middle of full-height tap targets), so a
    // sheet measures the gap under its header line to them, as it does to a section header's title.
    return DovoTopInset(
      inset: (height - label.height) / 2,
      child: dovoDimmed(
        enabled,
        SizedBox(
          width: width,
          height: height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: _inset),
            child: Stack(
              children: [
                if (index >= 0)
                  AnimatedPositioned(
                    duration: DovoMotion.normal,
                    curve: DovoMotion.curve,
                    left: segment * index + (segment - line) / 2,
                    bottom: _underlineGap,
                    width: line,
                    height: _underline,
                    child: const DecoratedBox(decoration: _underlineDecoration),
                  ),
                Row(
                  children: [
                    for (var i = 0; i < options.length; i++)
                      Expanded(
                        child: _Segment(
                          option: options[i],
                          showIcon: icons,
                          selected: i == index,
                          foreground: i == index ? DovoColors.textPrimary : DovoColors.textSecondary,
                          onTap: enabled && options[i].enabled ? () => onChanged(options[i].value) : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The tabs too narrow to share the width equally: each as wide as its label, in a row that
/// scrolls sideways, the chosen one underlined and scrolled into view when it is hidden.
class _ScrollingTabs<T> extends StatefulWidget {
  const _ScrollingTabs({super.key, required this.control});

  final DovoSegmentedControl<T> control;

  @override
  State<_ScrollingTabs<T>> createState() => _ScrollingTabsState<T>();
}

class _ScrollingTabsState<T> extends State<_ScrollingTabs<T>> {
  final _scroll = ScrollController();
  Object? _revealed = const Object();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls this row only (never the page around it) just far enough to show the tab from
  /// [start] to [end]; nothing moves when it shows already, so the first tabs stay in view.
  void _reveal(Object? value, double start, double end) {
    if (value == _revealed) return;
    _revealed = value;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      final view = position.viewportDimension;
      final offset = position.pixels;
      final target = start < offset ? start : (end > offset + view ? end - view : offset);
      if (target != offset) _scroll.jumpTo(target.clamp(position.minScrollExtent, position.maxScrollExtent));
    });
  }

  @override
  Widget build(BuildContext context) {
    final control = widget.control;
    final options = control.options;
    final index = options.indexWhere((o) => o.value == control.value);
    final height = context.isTouchPlatform ? DovoSpacing.minTapTarget : 36.0;
    final sizes = [for (final option in options) control._labelSize(context, option, icons: false)];
    final widths = [for (final size in sizes) size.width.ceilToDouble() + DovoSegmentedControl._hPad * 2];
    if (index >= 0) {
      final start = widths.take(index).fold(0.0, (a, b) => a + b);
      _reveal(control.value, start, start + widths[index]);
    }
    return DovoTopInset(
      inset: (height - sizes.first.height) / 2,
      child: dovoDimmed(
        control.enabled,
        SizedBox(
          height: height,
          child: SingleChildScrollView(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < options.length; i++)
                  SizedBox(
                    width: widths[i],
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: _Segment(
                            option: options[i],
                            showIcon: false,
                            selected: i == index,
                            foreground: i == index ? DovoColors.textPrimary : DovoColors.textSecondary,
                            onTap: control.enabled && options[i].enabled ? () => control.onChanged(options[i].value) : null,
                          ),
                        ),
                        if (i == index)
                          const Positioned(
                            left: DovoSegmentedControl._hPad,
                            right: DovoSegmentedControl._hPad,
                            bottom: DovoSegmentedControl._underlineGap,
                            height: DovoSegmentedControl._underline,
                            child: DecoratedBox(decoration: DovoSegmentedControl._underlineDecoration),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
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
