import 'dart:math' as math;

import 'package:flutter/rendering.dart' show FlexParentData, RenderFlex;
import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_edge_fade.dart';
import 'dovo_menu.dart';
import 'dovo_pressable.dart';
import 'dovo_row_layout.dart' show DovoStripBleed, DovoTopInset;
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

/// A row of choice chips (owner 2026-12-05): one line that scrolls sideways when the chips don't
/// fit, never wrapping. It runs over the content's side padding to the panel's edges
/// ([DovoStripBleed]) with the first chip on the content's edge, fades softly where more chips wait
/// past an edge, and scrolls the selected chip into view (itself only, never the page).
class DovoChipGroup extends StatefulWidget {
  const DovoChipGroup({super.key, required this.children, this.spacing = 8});

  final List<Widget> children;
  final double spacing;

  @override
  State<DovoChipGroup> createState() => _DovoChipGroupState();
}

class _DovoChipGroupState extends State<DovoChipGroup> {
  final _scroll = ScrollController();
  final _row = GlobalKey();
  int _revealed = -1;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  int get _selected => widget.children.indexWhere((c) => switch (c) {
        DovoChoiceChip(:final selected) || DovoTabPill(:final selected) => selected,
        _ => false,
      });

  /// Scrolls just far enough that chip [index] sits inside the content's edges ([bleed] in from
  /// the row's ends); nothing moves when it shows already.
  void _reveal(int index, double bleed) {
    if (index == _revealed) return;
    _revealed = index;
    if (index < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      var chip = (_row.currentContext?.findRenderObject() as RenderFlex?)?.firstChild;
      for (var i = 0; i < index && chip != null; i++) {
        chip = (chip.parentData! as FlexParentData).nextSibling;
      }
      if (chip == null) return;
      final position = _scroll.position;
      final start = bleed + (chip.parentData! as FlexParentData).offset.dx, end = start + chip.size.width;
      final view = position.viewportDimension, offset = position.pixels;
      final target = start - bleed < offset ? start - bleed : (end + bleed > offset + view ? end + bleed - view : offset);
      if (target != offset) _scroll.jumpTo(target.clamp(position.minScrollExtent, position.maxScrollExtent));
    });
  }

  @override
  Widget build(BuildContext context) {
    final bleed = DovoStripBleed.of(context);
    _reveal(_selected, bleed);
    return LayoutBuilder(builder: (context, constraints) {
      // No chip is wider than the content: a long label still shortens with an ellipsis.
      final widest = constraints.maxWidth;
      return DovoStripBleed.wrap(
        context,
        DovoScrollEdgeFade(
          width: math.max(bleed, DovoSpacing.xl),
          child: SingleChildScrollView(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(horizontal: bleed),
            child: Row(
              key: _row,
              spacing: widget.spacing,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final chip in widget.children)
                  widest.isFinite ? ConstrainedBox(constraints: BoxConstraints(maxWidth: widest), child: chip) : chip,
              ],
            ),
          ),
        ),
      );
    });
  }
}

/// Text tabs, left-aligned (owner 2026-12-03): no track or border; each label at its own width
/// from the content's left edge with a [_gap] after it, the labels grey and the chosen one white
/// with a short brand-red underline that slides to it. Icons show only when every tab fits with
/// them; a row too wide for its space scrolls sideways (itself only) to show the chosen tab.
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

  /// The space after each label; it belongs to that label's tap area.
  static const double _gap = 24;
  static const double _iconWidth = 15 + 6;
  static const TextStyle _labelStyle = TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.2);

  /// The underline under the chosen label: its thickness and how far above the control's bottom.
  static const double _underline = 2;
  static const double _underlineGap = 6;
  static const BoxDecoration _underlineDecoration =
      BoxDecoration(color: DovoColors.primary, borderRadius: BorderRadius.all(Radius.circular(1)));

  /// How big the label of [option] is drawn: its width (with its icon when shown) and its line
  /// height.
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

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        var icons = options.any((o) => o.icon != null);
        if (icons) {
          final sizes = [for (final option in options) _labelSize(context, option, icons: true)];
          final width = sizes.fold(0.0, (sum, size) => sum + size.width.ceilToDouble() + _gap);
          icons = constraints.maxWidth.isFinite && width <= constraints.maxWidth;
        }
        return _Tabs<T>(control: this, icons: icons);
      },
    );
  }
}

class _Tabs<T> extends StatefulWidget {
  const _Tabs({super.key, required this.control, required this.icons});

  final DovoSegmentedControl<T> control;
  final bool icons;

  @override
  State<_Tabs<T>> createState() => _TabsState<T>();
}

class _TabsState<T> extends State<_Tabs<T>> {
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
    final touch = context.isTouchPlatform;
    final height = touch ? DovoSpacing.minTapTarget : 36.0;
    final sizes = [for (final option in options) control._labelSize(context, option, icons: widget.icons)];
    // Each tab is its label and the same gap after it (the last too, so it is no sliver to tap);
    // the label sits at the tab's left.
    final labels = [for (final size in sizes) size.width.ceilToDouble()];
    final tabs = [for (final label in labels) label + DovoSegmentedControl._gap];
    final starts = [0.0];
    for (final tab in tabs.take(tabs.length - 1)) {
      starts.add(starts.last + tab);
    }
    if (index >= 0) _reveal(control.value, starts[index], starts[index] + labels[index]);
    // Nothing is drawn above the labels (they sit in the middle of full-height tap targets), so a
    // sheet measures the gap under its header line to them, as it does to a section header's title.
    return DovoTopInset(
      inset: (height - sizes.first.height) / 2,
      child: dovoDimmed(
        control.enabled,
        SizedBox(
          height: height,
          child: SingleChildScrollView(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: starts.last + tabs.last,
              child: Stack(
                children: [
                  Row(
                    children: [
                      for (var i = 0; i < options.length; i++)
                        SizedBox(
                          width: tabs[i],
                          child: _Segment(
                            option: options[i],
                            showIcon: widget.icons,
                            selected: i == index,
                            foreground: i == index ? DovoColors.textPrimary : DovoColors.textSecondary,
                            onTap: control.enabled && options[i].enabled ? () => control.onChanged(options[i].value) : null,
                          ),
                        ),
                    ],
                  ),
                  if (index >= 0)
                    AnimatedPositioned(
                      duration: DovoMotion.normal,
                      curve: DovoMotion.curve,
                      left: starts[index],
                      bottom: DovoSegmentedControl._underlineGap,
                      width: labels[index],
                      height: DovoSegmentedControl._underline,
                      child: const DecoratedBox(decoration: DovoSegmentedControl._underlineDecoration),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One tab: its label (and icon) at its left, over the tab's whole height and width.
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
        return AnimatedContainer(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          alignment: AlignmentDirectional.centerStart,
          decoration: ShapeDecoration(
            color: tint ? DovoColors.hover : const Color(0x00FFFFFF),
            shape: DovoDepth.shape(DovoRadius.smAll),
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
                      overflow: TextOverflow.visible,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
