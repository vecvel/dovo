// OWNER: HOM-29
//
// The PDF annotate and sign tool bars (owner 2026-11-26, option M2): a row of icon tabs spread
// across the width, the active one white over a short red line and the others grey, over one
// hairline that runs edge to edge; under it one strip with what the tool needs (actions, colours,
// sizes) that scrolls sideways from edge to edge when it is wider than the screen and sits centred
// when it isn't; and under that a one-line hint. No bar or pill behind them: they sit on the pages'
// own ground ([pdfPageGround]). Every control keeps a 44 pt target and its screen-reader label.
//
// Spacing (the padding rule, owner 2026-11-26), measured to what is drawn, not to the 44 pt targets:
// 12 pt from the tabs' line to the first thing under it (the strip's circles, or the hint when there
// is no strip), 8 pt from the strip to the hint, 12 pt under the last row (more where the home
// indicator needs it); the strip's first and last drawn circle sit on the page gutter.

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'pdf_color_memory.dart';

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

/// The space from the tabs' line to what is drawn under it, and under the last row.
const double pdfToolRowGap = 12;

/// The space from the strip's circles to the hint.
const double pdfToolHintGap = 8;

/// Windows at least this wide show labelled markup actions.
const double pdfAnnotateWideToolbar = 600;

/// The frame of the annotate and sign tool bars: the pages' ground, the side safe areas, and a
/// rebuild whenever the added [colors] change (loaded once). [builder] lays out the rows for the
/// page gutter and whether the window is wide.
class PdfToolbarFrame extends StatefulWidget {
  /// The frame around what [builder] makes.
  const PdfToolbarFrame({super.key, required this.colors, required this.builder});

  /// The colours added with "+" (none without it).
  final PdfColorMemory? colors;

  /// The tool bar's content for [gutter] and [wide].
  final Widget Function(BuildContext context, double gutter, bool wide) builder;

  @override
  State<PdfToolbarFrame> createState() => _PdfToolbarFrameState();
}

class _PdfToolbarFrameState extends State<PdfToolbarFrame> {
  @override
  void initState() {
    super.initState();
    widget.colors?.load();
  }

  @override
  Widget build(BuildContext context) {
    final memory = widget.colors;
    final body = LayoutBuilder(
      builder: (context, c) => widget.builder(context, DovoSpacing.pageGutter(c.maxWidth), c.maxWidth >= pdfAnnotateWideToolbar),
    );
    return ColoredBox(
      color: pdfPageGround,
      child: SafeArea(
        top: false,
        // The rows keep the home indicator's space themselves (PdfToolRows).
        bottom: false,
        child: memory == null ? body : ListenableBuilder(listenable: memory, builder: (context, _) => body),
      ),
    );
  }
}

/// The tool bar's rows under the tabs: the [strip] (if any) and the [hint] (if any), spaced to what
/// they draw.
class PdfToolRows extends StatelessWidget {
  /// The rows inside [gutter].
  const PdfToolRows({super.key, required this.gutter, this.strip = const [], this.stripKey, this.hint, this.hintKey});

  /// The page gutter.
  final double gutter;

  /// The strip's items (none: no strip).
  final List<Widget> strip;

  /// Key of the strip.
  final Key? stripKey;

  /// The hint, or null.
  final String? hint;

  /// Key of the hint.
  final Key? hintKey;

  @override
  Widget build(BuildContext context) {
    // The tallest drawn control sets the strip's top and bottom (dividers and text don't count).
    final controls = [for (final w in strip) if (w is DovoEdgeBleed) PdfOptionStrip.bleedOf(context, w)];
    final bleed = controls.isEmpty ? 0.0 : controls.reduce(math.min);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (strip.isNotEmpty) ...[
          SizedBox(height: pdfToolRowGap - bleed),
          PdfOptionStrip(key: stripKey, gutter: gutter, children: strip),
        ],
        if (hint case final hint?) ...[
          SizedBox(height: strip.isEmpty ? pdfToolRowGap : pdfToolHintGap - bleed),
          PdfToolHint(hint, gutter: gutter, key: hintKey),
        ],
        // Under the last row: 12 pt, or the home indicator's space when that is larger (not both).
        SizedBox(
          height: math.max(pdfToolRowGap, MediaQuery.paddingOf(context).bottom) - (hint == null && strip.isNotEmpty ? bleed : 0),
        ),
      ],
    );
  }
}

/// The strip under the tabs: [children] in one line that scrolls sideways from edge to edge when
/// it is wider than the screen, and sits centred when it isn't; its first and last drawn item sit
/// on the gutter.
class PdfOptionStrip extends StatelessWidget {
  /// The strip of [children] inside [gutter].
  const PdfOptionStrip({super.key, required this.gutter, required this.children});

  /// Where the first drawn item starts (the strip scrolls under the edges).
  final double gutter;

  /// The items.
  final List<Widget> children;

  /// How far [w]'s 44 pt target reaches past what it draws, on each side.
  static double bleedOf(BuildContext context, Widget w) => w is DovoEdgeBleed ? (w as DovoEdgeBleed).edgeBleed(context) : 0;

  @override
  Widget build(BuildContext context) {
    final start = children.isEmpty ? gutter : math.max(0.0, gutter - bleedOf(context, children.first));
    final end = children.isEmpty ? gutter : math.max(0.0, gutter - bleedOf(context, children.last));
    return LayoutBuilder(
      builder: (context, c) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsetsDirectional.only(start: start, end: end),
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: math.max(0, c.maxWidth - start - end)),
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
  /// The hint [text], inside the same [gutter] as the strip above it.
  const PdfToolHint(this.text, {super.key, required this.gutter});

  /// What the next tap does.
  final String text;

  /// The side space, the strip's.
  final double gutter;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.symmetric(horizontal: gutter),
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
class PdfColorAddButton extends StatelessWidget implements DovoEdgeBleed {
  /// The button picking a colour that starts at [initial].
  const PdfColorAddButton({super.key, required this.initial, required this.onPicked, this.enabled = true});

  /// What the draw starts from (the current colour).
  final Color initial;

  /// The chosen colour.
  final ValueChanged<Color> onPicked;

  /// False while a save runs.
  final bool enabled;

  /// What the button draws in its 44 pt target.
  static const double size = 28;

  @override
  double edgeBleed(BuildContext context) => (DovoSpacing.minTapTarget - size) / 2;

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
            width: size,
            height: size,
            decoration: DovoDepth.circle(color: DovoColors.surfaceElevated, side: const BorderSide(color: Color(0x4DFFFFFF))),
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
            child: const DovoIcon(DovoIcons.add, size: 16, color: DovoColors.textPrimary),
          ),
        ),
      ),
    );
  }
}
