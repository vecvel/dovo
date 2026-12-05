import 'package:flutter/widgets.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import '../foundation/dovo_internal.dart';
import 'dovo_chips.dart';
import 'dovo_menu.dart';
import 'dovo_pressable.dart';
import 'dovo_row_layout.dart';

/// Text tabs that switch between sections of one panel or sheet (owner 2026-11-26): the labels
/// sit in a row from the content edge, the selected one in the primary text colour with a 2 pt red
/// line under it, the others secondary, all over one hairline. Choosing a value (a quality, a mode
/// that changes the media) stays a [DovoSegmentedControl], a row of pills; tabs only change what is
/// shown.
///
/// The row scrolls sideways when the labels are wider than the space. A [trailing] control (a
/// compare button) sits at the row's end, and the hairline runs under it too, from edge to edge of
/// the sheet or panel like the header's line.
class DovoTabs<T> extends StatelessWidget {
  const DovoTabs({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.semanticLabel,
    this.enabled = true,
    this.trailing,
  });

  final T value;
  final List<DovoOption<T>> options;
  final ValueChanged<T> onChanged;

  /// Read out for the group ("Sections").
  final String? semanticLabel;

  /// False dims the tabs and ignores taps.
  final bool enabled;

  /// A control at the end of the row, over the same line.
  final Widget? trailing;

  /// Space between two labels.
  static const double gap = 20;

  /// Height of the selected line.
  static const double lineHeight = 2;

  static const TextStyle _labelStyle = TextStyle(fontSize: 14, height: 1.2);

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    final height = context.isTouchPlatform ? DovoSpacing.minTapTarget : 36.0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                container: true,
                label: semanticLabel,
                child: SizedBox(
                  height: height,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < options.length; i++) ...[
                          if (i > 0) const SizedBox(width: gap),
                          _Tab(
                            option: options[i],
                            selected: options[i].value == value,
                            onTap: enabled && options[i].enabled ? () => onChanged(options[i].value) : null,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (trailing case final trailing?) ...[const SizedBox(width: DovoSpacing.sm), trailing],
          ],
        ),
        // The line under the tabs runs over the content padding, edge to edge.
        DovoRowBleed.edgeToEdge(
          context,
          SizedBox(height: DovoBorders.hairline.width, child: ColoredBox(color: DovoBorders.hairline.color)),
        ),
      ],
    );
  }
}

class _Tab<T> extends StatefulWidget {
  const _Tab({required this.option, required this.selected, required this.onTap});

  final DovoOption<T> option;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_Tab<T>> createState() => _TabState<T>();
}

class _TabState<T> extends State<_Tab<T>> {
  @override
  void initState() {
    super.initState();
    if (widget.selected) _reveal(animate: false);
  }

  @override
  void didUpdateWidget(_Tab<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected && !oldWidget.selected) _reveal(animate: true);
  }

  /// Scrolls the row so the selected tab shows when the labels are wider than the space.
  void _reveal({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Only the tab row moves (its own sideways scroll), never the panel or sheet around it.
      final scrollable = mounted ? Scrollable.maybeOf(context) : null;
      final box = mounted ? context.findRenderObject() : null;
      final viewport = scrollable?.context.findRenderObject();
      if (scrollable == null || box is! RenderBox || viewport is! RenderBox || !box.attached) return;
      final row = scrollable.position;
      // A tab already in view stays put; one cut off at an end scrolls just far enough.
      final policy = box.localToGlobal(Offset.zero).dx < viewport.localToGlobal(Offset.zero).dx
          ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
          : ScrollPositionAlignmentPolicy.keepVisibleAtEnd;
      row.ensureVisible(box,
          alignmentPolicy: policy, duration: animate ? DovoMotion.normal : Duration.zero, curve: DovoMotion.curve);
    });
  }

  @override
  Widget build(BuildContext context) {
    final option = widget.option, selected = widget.selected, onTap = widget.onTap;
    return DovoPressable.builder(
      onTap: onTap,
      enabled: onTap != null,
      selected: selected,
      semanticLabel: option.label,
      builder: (context, state) {
        // Owner rule: no hover or press tint; hardware-keyboard focus lights the label.
        final color = selected || state.focused ? DovoColors.textPrimary : DovoColors.textSecondary;
        return dovoDimmed(
            onTap != null,
            Stack(
              alignment: Alignment.center,
              children: [
                ExcludeSemantics(
                  child: AnimatedDefaultTextStyle(
                    duration: DovoMotion.fast,
                    curve: DovoMotion.curve,
                    style: DefaultTextStyle.of(context).style.merge(DovoTabs._labelStyle.copyWith(
                          color: color,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                        )),
                    child: Text(option.label, maxLines: 1, softWrap: false),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: AnimatedContainer(
                    duration: DovoMotion.fast,
                    curve: DovoMotion.curve,
                    height: DovoTabs.lineHeight,
                    decoration: BoxDecoration(
                      color: selected ? DovoColors.primary : const Color(0x00FFFFFF),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(DovoTabs.lineHeight)),
                    ),
                  ),
                ),
              ],
            ));
      },
    );
  }
}
