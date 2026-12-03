// OWNER: HOM-29
// EXTENDED: HOM-30 (a stamp move, the sign mode's event, never reaches an annotate session.)
//
// Ties an annotate session's model to the native viewer (HOM plan §8.5): pushes the tool's mode and
// the model's items (and the selected one) to the viewer's preview whenever they change, in order
// and without overlapping calls; turns the viewer's events into edits (an ink stroke becomes an ink
// annotation in the pen's colour and width; a tap selects, places or edits a text box, or erases,
// by tool); and marks the text selection (one markup annotation per page, one undo step). The
// model stays the truth: the viewer only shows it. Nothing here logs annotation text (rule 30).

import 'dart:ui' show Offset;

import 'package:dovo_documents/pdf.dart';

import '../pdf_markup_session.dart';
import 'pdf_annotate_model.dart';

/// Asks for a text box's text ([initial] when editing); null when cancelled.
typedef PdfAnnotateTextPrompt = Future<String?> Function(String? initial);

/// One annotate session on one viewer.
final class PdfAnnotateSession extends PdfMarkupSession<PdfAnnotateModel> {
  /// A session of [model] on viewer [viewId] of a document with [pageSizes].
  PdfAnnotateSession({
    required super.engine,
    required super.viewId,
    required super.model,
    required this.pageSizes,
    required this.askText,
    super.onError,
  });

  /// The document's pages (text boxes are fitted to their page).
  final List<PdfPageSize> pageSizes;

  /// Asks for text.
  final PdfAnnotateTextPrompt askText;

  /// Text boxes are at most this wide (points).
  static const double textBoxWidth = 200;

  bool _prompting = false;

  @override
  PdfAnnotateMode get viewerMode => model.mode;

  @override
  Future<void> handle(PdfAnnotateEvent event) async {
    if (stopped) return;
    switch (event) {
      case PdfInkStrokeEvent(:final pageIndex, :final points):
        if (model.tool != PdfAnnotateTool.pen || points.isEmpty) return;
        model.add(PdfAnnotation.ink(pageIndex, [points], colorArgb: model.penColor, lineWidth: model.penWidth));
      case PdfAnnotateTapEvent(:final pageIndex, :final point, :final itemId):
        switch (model.tool) {
          case PdfAnnotateTool.select:
            model.select(itemId);
          case PdfAnnotateTool.eraser:
            if (itemId != null) model.remove(itemId);
          case PdfAnnotateTool.text:
            final existing = itemId == null ? null : model.annotationOf(itemId);
            if (existing != null && existing.kind == PdfAnnotationKind.freeText) {
              model.select(itemId);
              await editText(itemId!);
            } else {
              await addText(pageIndex, point);
            }
          case PdfAnnotateTool.pen:
            break;
        }
      case PdfStampMovedEvent():
        break;
    }
  }

  /// Asks for text and places a text box with its top-left corner at [point] on [pageIndex].
  Future<void> addText(int pageIndex, Offset point) async {
    if (_prompting) return;
    _prompting = true;
    try {
      final text = (await askText(null))?.trim();
      if (text == null || text.isEmpty || stopped) return;
      final pageWidth = pageIndex < pageSizes.length ? pageSizes[pageIndex].width : point.dx + textBoxWidth;
      final width = (pageWidth - point.dx - 8).clamp(40.0, textBoxWidth);
      final id = model.add(PdfAnnotation.freeText(pageIndex, point, text, colorArgb: model.textColor, width: width));
      model.select(id);
    } finally {
      _prompting = false;
    }
  }

  /// Edits the text of text box [id] (one undo step); an emptied box is removed.
  Future<void> editText(String id) async {
    final current = model.annotationOf(id);
    if (current == null || current.kind != PdfAnnotationKind.freeText || _prompting) return;
    _prompting = true;
    try {
      final text = (await askText(current.text))?.trim();
      if (text == null || stopped || text == current.text) return;
      if (text.isEmpty) {
        model.remove(id);
      } else {
        model.replace(id, current.withText(text));
      }
    } finally {
      _prompting = false;
    }
  }

  /// Marks the viewer's text selection with [kind] in the markup colour: one annotation per page,
  /// one undo step. Returns how many pages were marked (0 without a selection).
  Future<int> markup(PdfAnnotationKind kind) async {
    final lines = await engine.selectionLines(viewId);
    final marks = [
      for (final l in lines)
        if (l.rects.isNotEmpty) PdfAnnotation.markup(kind, l.pageIndex, l.rects, colorArgb: model.markupColor),
    ];
    model.addAll(marks);
    return marks.length;
  }
}
