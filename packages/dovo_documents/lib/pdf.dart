// OWNER: INT-101
//
// Public barrel of the pdf folder, the PDF plugin (ARCH v1.2 §4.3, §8): document handle, viewer,
// text and page tools over the Pigeon surface of HOM-24 (lib/src/pdf/pigeon/ stays private).
// Rule 27: sources are opened read-only; tools write only new files.

library;

export 'src/pdf/pdf_annotate.dart';
export 'src/pdf/pdf_compress.dart';
export 'src/pdf/pdf_document.dart';
export 'src/pdf/pdf_text.dart';
// HOM-29A: the texture view's annotate geometry (the registry and the rules stay internal).
export 'src/pdf/pdf_texture_annotate.dart' show PdfPageSpace;
export 'src/pdf/pdf_tools.dart';
export 'src/pdf/pdf_view.dart';
