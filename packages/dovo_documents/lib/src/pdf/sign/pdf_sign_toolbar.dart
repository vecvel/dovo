// OWNER: HOM-30
//
// The sign toolbar under the PDF pages (HOM plan §8.5; Cinema B, DESIGN_SYSTEM §7–§8; owner
// 2026-11-26, option T4): a floating palette with round New and Saved signatures buttons and the
// saved signatures as ink on the palette, no paper (the chosen one white over a red line, the others
// grey), scrolling sideways when they don't fit; under it, the ink colours (the selected signature
// and every one placed after take the chosen colour; none chosen keeps each as it was saved) and
// centred, one line saying what a tap does next, with Delete for a selected signature. Every
// control is at least 44 pt and labelled for screen readers, without hover or press tints and
// without accent outlines. Nothing here logs a path (rule 30).

import '../pdf_tool_palette.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import '../../signatures/signature_list.dart';
import '../../signatures/signature_store.dart';
import '../../signatures/signature_image.dart' show signatureInkColors, signatureInkNames;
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
class PdfSignToolbar extends StatelessWidget {
  /// The toolbar of [model] over [store].
  const PdfSignToolbar({
    super.key,
    required this.model,
    required this.store,
    required this.onNew,
    required this.onManage,
    required this.onDeleteSelected,
    this.enabled = true,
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

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: pdfPageGround,
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, c) {
            final wide = c.maxWidth >= pdfAnnotateWideToolbar;
            final gutter = DovoSpacing.pageGutter(c.maxWidth);
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: gutter),
                    child: SignatureListBuilder(
                      store: store,
                      builder: (context, list) => _palette(list ?? const []),
                    ),
                  ),
                  const SizedBox(height: DovoSpacing.xxs),
                  PdfToolbarRow(
                    gutter: gutter,
                    children: [
                      if (model.signature != null || model.selectedId != null)
                        for (final c in signatureInkColors)
                          PdfAnnotateSwatch(
                            key: ValueKey('pdf-sign-ink-${c.toRadixString(16)}'),
                            color: Color(c),
                            label: '${signatureInkNames[c]} ink',
                            selected: model.ink == c,
                            // The chosen colour again goes back to each signature as it was saved.
                            onTap: enabled ? () => model.ink = model.ink == c ? null : c : null,
                          ),
                      if (model.selectedId != null)
                        wide
                            ? DovoButton.secondary(
                                key: const ValueKey('pdf-sign-delete'),
                                label: 'Delete',
                                icon: DovoIcons.delete,
                                size: DovoButtonSize.sm,
                                semanticLabel: 'Delete signature from the page',
                                onPressed: enabled ? onDeleteSelected : null,
                              )
                            : DovoIconButton.toolbar(
                                key: const ValueKey('pdf-sign-delete'),
                                icon: DovoIcons.delete,
                                tooltip: 'Delete',
                                semanticLabel: 'Delete signature from the page',
                                onPressed: enabled ? onDeleteSelected : null,
                              ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
                        child: Align(
                          widthFactor: 1,
                          child: Text(
                            pdfSignHint(model),
                            key: const ValueKey('pdf-sign-hint'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: DovoTextStyles.footnote.copyWith(color: DovoColors.textSecondary),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// "New", "Saved signatures" (when there are any), then every saved signature, the chosen one
  /// checked; "New" always in reach at the start.
  Widget _palette(List<SavedSignature> signatures) => PdfToolPalette(
        key: const ValueKey('pdf-sign-strip'),
        children: [
          PdfPaletteButton(
            key: const ValueKey('sign-new-signature'),
            icon: DovoIcons.add,
            label: 'New signature',
            onTap: enabled ? onNew : null,
          ),
          if (signatures.isNotEmpty) ...[
            PdfPaletteButton(
              key: const ValueKey('sign-manage-signatures'),
              icon: DovoIcons.sign,
              label: 'Saved signatures',
              onTap: enabled ? onManage : null,
            ),
            const PdfPaletteDivider(),
            for (final (i, s) in signatures.indexed)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                child: DovoPressable.builder(
                  key: ValueKey('sign-signature-${s.id}'),
                  onTap: enabled ? () => model.signature = s : null,
                  enabled: enabled,
                  selected: model.signature?.id == s.id,
                  semanticLabel: signatureLabel(s, i + 1),
                  builder: (context, state) {
                    final chosen = model.signature?.id == s.id;
                    return Container(
                      constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget, minWidth: DovoSpacing.minTapTarget),
                      alignment: Alignment.center,
                      foregroundDecoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.smAll),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SignatureTile(
                            signature: s,
                            width: 88,
                            height: 34,
                            ink: chosen || state.focused ? DovoColors.textPrimary : DovoColors.textSecondary,
                          ),
                          const SizedBox(height: 2),
                          // The chosen one: the tabs' red line under it.
                          AnimatedContainer(
                            duration: DovoMotion.fast,
                            curve: DovoMotion.curve,
                            width: 28,
                            height: 2,
                            decoration: BoxDecoration(
                              color: chosen ? DovoColors.primary : const Color(0x00FFFFFF),
                              borderRadius: BorderRadius.circular(1),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ],
      );
}
