// OWNER: HOM-30
//
// The sign toolbar under the PDF pages (HOM plan §8.5; Cinema B, DESIGN_SYSTEM §7–§8; owner
// 2026-11-26, option M2): a row of tabs (New and Saved signatures, then the saved signatures as ink
// without paper, the chosen one white over a red line, the others grey) that scrolls sideways when
// it doesn't fit; under it one strip with the ink colours (built-in, added, and "+" for any colour;
// the selected signature and every one placed after take it, none chosen keeps each as it was
// saved) and Delete for a selected signature; under that one line saying what a tap does next.
// Every control is at least 44 pt and labelled for screen readers, without hover or press tints
// and without accent outlines. Nothing here logs a path (rule 30).

import '../pdf_color_memory.dart';
import '../pdf_tool_palette.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import '../../signatures/signature_image.dart' show signatureInkColors, signatureInkNames;
import '../../signatures/signature_list.dart';
import '../../signatures/signature_store.dart';
import '../annotate/pdf_annotate_toolbar.dart' show PdfAnnotateSwatch, pdfAnnotateWideToolbar;
import 'pdf_sign_model.dart';

/// What the sign toolbar says the next tap does.
String pdfSignHint(PdfSignModel model) {
  if (model.signature == null) return 'Choose or create a signature';
  if (model.selectedId != null) return 'Drag to move it, or drag the round handle to resize';
  if (model.items.isEmpty) return 'Tap the page where the signature goes';
  return 'Tap a signature to move it, or tap a page to add another';
}

/// The toolbar of a sign session.
class PdfSignToolbar extends StatefulWidget {
  /// The toolbar of [model] over [store].
  const PdfSignToolbar({
    super.key,
    required this.model,
    required this.store,
    required this.onNew,
    required this.onManage,
    required this.onDeleteSelected,
    this.enabled = true,
    this.colors,
  });

  /// The session.
  final PdfSignModel model;

  /// The saved signatures.
  final SignatureStore store;

  /// "New signature".
  final VoidCallback onNew;

  /// "Saved signatures".
  final VoidCallback onManage;

  /// Deletes the selected signature from the page.
  final VoidCallback onDeleteSelected;

  /// False while a save runs.
  final bool enabled;

  /// The colours added with "+", shown after the built-in inks (none without it).
  final PdfColorMemory? colors;

  @override
  State<PdfSignToolbar> createState() => _PdfSignToolbarState();
}

class _PdfSignToolbarState extends State<PdfSignToolbar> {
  PdfSignModel get model => widget.model;
  bool get enabled => widget.enabled;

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
        final strip = _strip(wide);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SignatureListBuilder(store: widget.store, builder: (context, list) => _tabs(gutter, list ?? const [])),
            if (strip.isNotEmpty) ...[
              const SizedBox(height: DovoSpacing.xxs),
              PdfOptionStrip(key: const ValueKey('pdf-sign-options'), gutter: gutter, children: strip),
            ],
            PdfToolHint(pdfSignHint(model), key: const ValueKey('pdf-sign-hint')),
          ],
        );
      },
    );
    return ColoredBox(
      color: pdfPageGround,
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: DovoSpacing.xs),
        child: memory == null ? body : ListenableBuilder(listenable: memory, builder: (context, _) => body),
      ),
    );
  }

  /// "New", "Saved signatures" (when there are any), then every saved signature, the chosen one
  /// over the red line; "New" always first.
  Widget _tabs(double gutter, List<SavedSignature> signatures) => PdfToolTabs(
        key: const ValueKey('pdf-sign-strip'),
        gutter: gutter,
        children: [
          PdfToolTab(
            key: const ValueKey('sign-new-signature'),
            icon: DovoIcons.add,
            label: 'New signature',
            onTap: enabled ? widget.onNew : null,
          ),
          if (signatures.isNotEmpty) ...[
            PdfToolTab(
              key: const ValueKey('sign-manage-signatures'),
              icon: DovoIcons.sign,
              label: 'Saved signatures',
              onTap: enabled ? widget.onManage : null,
            ),
            const PdfToolDivider(),
            for (final (i, s) in signatures.indexed)
              DovoPressable.builder(
                key: ValueKey('sign-signature-${s.id}'),
                onTap: enabled ? () => model.signature = s : null,
                enabled: enabled,
                selected: model.signature?.id == s.id,
                semanticLabel: signatureLabel(s, i + 1),
                builder: (context, state) {
                  final chosen = model.signature?.id == s.id;
                  return PdfTabLine(
                    selected: chosen,
                    child: Container(
                      foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.smAll),
                      padding: const EdgeInsets.only(bottom: 4),
                      child: SignatureTile(
                        signature: s,
                        width: 80,
                        height: 30,
                        ink: chosen || state.focused ? DovoColors.textPrimary : DovoColors.textSecondary,
                      ),
                    ),
                  );
                },
              ),
          ],
        ],
      );

  List<Widget> _strip(bool wide) {
    final children = <Widget>[];
    if (model.selectedId != null) {
      children.add(wide
          ? DovoButton.secondary(
              key: const ValueKey('pdf-sign-delete'),
              label: 'Delete',
              icon: DovoIcons.delete,
              size: DovoButtonSize.sm,
              semanticLabel: 'Delete signature from the page',
              onPressed: enabled ? widget.onDeleteSelected : null,
            )
          : DovoIconButton.toolbar(
              key: const ValueKey('pdf-sign-delete'),
              icon: DovoIcons.delete,
              tooltip: 'Delete',
              semanticLabel: 'Delete signature from the page',
              onPressed: enabled ? widget.onDeleteSelected : null,
            ));
    }
    if (model.signature == null && model.selectedId == null) return children;
    if (children.isNotEmpty) children.add(const PdfToolDivider());
    final added = [
      for (final c in widget.colors?.colors ?? const <int>[])
        if (!signatureInkColors.contains(c)) c,
    ];
    children
      ..addAll([
        for (final c in [...signatureInkColors, ...added])
          PdfAnnotateSwatch(
            key: ValueKey('pdf-sign-ink-${c.toRadixString(16)}'),
            color: Color(c),
            label: '${signatureInkNames[c] ?? 'Custom'} ink',
            selected: model.ink == c,
            // The chosen colour again goes back to each signature as it was saved.
            onTap: enabled ? () => model.ink = model.ink == c ? null : c : null,
          ),
      ])
      ..add(PdfColorAddButton(
        key: const ValueKey('pdf-sign-ink-add'),
        initial: Color(model.ink ?? signatureInkColors.first),
        enabled: enabled,
        onPicked: (c) {
          final argb = c.toARGB32();
          widget.colors?.add(argb);
          model.ink = argb;
        },
      ));
    return children;
  }
}
