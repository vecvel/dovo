// OWNER: HOM-29
//
// The PDF annotate and sign tool bars (owner 2026-11-26, option M2): a row of icon tabs spread
// across the width, the active one white over a short red line and the others grey, over one
// hairline that runs edge to edge; under it one strip with what the tool needs (actions, colours,
// sizes) that scrolls sideways from edge to edge when it is wider than the screen and sits centred
// when it isn't; and under that a one-line hint. No bar or pill behind them: they sit on the pages'
// own ground ([pdfPageGround]). Every control keeps a 44 pt target and its screen-reader label.

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

/// The ground the native viewer draws around the pages (PdfPlatformView), which the tool bars share.
const Color pdfPageGround = Color(0xFF07080C);

/// A row of tool tabs spread across the width over an edge-to-edge hairline; it scrolls sideways
/// when the tabs don't fit (many saved signatures).
class PdfToolTabs extends StatelessWidget {
  /// The row of [children] inside [gutter].
  const PdfToolTabs({super.key, required this.gutter, required this.children});

  /// The page gutter on both sides.
  final double gutter;

  /// Tabs, dividers and the style tab.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(border: Border(bottom: DovoBorders.hairline)),
      child: LayoutBuilder(
        builder: (context, c) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: EdgeInsets.symmetric(horizontal: gutter),
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: math.max(0, c.maxWidth - 2 * gutter)),
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: children),
          ),
        ),
      ),
    );
  }
}

/// A thin upright line between groups of tabs or strip items.
class PdfToolDivider extends StatelessWidget {
  /// The divider.
  const PdfToolDivider({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
        child: SizedBox(width: DovoBorders.width, height: 22, child: ColoredBox(color: DovoColors.border)),
      );
}

/// One tool tab: its glyph in a 44 pt target, white over a short red line when [selected], grey
/// otherwise.
class PdfToolTab extends StatelessWidget {
  /// The tab of [icon] named [label].
  const PdfToolTab({super.key, required this.icon, required this.label, required this.onTap, this.selected = false});

  /// Width of the selected line.
  static const double lineWidth = 24;

  /// The glyph.
  final IconData icon;

  /// Its spoken name and tooltip.
  final String label;

  /// Picks it.
  final VoidCallback? onTap;

  /// It is the active tool.
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return DovoPressable.builder(
      onTap: onTap,
      enabled: enabled,
      selected: selected,
      semanticLabel: label,
      tooltip: label,
      builder: (context, state) => Opacity(
        opacity: enabled ? 1 : DovoColors.disabledOpacity,
        child: PdfTabLine(
          selected: selected,
          child: DovoIcon(icon, size: 22, color: selected || state.focused ? DovoColors.textPrimary : DovoColors.textSecondary),
        ),
      ),
    );
  }
}

/// [child] centred in a 44 pt tab with the red selected line at its foot when [selected].
class PdfTabLine extends StatelessWidget {
  /// The tab around [child].
  const PdfTabLine({super.key, required this.child, required this.selected, this.minWidth = DovoSpacing.minTapTarget});

  /// What the tab shows.
  final Widget child;

  /// Draws the red line.
  final bool selected;

  /// The tab's least width.
  final double minWidth;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: minWidth, minHeight: DovoSpacing.minTapTarget),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Padding(padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs), child: child),
          Positioned(
            bottom: 0,
            child: AnimatedContainer(
              duration: DovoMotion.fast,
              curve: DovoMotion.curve,
              width: PdfToolTab.lineWidth,
              height: 2,
              decoration: BoxDecoration(
                color: selected ? DovoColors.primary : const Color(0x00FFFFFF),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(2)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The strip under the tabs: [children] in one line that scrolls sideways from edge to edge when
/// it is wider than the screen, and sits centred when it isn't.
class PdfOptionStrip extends StatelessWidget {
  /// The strip of [children] starting [gutter] in.
  const PdfOptionStrip({super.key, required this.gutter, required this.children});

  /// Where the first item starts (the strip scrolls under the edges).
  final double gutter;

  /// The items.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: math.max(0, gutter - DovoSpacing.xs)),
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: math.max(0, c.maxWidth - 2 * math.max(0, gutter - DovoSpacing.xs))),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final (i, w) in children.indexed) ...[if (i > 0) const SizedBox(width: DovoSpacing.xxs), w],
            ],
          ),
        ),
      ),
    );
  }
}

/// The one-line hint under the strip.
class PdfToolHint extends StatelessWidget {
  /// The hint [text].
  const PdfToolHint(this.text, {super.key});

  /// What the next tap does.
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.lg),
        child: Text(
          text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: DovoTextStyles.footnote.copyWith(color: DovoColors.textSecondary),
        ),
      );
}

/// The "+" at the end of a colour row: opens a picker for any colour.
class PdfColorAddButton extends StatelessWidget {
  /// The button picking a colour that starts at [initial].
  const PdfColorAddButton({super.key, required this.initial, required this.onPicked, this.enabled = true});

  /// What the draw starts from (the current colour).
  final Color initial;

  /// The chosen colour.
  final ValueChanged<Color> onPicked;

  /// False while a save runs.
  final bool enabled;

  Future<void> _open(BuildContext context) async {
    final current = ValueNotifier<Color>(initial);
    final picked = await showDovoSheet<Color>(
      context,
      title: 'Custom colour',
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ValueListenableBuilder<Color>(
            valueListenable: current,
            builder: (context, value, _) => DovoColorPicker(
              color: value,
              showOpacity: false,
              semanticLabel: 'Custom colour',
              onChanged: (c) => current.value = c,
            ),
          ),
          const SizedBox(height: DovoSpacing.md),
          DovoButton.primary(
            key: const ValueKey('pdf-color-use'),
            label: 'Use colour',
            semanticLabel: 'Use colour',
            onPressed: () => Navigator.of(context).pop(current.value),
          ),
        ],
      ),
    );
    current.dispose();
    if (picked != null) onPicked(picked.withValues(alpha: 1));
  }

  @override
  Widget build(BuildContext context) {
    return DovoPressable.builder(
      onTap: enabled ? () => _open(context) : null,
      enabled: enabled,
      semanticLabel: 'Custom colour',
      tooltip: 'Custom colour',
      builder: (context, state) => SizedBox.square(
        dimension: DovoSpacing.minTapTarget,
        child: Center(
          child: Container(
            width: 28,
            height: 28,
            decoration: DovoDepth.circle(color: DovoColors.surfaceElevated, side: const BorderSide(color: Color(0x4DFFFFFF))),
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
            child: const DovoIcon(DovoIcons.add, size: 16, color: DovoColors.textPrimary),
          ),
        ),
      ),
    );
  }
}
