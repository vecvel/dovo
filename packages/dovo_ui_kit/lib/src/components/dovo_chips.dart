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
import 'dovo_row_layout.dart' show DovoStripBleed;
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

/// A filter, sort or choice chip: a §8 capsule pill, 32 pt visual inside a 44 pt target on touch.
/// [DovoSegmentedControl] is a row of these.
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

/// A choice of one value (a quality, a mode that changes the media) as a row of [DovoChoiceChip]
/// pills in a [DovoChipGroup] (owner 2026-12-05): the chosen one filled brand red, the others grey
/// capsules, each with its option's icon. A row too wide for its space scrolls sideways to the
/// panel's edges and shows the chosen pill. [enabled] false dims every pill and ignores taps; an
/// option that isn't enabled dims on its own.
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

  @override
  Widget build(BuildContext context) {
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
}
