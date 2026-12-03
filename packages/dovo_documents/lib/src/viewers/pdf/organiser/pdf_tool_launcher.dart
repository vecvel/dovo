// OWNER: HOM-28
// EXTENDED: HOM-29 (the environment carries the annotate engine; the viewer offers "Annotate" when
// it is set and the platform reports the tool.)
// EXTENDED: HOM-30 (the environment carries the saved signatures, the script fonts and the photo
// picker of the sign mode; the scope can open the viewer straight in sign mode, the file menu's
// "Sign…".)
// EXTENDED: edit-hub (the scope can also open the viewer straight in annotate mode, the Edit hub's
// "Annotate".)
//
// How screens reach the PDF page tools (HOM plan §8.5): the app root builds one
// [PdfToolsEnvironment] (documents for thumbnails and passwords, the page tools, the library result
// sink, the merge picker) and provides it above the PDF viewer with [PdfToolsScope]; the viewer's
// top bar, the document row menu and the multi-select bar open the organiser or the merge screen
// through [openPdfOrganiser] and [openPdfMerge] as full-screen routes. The app root provides the
// scope; without one the viewer shows no tool buttons.

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../../router/viewer_file.dart';
import '../pdf_color_memory.dart';
import '../../signatures/signature_create_sheet.dart' show SignatureFont, SignaturePhotoPicker;
import '../../signatures/signature_store.dart';
import 'pdf_merge_screen.dart';
import 'pdf_page_organiser.dart';
import 'pdf_tool_progress.dart';
import 'pdf_tool_save.dart';

/// One input of a merge.
@immutable
final class PdfMergeItem {
  /// A PDF or (with [isImage]) an image at [path], shown as [displayName].
  const PdfMergeItem({required this.path, required this.displayName, this.isImage = false, this.entryId, this.password});

  /// The PDF input of [file].
  factory PdfMergeItem.ofFile(ViewerFile file, {String? password}) =>
      PdfMergeItem(path: file.path, displayName: file.displayName, isImage: file.kind == FileKind.photo, entryId: file.entryId, password: password);

  /// Absolute local path (read only).
  final String path;

  /// The name shown.
  final String displayName;

  /// The input is a photo that becomes one page.
  final bool isImage;

  /// Its Dovo folder entry, when it is one (the result goes next to the first such entry).
  final EntryId? entryId;

  /// The password of an encrypted PDF, once given.
  final String? password;

  /// This item with [password].
  PdfMergeItem withPassword(String password) => PdfMergeItem(path: path, displayName: displayName, isImage: isImage, entryId: entryId, password: password);

  /// The tool input.
  PdfToolInput get input => isImage ? PdfToolInput.image(path) : PdfToolInput.pdf(path, password: password);

  @override
  bool operator ==(Object other) => other is PdfMergeItem && other.path == path && other.isImage == isImage && other.entryId == entryId;

  @override
  int get hashCode => Object.hash(path, isImage, entryId);

  // Never prints the name, the path or the password (rule 30).
  @override
  String toString() => 'PdfMergeItem(${isImage ? 'image' : 'pdf'})';
}

/// Picks more files to merge (PDFs and photos in the library); [current] are already listed.
typedef PdfMergePicker = Future<List<PdfMergeItem>> Function(BuildContext context, List<PdfMergeItem> current);

/// What the page tools need, built once by the app root.
@immutable
final class PdfToolsEnvironment {
  /// An environment.
  const PdfToolsEnvironment({
    required this.documents,
    required this.tools,
    required this.sink,
    this.pickMergeInputs,
    this.annotate,
    this.signatures,
    this.signatureFonts = const [],
    this.pickSignaturePhoto,
    this.pickSignatureFile,
    this.colors,
  });

  /// Read-only documents (thumbnails, passwords, page counts).
  final PdfDocuments documents;

  /// The colours added with "+" in the annotate and sign tool bars (kept between sessions).
  final PdfColorMemory? colors;

  /// The page tools.
  final PdfPageTools tools;

  /// Where results are saved.
  final PdfResultSink sink;

  /// "Add files" in the merge screen; null hides it.
  final PdfMergePicker? pickMergeInputs;

  /// Annotate mode and its save (HOM-29); null hides "Annotate".
  final PdfAnnotateEngine? annotate;

  /// Saved signatures (HOM-30); null (or no [annotate]) hides "Sign".
  final SignatureStore? signatures;

  /// Script fonts for typed signatures (empty: the app font in italic).
  final List<SignatureFont> signatureFonts;

  /// Picks a photo of a signature from the photo library (Import shows when it or
  /// [pickSignatureFile] is set).
  final PdfSignaturePhotoPicker? pickSignaturePhoto;

  /// Picks an image of a signature from Files (null: not offered).
  final PdfSignaturePhotoPicker? pickSignatureFile;
}

/// Picks a photo of a signature (HOM-30).
typedef PdfSignaturePhotoPicker = SignaturePhotoPicker;

/// A tool the PDF viewer opens in at once (the file menu's entries, the Edit hub's actions).
enum PdfViewerStartTool {
  /// Annotate mode (HOM-29; the Edit hub's "Annotate").
  annotate,

  /// Sign mode (HOM-30, "Sign…").
  sign,
}

/// Provides a [PdfToolsEnvironment] to the PDF viewer below it.
class PdfToolsScope extends InheritedWidget {
  /// Provides [environment] to [child].
  const PdfToolsScope({super.key, required this.environment, this.startWith, required super.child});

  /// The tools' dependencies.
  final PdfToolsEnvironment environment;

  /// The tool the viewer below opens in once its pages show (HOM-30), or null.
  final PdfViewerStartTool? startWith;

  /// The environment above [context], or null (no tool buttons).
  static PdfToolsEnvironment? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PdfToolsScope>()?.environment;

  /// The start tool above [context], or null.
  static PdfViewerStartTool? startToolOf(BuildContext context) => context.getInheritedWidgetOfExactType<PdfToolsScope>()?.startWith;

  @override
  bool updateShouldNotify(PdfToolsScope oldWidget) => !identical(environment, oldWidget.environment) || startWith != oldWidget.startWith;
}

Route<T> _toolRoute<T>(BuildContext context, String name, WidgetBuilder builder) {
  final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  return PageRouteBuilder<T>(
    opaque: true,
    settings: RouteSettings(name: name),
    transitionDuration: disable ? Duration.zero : DovoMotion.normal,
    reverseTransitionDuration: disable ? Duration.zero : DovoMotion.fast,
    pageBuilder: (context, _, __) => ColoredBox(
      color: DovoColors.background,
      child: DefaultTextStyle.merge(
        style: DovoTextStyles.body.copyWith(decoration: TextDecoration.none),
        child: Builder(builder: builder),
      ),
    ),
    transitionsBuilder: (context, animation, _, child) => FadeTransition(opacity: animation, child: child),
  );
}

/// Opens the page organiser for the PDF [file] ([password] when the caller already unlocked it).
/// Resolves to the saved result that ended it (a new file or the replaced original), or null.
Future<PdfSavedFile?> openPdfOrganiser(BuildContext context, PdfToolsEnvironment environment, ViewerFile file, {String? password}) =>
    Navigator.of(context, rootNavigator: true).push<PdfSavedFile>(_toolRoute(
      context,
      'pdf-organiser',
      (routeContext) => PdfPageOrganiser(
        file: file,
        environment: environment,
        password: password,
        onClose: (saved) => Navigator.of(routeContext).pop(saved),
        onMergeWith: environment.pickMergeInputs == null
            ? null
            : (pw) => openPdfMerge(routeContext, environment, [PdfMergeItem.ofFile(file, password: pw)], pickFirst: true),
      ),
    ));

/// Opens the merge screen with [items] in order; with [pickFirst] the picker opens at once (Merge
/// with…). Resolves to the merged file, or null.
Future<PdfSavedFile?> openPdfMerge(BuildContext context, PdfToolsEnvironment environment, List<PdfMergeItem> items, {bool pickFirst = false}) =>
    Navigator.of(context, rootNavigator: true).push<PdfSavedFile>(_toolRoute(
      context,
      'pdf-merge',
      (routeContext) => PdfMergeScreen(
        items: items,
        environment: environment,
        pickFirst: pickFirst,
        onClose: (saved) => Navigator.of(routeContext).pop(saved),
      ),
    ));

/// Makes one PDF of [photos] (a page each, in order) with the merge tool and saves it beside the
/// first Dovo photo: one photo gives `Beach.pdf`, several `Beach (merged).pdf`. Resolves to the
/// saved file, or null when cancelled or when it failed (said in a toast).
Future<PdfSavedFile?> makePdfFromPhotos(BuildContext context, PdfToolsEnvironment environment, List<PdfMergeItem> photos) async {
  if (photos.isEmpty) return null;
  final name = photos.length == 1 ? photoPdfName(photos.first.displayName) : mergedPdfName(photos.first.displayName);
  try {
    final dir = await environment.sink.stagingDirectory();
    final out = stagingPathFor(dir, name);
    if (!context.mounted) return null;
    final result = await runPdfTool(context, environment.tools.merge([for (final p in photos) p.input], outPath: out), title: 'Making PDF');
    if (result == null) return null;
    final beside = photos.map((p) => p.entryId).whereType<EntryId>().firstOrNull;
    return (await environment.sink.saveNew([out], [name], besideEntry: beside)).single;
  } on PdfException catch (e) {
    if (context.mounted) DovoToast.show(context, pdfToolErrorMessage(e), kind: DovoToastKind.error, icon: DovoIcons.error);
  } on Object {
    if (context.mounted) DovoToast.show(context, 'The PDF couldn’t be made. Try again.', kind: DovoToastKind.error, icon: DovoIcons.error);
  }
  return null;
}
