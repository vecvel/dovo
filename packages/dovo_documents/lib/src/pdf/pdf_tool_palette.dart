// OWNER: HOM-29
//
// The floating tool palette of the PDF annotate and sign tool bars (owner 2026-11-26, option T4 with
// round buttons): a capsule centred under the pages holding round tool buttons, the active one
// filled red; under it, centred, the row with what the tool needs (colours, widths, actions, a
// hint). No bar behind them: they sit on the pages' own ground ([pdfPageGround]), so the palette
// floats under the last page. Every control keeps a 44 pt target and its screen-reader label.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

/// The ground the native viewer draws around the pages (PdfPlatformView), which the tool bars share.
const Color pdfPageGround = Color(0xFF07080C);

/// A capsule centred in the available width holding [children]; it scrolls sideways when they
/// don't fit.
class PdfToolPalette extends StatelessWidget {
  /// The palette of [children].
  const PdfToolPalette({super.key, required this.children});

  /// Round buttons, dividers and the style button.
  final List<Widget> children;

  /// Space inside the capsule around the buttons.
  static const double inset = 4;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        padding: const EdgeInsets.all(inset),
        decoration: ShapeDecoration(color: DovoColors.surfaceElevated, shape: DovoDepth.shape(DovoRadius.capsuleAll)),
        foregroundDecoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.capsuleAll)),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }
}

/// A thin upright line between groups of a [PdfToolPalette].
class PdfPaletteDivider extends StatelessWidget {
  /// The divider.
  const PdfPaletteDivider({super.key});

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
        child: SizedBox(width: DovoBorders.width, height: 24, child: ColoredBox(color: DovoColors.border)),
      );
}

/// A round palette button: a 40 pt circle in its 44 pt target, filled red when [selected].
class PdfPaletteButton extends StatelessWidget {
  /// The button of [icon] named [label].
  const PdfPaletteButton({super.key, required this.icon, required this.label, required this.onTap, this.selected = false});

  /// What the circle draws inside its 44 pt target.
  static const double size = 40;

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
      builder: (context, state) => SizedBox.square(
        dimension: DovoSpacing.minTapTarget,
        child: Center(
          child: Opacity(
            opacity: enabled ? 1 : DovoColors.disabledOpacity,
            child: AnimatedContainer(
              duration: DovoMotion.fast,
              curve: DovoMotion.curve,
              width: size,
              height: size,
              alignment: Alignment.center,
              decoration: selected
                  ? DovoDepth.circle(color: DovoColors.primary, side: BorderSide.none, highlight: DovoColors.highlightStrong)
                  : const ShapeDecoration(color: Color(0x00FFFFFF), shape: CircleBorder()),
              foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
              child: DovoIcon(icon, size: 20, color: selected ? DovoColors.onPrimary : DovoColors.textPrimary),
            ),
          ),
        ),
      ),
    );
  }
}

/// The row under a palette: [children] centred and wrapped inside the page gutter.
class PdfToolbarRow extends StatelessWidget {
  /// A row of [children] inside [gutter].
  const PdfToolbarRow({super.key, required this.gutter, required this.children});

  /// The page gutter on both sides.
  final double gutter;

  /// The row's items.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: gutter),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: DovoSpacing.xs,
        runSpacing: DovoSpacing.xxs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      ),
    );
  }
}
