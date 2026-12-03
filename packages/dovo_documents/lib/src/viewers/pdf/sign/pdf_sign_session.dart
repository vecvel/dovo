// OWNER: HOM-30
//
// Ties a sign session's model to the native viewer (HOM plan §8.5): puts the viewer into the
// annotate mode's `place` input, pushes the placed signatures (image stamps) and the selected one to
// the preview whenever they change, in order and without overlapping calls, and turns the viewer's
// events into edits: a tap on a placed signature selects it; a tap elsewhere on a page places the
// chosen signature there (several pages, several places) or, with none chosen yet, asks for one; a
// finished drag or resize of the selected signature replaces it. The model stays the truth: the
// viewer only shows it. Nothing here logs a path (rule 30).

import 'package:dovo_documents/pdf.dart';

import '../pdf_markup_session.dart';
import 'pdf_sign_model.dart';

/// One sign session on one viewer.
final class PdfSignSession extends PdfMarkupSession<PdfSignModel> {
  /// A session of [model] on viewer [viewId] of a document with [pageSizes].
  PdfSignSession({
    required super.engine,
    required super.viewId,
    required super.model,
    required this.pageSizes,
    this.onNeedSignature,
    super.onError,
  });

  /// The viewer's place input (the ink fields are unused).
  static const PdfAnnotateMode mode = PdfAnnotateMode(input: PdfAnnotateInput.place, inkColorArgb: 0xFF111111, inkWidth: 1);

  /// The document's pages.
  final List<PdfPageSize> pageSizes;

  /// A page was tapped before a signature was chosen.
  final void Function()? onNeedSignature;

  @override
  PdfAnnotateMode get viewerMode => mode;

  @override
  void handle(PdfAnnotateEvent event) {
    if (stopped) return;
    switch (event) {
      case PdfAnnotateTapEvent(:final pageIndex, :final point, :final itemId):
        if (itemId != null && model.stampOf(itemId) != null) {
          model.select(itemId);
          return;
        }
        if (model.signature == null) {
          onNeedSignature?.call();
          return;
        }
        if (pageIndex < 0 || pageIndex >= pageSizes.length) return;
        model.place(pageIndex, point, pageSizes[pageIndex]);
      case PdfStampMovedEvent(:final itemId, :final rect):
        model.move(itemId, rect);
      case PdfInkStrokeEvent():
        break;
    }
  }
}
