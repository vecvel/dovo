// OWNER: HOM-29
//
// The annotate toolbar under the PDF pages (HOM plan §8.5; Cinema B, DESIGN_SYSTEM §7–§8; owner
// 2026-11-26, option T4): a floating palette of round tools (Select, Pen, Text, Eraser) where only
// the active tool is red, ending with the tool's current colour, which shows or hides the row under
// the palette. That row holds what the tool needs: Highlight / Underline / Strike through for the
// text selection with the markup colours; the pen's colours and widths; the text colours; a hint
// for the eraser; and Edit text / Delete for a selected mark. Colour swatches and width dots are
// neutral: the chosen one carries a check or a raised tile, never an outline. Every control is at
// least 44 pt, labelled for screen readers, without hover or press tints. Nothing here logs
// annotation text (rule 30).

import '../pdf_color_memory.dart';
import '../pdf_tool_palette.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import 'pdf_annotate_model.dart';

/// Windows at least this wide show labelled markup actions.
const double pdfAnnotateWideToolbar = 600;

/// The spoken names of the model's colours.
const Map<int, String> pdfAnnotateColorNames = {
  0xFFFFD60A: 'Yellow',
  0xFF34C759: 'Green',
  0xFF5AC8FA: 'Blue',
  0xFFFF6FB5: 'Pink',
  0xFFE53935: 'Red',
  0xFF1C1C1E: 'Black',
  0xFF1E6FE5: 'Blue',
  0xFF2E9E44: 'Green',
};

/// The label and icon of [tool].
(String, IconData) pdfAnnotateToolLook(PdfAnnotateTool tool) => switch (tool) {
      PdfAnnotateTool.select => ('Select', DovoIcons.select),
      PdfAnnotateTool.pen => ('Pen', DovoIcons.pen),
      PdfAnnotateTool.text => ('Text', DovoIcons.textTool),
      PdfAnnotateTool.eraser => ('Eraser', DovoIcons.eraser),
    };

/// The toolbar of an annotate session.
class PdfAnnotateToolbar extends StatefulWidget {
  /// The toolbar of [model]; [hasTextSelection] enables the markup actions.
  const PdfAnnotateToolbar({
    super.key,
    required this.model,
    required this.hasTextSelection,
    required this.onMarkup,
    required this.onDeleteSelected,
    required this.onEditSelected,
    this.enabled = true,
    this.colors,
  });

  /// The session.
  final PdfAnnotateModel model;

  /// The viewer has a text selection.
  final bool hasTextSelection;

  /// Marks the selected text with highlight, underline or strike-through.
  final ValueChanged<PdfAnnotationKind> onMarkup;

  /// Deletes the selected mark.
  final VoidCallback onDeleteSelected;

  /// Edits the selected text box.
  final VoidCallback onEditSelected;

  /// False while a save runs.
  final bool enabled;

  /// The colours added with "+", shown after the built-in ones (none without it).
  final PdfColorMemory? colors;

  @override
  State<PdfAnnotateToolbar> createState() => _PdfAnnotateToolbarState();
}

class _PdfAnnotateToolbarState extends State<PdfAnnotateToolbar> {
  /// Whether the strip under the tabs shows (the style tab folds it away for more page).
  bool _showOptions = true;

  PdfAnnotateModel get model => widget.model;
  bool get enabled => widget.enabled;

  /// The colour the active tool draws with, or null for the eraser.
  int? get _toolColor => switch (model.tool) {
        PdfAnnotateTool.select => model.markupColor,
        PdfAnnotateTool.pen => model.penColor,
        PdfAnnotateTool.text => model.textColor,
        PdfAnnotateTool.eraser => null,
      };

  @override
  void initState() {
    super.initState();
    widget.colors?.load();
  }

  @override
  Widget build(BuildContext context) {
    final memory = widget.colors;
    final body = LayoutBuilder(
      builder: (context, c) {
        final wide = c.maxWidth >= pdfAnnotateWideToolbar;
        final gutter = DovoSpacing.pageGutter(c.maxWidth);
        final options = _options(wide);
        final hint = _hint();
        // A selected mark's actions always show, folded or not.
        final showStrip = options.isNotEmpty && (_showOptions || model.selected != null);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _tabs(gutter),
            PdfToolRows(
              gutter: gutter,
              strip: showStrip ? options : const [],
              stripKey: const ValueKey('pdf-annotate-strip'),
              hint: showStrip || options.isEmpty ? hint : null,
              hintKey: const ValueKey('pdf-annotate-hint'),
            ),
          ],
        );
      },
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

  Widget _tabs(double gutter) {
    final color = _toolColor;
    return PdfToolTabs(
      gutter: gutter,
      children: [
        for (final tool in PdfAnnotateTool.values)
          PdfToolTab(
            key: ValueKey('pdf-annotate-tool-${tool.name}'),
            icon: pdfAnnotateToolLook(tool).$2,
            label: pdfAnnotateToolLook(tool).$1,
            selected: model.tool == tool,
            onTap: enabled ? () => model.tool = tool : null,
          ),
        if (color != null)
          PdfAnnotateStyleButton(
            key: const ValueKey('pdf-annotate-style'),
            color: Color(color),
            open: _showOptions,
            onTap: () => setState(() => _showOptions = !_showOptions),
          ),
      ],
    );
  }

  /// What the next tap does, or null when the strip says it all.
  String? _hint() {
    final selected = model.selected;
    return switch (model.tool) {
      PdfAnnotateTool.select when !widget.hasTextSelection && selected == null => 'Select text to mark it',
      PdfAnnotateTool.text when selected == null => 'Tap the page to add text',
      PdfAnnotateTool.eraser => 'Tap a mark to remove it',
      _ => null,
    };
  }

  List<Widget> _options(bool wide) {
    final hasTextSelection = widget.hasTextSelection;
    final children = <Widget>[];
    final selected = model.selected;
    if (selected != null) {
      if (selected.annotation?.kind == PdfAnnotationKind.freeText) {
        children.add(_action('pdf-annotate-edit', DovoIcons.edit, 'Edit text', enabled ? widget.onEditSelected : null, wide));
      }
      children.add(_action('pdf-annotate-delete', DovoIcons.delete, 'Delete', enabled ? widget.onDeleteSelected : null, wide));
    }
    switch (model.tool) {
      case PdfAnnotateTool.select:
        final can = enabled && hasTextSelection;
        children
          ..add(_action('pdf-annotate-highlight', DovoIcons.highlighter, 'Highlight',
              can ? () => widget.onMarkup(PdfAnnotationKind.highlight) : null, wide))
          ..add(_action('pdf-annotate-underline', DovoIcons.underline, 'Underline',
              can ? () => widget.onMarkup(PdfAnnotationKind.underline) : null, wide))
          ..add(_action('pdf-annotate-strike', DovoIcons.strikethrough, 'Strike through',
              can ? () => widget.onMarkup(PdfAnnotationKind.strikeOut) : null, wide))
          ..add(const PdfToolDivider())
          ..addAll(_swatches(PdfAnnotateModel.markupColors, model.markupColor, (c) => model.markupColor = c, 'markup'));
      case PdfAnnotateTool.pen:
        if (children.isNotEmpty) children.add(const PdfToolDivider());
        children
          ..addAll([
            for (final (i, w) in PdfAnnotateModel.penWidths.indexed)
              PdfAnnotateWidthDot(
                key: ValueKey('pdf-annotate-width-$i'),
                width: w,
                label: const ['Fine', 'Medium', 'Bold'][i],
                selected: model.penWidth == w,
                onTap: enabled ? () => model.penWidth = w : null,
              ),
          ])
          ..add(const PdfToolDivider())
          ..addAll(_swatches(PdfAnnotateModel.inkColors, model.penColor, (c) => model.penColor = c, 'pen'));
      case PdfAnnotateTool.text:
        if (children.isNotEmpty) children.add(const PdfToolDivider());
        children.addAll(_swatches(PdfAnnotateModel.inkColors, model.textColor, (c) => model.textColor = c, 'text'));
      case PdfAnnotateTool.eraser:
        break;
    }
    return children;
  }

  /// The built-in [colors], then the added ones, then "+".
  List<Widget> _swatches(List<int> colors, int current, ValueChanged<int> pick, String group) {
    final added = [
      for (final c in widget.colors?.colors ?? const <int>[])
        if (!colors.contains(c)) c,
    ];
    return [
      for (final c in [...colors, ...added])
        PdfAnnotateSwatch(
          key: ValueKey('pdf-annotate-$group-color-${c.toRadixString(16)}'),
          color: Color(c),
          label: pdfAnnotateColorNames[c] ?? 'Custom colour',
          selected: current == c,
          onTap: enabled ? () => pick(c) : null,
        ),
      PdfColorAddButton(
        key: ValueKey('pdf-annotate-$group-color-add'),
        initial: Color(current),
        enabled: enabled,
        onPicked: (c) {
          final argb = c.toARGB32();
          widget.colors?.add(argb);
          pick(argb);
        },
      ),
    ];
  }

  Widget _action(String key, IconData icon, String label, VoidCallback? onTap, bool wide) {
    if (wide) {
      return DovoButton.secondary(
          key: ValueKey(key), label: label, icon: icon, size: DovoButtonSize.sm, semanticLabel: label, onPressed: onTap);
    }
    return DovoIconButton.toolbar(key: ValueKey(key), icon: icon, tooltip: label, semanticLabel: label, onPressed: onTap);
  }
}

/// The tabs' last item: the active tool's colour; it shows or hides the strip of colours, widths
/// and actions under the tabs.
class PdfAnnotateStyleButton extends StatelessWidget {
  /// The button showing [color]; [open] while the row shows.
  const PdfAnnotateStyleButton({super.key, required this.color, required this.open, required this.onTap});

  /// The colour disc inside the ring.
  static const double disc = 20;

  /// The tool's colour.
  final Color color;

  /// The row under the palette shows.
  final bool open;

  /// Shows or hides the row.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = open ? 'Hide colours and sizes' : 'Show colours and sizes';
    return DovoPressable.builder(
      onTap: onTap,
      selected: open,
      semanticLabel: label,
      tooltip: label,
      // The colour alone, like a tab; no line, it is not a tool.
      builder: (context, state) => PdfTabLine(
        selected: false,
        child: Container(
          width: disc,
          height: disc,
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
          decoration: DovoDepth.circle(
            color: color,
            side: color.computeLuminance() < 0.05 ? const BorderSide(color: Color(0x4DFFFFFF)) : DovoBorders.hairline,
          ),
        ),
      ),
    );
  }
}

/// A colour swatch: a 28 pt disc in a 44 pt target; the chosen one shows a check.
class PdfAnnotateSwatch extends StatelessWidget implements DovoEdgeBleed {
  /// What a swatch draws inside its 44 pt target.
  static const double size = 28;

  /// A swatch of [color] named [label].
  const PdfAnnotateSwatch({super.key, required this.color, required this.label, required this.selected, required this.onTap});

  /// The colour.
  final Color color;

  /// Its spoken name.
  final String label;

  /// It is the chosen colour.
  final bool selected;

  /// Picks it.
  final VoidCallback? onTap;

  @override
  double edgeBleed(BuildContext context) => (DovoSpacing.minTapTarget - size) / 2;

  @override
  Widget build(BuildContext context) {
    final check = color.computeLuminance() > 0.4 ? DovoColors.textOnLight : DovoColors.textPrimary;
    return DovoPressable.builder(
      onTap: onTap,
      enabled: onTap != null,
      selected: selected,
      semanticLabel: label,
      tooltip: label,
      builder: (context, state) => SizedBox.square(
        dimension: DovoSpacing.minTapTarget,
        child: Center(
          child: Container(
            width: PdfAnnotateSwatch.size,
            height: PdfAnnotateSwatch.size,
            // A dark disc (black ink) gets a lighter neutral edge so it reads on the dark bar.
            decoration: DovoDepth.circle(
              color: color,
              side: color.computeLuminance() < 0.05 ? const BorderSide(color: Color(0x4DFFFFFF)) : DovoBorders.hairline,
            ),
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
            child: selected ? DovoIcon(DovoIcons.check, size: 16, color: check) : null,
          ),
        ),
      ),
    );
  }
}

/// A pen width: a dot of that width in a 44 pt target; the chosen one sits on a raised tile.
class PdfAnnotateWidthDot extends StatelessWidget implements DovoEdgeBleed {
  /// The tile a width dot draws inside its 44 pt target.
  static const double size = 34;

  /// The dot of [width] points named [label].
  const PdfAnnotateWidthDot({super.key, required this.width, required this.label, required this.selected, required this.onTap});

  /// Width in points.
  final double width;

  /// Its spoken name.
  final String label;

  /// It is the chosen width.
  final bool selected;

  /// Picks it.
  final VoidCallback? onTap;

  @override
  double edgeBleed(BuildContext context) => (DovoSpacing.minTapTarget - size) / 2;

  @override
  Widget build(BuildContext context) {
    final dot = (width * 2.2).clamp(4.0, 16.0);
    return DovoPressable.builder(
      onTap: onTap,
      enabled: onTap != null,
      selected: selected,
      semanticLabel: '$label pen',
      tooltip: '$label pen',
      builder: (context, state) => SizedBox.square(
        dimension: DovoSpacing.minTapTarget,
        child: Center(
          child: Container(
            width: PdfAnnotateWidthDot.size,
            height: PdfAnnotateWidthDot.size,
            alignment: Alignment.center,
            decoration: selected ? DovoDepth.iconTile(borderRadius: DovoRadius.capsuleAll) : null,
            foregroundDecoration: DovoDepth.focusRing(focused: state.focused, circle: true),
            child: Container(
              width: dot,
              height: dot,
              decoration: const BoxDecoration(color: DovoColors.textPrimary, shape: BoxShape.circle),
            ),
          ),
        ),
      ),
    );
  }
}
