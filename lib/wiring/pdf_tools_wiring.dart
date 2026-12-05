// OWNER: HOM-28
// EXTENDED: HOM-29 (the engine carries the PDF plugin's annotate engine; the PDF viewer's "Annotate"
// appears where the platform reports the annotate tool: PDFKit on iOS and macOS; Android once
// HOM-29A lands; never on Windows and Linux. Annotations are saved as "<name> (annotated).pdf"
// through the same result sink.)
// EXTENDED: PDF to photos (a photo tool, ENGINE_TODO §3D): the documents draw its pages
// ([quickPdfPagesProvider]) and a PDF's file menu gets "Save pages as photos"
// ([pdfToPhotosHandlerProvider]) where the tool is offered.
// EXTENDED: HOM-30 (sign: where the platform reports the sign tool, the PDF viewer's "Sign" and a
// PDF's file menu "Sign…" ([signPdfHandlerProvider], which opens the viewer in sign mode) appear;
// saved signatures live app-private in `<app support>/signatures` ([signatureStoreProvider],
// excluded from backups, never in the Dovo folders); typed signatures use OFL script fonts of the
// content-font catalog, downloaded on demand ([pdfSignatureFontsProvider]); a photo of a signature
// comes through the system photo picker or Files ([signaturePhotoPicker], its staged copy deleted at once). Signed copies are saved
// as "<name> (signed).pdf" through the same result sink.)
//
// S4 wiring of the PDF page tools (BUILD_PLAN v1.2 §1A slice S4; HOM plan §8.5), composed at the
// app root. On a platform whose PDF plugin reports the tools (PDFKit on iOS and macOS, HOM-28;
// PdfBox-Android once HOM-28A lands; nothing on Windows and Linux until 1.3.0):
//
// * the PDF viewer's top bar gets "Organise pages" and its menu "Merge with…" ([PdfToolsScope]
//   around the viewer, see `openDocumentViewer`);
// * a PDF's file menu gets "Organise pages" and "Merge with…" ([pdfPageToolsHandlerProvider]);
// * the multi-select bar's "Merge into PDF" for PDFs and photos ([mergeIntoPdfHandlerProvider]).
//
// Results are imported as new files through the one import path (next to the original, or in
// Library root for linked files); Replace only rewrites a Dovo folder file, through the
// library's writer. Nothing here logs a name or a path (ARCH v1.2 rule 30).

// The Files & Media Home surfaces are reached through their own entry files under lib/src/
// (INT-101 keeps the features barrel unchanged), as the S2 and S3 wiring do.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_documents/viewers.dart';
import 'package:dovo_features/files_home.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_library/native.dart'
    show LibraryNativeErrorCode, LibraryNativeException, NativeBackupFlags, NativePickers, PhotoPickFilter, PickedItem;
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_photo/tools.dart'
    show QuickPdfDocument, QuickPdfPages, QuickToolInput, openQuickTool, pdfToPhotosTool, quickPdfPagesProvider, quickToolsProvider, savedSignatureAdderProvider;
import 'package:dovo_photo/viewer.dart' show PhotoViewerEntry;
import 'package:dovo_render/image.dart' show ImageEngineException, ImageErrorCode;
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoToast, DovoToastKind;
import 'package:dovo_video/editor.dart' show contentFontReadyIdsProvider, contentFontStoreProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';

import 'device_pick_wiring.dart' show devicePickSources;
import 'documents_wiring.dart' show ProviderRead, openDocumentViewer, viewerFileOfEntry, viewerFileOfLinked;

/// The library offers at most this many PDFs and photos in the merge picker (newest first).
const int pdfMergeCandidateLimit = 2000;

/// The PDF plugin's documents and page tools of this platform.
@immutable
final class PdfToolsEngine {
  /// An engine of [documents], [tools] and [annotate].
  const PdfToolsEngine({required this.documents, required this.tools, this.annotate});

  /// Read-only documents (thumbnails, passwords).
  final PdfDocuments documents;

  /// The page tools.
  final PdfPageTools tools;

  /// Annotate mode and its save (HOM-29); the viewer shows it only where the tool is reported.
  final PdfAnnotateEngine? annotate;
}

/// The engine of this platform, or null (no PDF tools); the app root overrides it.
final pdfToolsEngineProvider = Provider<PdfToolsEngine?>((ref) => null);

/// The tools that landed on this platform (asked once; empty on failure).
final pdfToolsSupportedProvider = FutureProvider<Set<PdfTool>>((ref) async {
  final engine = ref.watch(pdfToolsEngineProvider);
  if (engine == null) return const {};
  try {
    return await engine.tools.supported();
  } on Object {
    return const {};
  }
});

/// The app-private saved signatures (HOM-30), or null where signing isn't wired.
final signatureStoreProvider = Provider<SignatureStore?>((ref) => null);

/// The colours added with "+" in the annotate and sign tool bars; the app root keeps them in the
/// app support folder.
final pdfColorMemoryProvider = Provider<PdfColorMemory?>((ref) => null);

/// The photo picker of "New signature › Import" (null with [signatureFilePickerProvider] null
/// hides Import); the app root overrides it.
final signaturePhotoPickerProvider = Provider<SignaturePhotoPicker?>((ref) => null);

/// The file picker of "New signature › Import" ("Browse Files"); the app root overrides it.
final signatureFilePickerProvider = Provider<SignaturePhotoPicker?>((ref) => null);

/// Typed signatures: script fonts under the SIL Open Font Licence from the content-font catalog
/// (dovo_render, `fonts/*/OFL.txt`). They download on demand like the editor's fonts
/// ([pdfSignatureFontsProvider]).
const List<SignatureFont> pdfSignatureFonts = [
  SignatureFont('Caveat', 'Caveat', package: 'dovo_render', weight: FontWeight.w500),
  SignatureFont('Pacifico', 'Pacifico', package: 'dovo_render'),
  SignatureFont('Playfair italic', 'Playfair Display', package: 'dovo_render', italic: true),
];

/// The catalog id of each family of [pdfSignatureFonts].
const Map<String, String> pdfSignatureFontIds = {'Caveat': 'caveat', 'Pacifico': 'pacifico', 'Playfair Display': 'playfair'};

/// The [pdfSignatureFonts] that are on this device; asks the content-font store for the others, so
/// they are offered once downloaded. With none ready (offline on first use, or no store) the sign
/// sheet offers its italic default font.
final pdfSignatureFontsProvider = Provider<List<SignatureFont>>((ref) {
  final store = ref.watch(contentFontStoreProvider);
  if (store == null) return const [];
  final ready = ref.watch(contentFontReadyIdsProvider);
  final missing = [
    for (final f in pdfSignatureFonts)
      if (!ready.contains(pdfSignatureFontIds[f.family])) pdfSignatureFontIds[f.family]!,
  ];
  if (missing.isNotEmpty) {
    scheduleMicrotask(() {
      for (final id in missing) {
        unawaited(store.ensureReady(id));
      }
    });
  }
  return [
    for (final f in pdfSignatureFonts)
      if (ready.contains(pdfSignatureFontIds[f.family])) f,
  ];
});

/// The page tools' environment: needs the engine, the library and its import queue.
final pdfToolsEnvironmentProvider = Provider<PdfToolsEnvironment?>((ref) {
  final engine = ref.watch(pdfToolsEngineProvider);
  final store = ref.watch(libraryStoreProvider);
  final imports = ref.watch(importServiceProvider);
  final actions = ref.watch(libraryFileActionsProvider);
  final staging = ref.watch(importStagingDirectoryProvider);
  if (engine == null || store == null || imports == null || actions == null || staging == null) return null;
  return PdfToolsEnvironment(
    documents: engine.documents,
    tools: engine.tools,
    sink: LibraryPdfResultSink(imports: imports, actions: actions, staging: pdfToolsStagingIn(staging)),
    pickMergeInputs: (context, current) {
      final device = devicePickSources(ProviderScope.containerOf(context, listen: false).read, DevicePickKind.photosAndPdfs);
      return showPdfMergePicker(
        context,
        candidates: pdfMergeCandidates(store),
        current: current,
        pickFromPhotos: device.photos,
        pickFromFiles: device.files,
      );
    },
    annotate: engine.annotate,
    signatures: ref.watch(signatureStoreProvider),
    signatureFonts: ref.watch(pdfSignatureFontsProvider),
    pickSignaturePhoto: ref.watch(signaturePhotoPickerProvider),
    pickSignatureFile: ref.watch(signatureFilePickerProvider),
    colors: ref.watch(pdfColorMemoryProvider),
  );
});

/// Picks one photo of a signature with the system photo picker (or the file picker where there is
/// no photo picker, macOS; always with [fromFiles]), copied into an app-owned folder under
/// [staging], read, and deleted again at once; null when cancelled. Nothing is logged (rule 30).
SignaturePhotoPicker signaturePhotoPicker(String staging, {NativePickers? pickers, bool fromFiles = false}) => (context) async {
      final dir = Directory('$staging${Platform.pathSeparator}signature_photo');
      await dir.create(recursive: true);
      final p = pickers ?? NativePickers();
      Future<List<PickedItem>> files() =>
          p.pickDocuments(allowMultiple: false, utis: const ['public.image'], mimeTypes: const ['image/*'], stagingDirectory: dir.path);
      try {
        List<PickedItem> picked;
        try {
          picked = fromFiles ? await files() : await p.pickPhotos(stagingDirectory: dir.path, limit: 1, filter: PhotoPickFilter.photos);
        } on LibraryNativeException catch (e) {
          if (e.code == LibraryNativeErrorCode.cancelled) return null;
          if (fromFiles || e.code != LibraryNativeErrorCode.notSupportedOnDevice) rethrow;
          picked = await files();
        }
        final path = picked.isEmpty ? null : picked.first.path;
        if (path == null) return null;
        return Uint8List.fromList(await File(path).readAsBytes());
      } finally {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // Already gone.
        }
      }
    };

/// The tools' staging folder: app-owned, under the import staging folder (never backed up).
String pdfToolsStagingIn(String importStaging) => '$importStaging/pdf_tools';

/// The library's PDFs and photos for the merge picker, newest first.
List<PdfMergeItem> pdfMergeCandidates(LibraryStore store) {
  final entries = store.reader.allEntries().where((e) => e.kind == FileKind.photo || e.docKind == DocumentKind.pdf).toList()
    ..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
  return [
    for (final e in entries.take(pdfMergeCandidateLimit))
      PdfMergeItem(
        path: store.paths.entryFile(e.id, e.displayName),
        displayName: e.displayName,
        isImage: e.kind == FileKind.photo,
        entryId: e.id,
      ),
  ];
}

/// The merge input of a selected or menu [item] (a library file at its place in the library, a
/// linked file at its own path), or null when it has no readable file.
PdfMergeItem? pdfMergeItemOf(MediaItem item, LibraryStore? store) {
  final target = FileActionTarget.of(item);
  final entry = target.entryId == null || store == null ? null : store.reader.entry(target.entryId!);
  final path = entry != null ? store!.paths.entryFile(entry.id, entry.displayName) : target.localPath;
  if (path == null) return null;
  return PdfMergeItem(path: path, displayName: entry?.displayName ?? item.name, isImage: item is PhotoMediaItem, entryId: entry?.id);
}

/// The viewer file of a PDF [item] from a file menu (a Dovo folder entry or a linked file).
ViewerFile? pdfViewerFileOf(MediaItem item, LibraryStore? store) {
  final id = EntryId.tryParse(item.id.value);
  final entry = id == null || store == null ? null : store.reader.entry(id);
  if (entry != null && !entry.isTrashed) return viewerFileOfEntry(entry, store!.paths.entryFile(entry.id, entry.displayName));
  if (item is DocumentItem) return viewerFileOfLinked(item);
  return null;
}

/// Runs a PDF's "Organise pages" or "Merge with…" from its file menu.
Future<void> runPdfFileTool(BuildContext context, ProviderRead read, FileAction action, MediaItem item) async {
  final environment = read(pdfToolsEnvironmentProvider);
  final store = read(libraryStoreProvider);
  if (environment == null) return;
  switch (action) {
    case FileAction.organisePages:
      final file = pdfViewerFileOf(item, store);
      if (file != null) await openPdfOrganiser(context, environment, file);
    case FileAction.mergeWith:
      final first = pdfMergeItemOf(item, store);
      if (first != null) await openPdfMerge(context, environment, [first], pickFirst: true);
    default:
      return;
  }
}

/// Merges the multi-select bar's PDFs and photos (in selection order) on the merge screen.
Future<void> runMergeIntoPdf(BuildContext context, ProviderRead read, List<MediaItem> items) async {
  final environment = read(pdfToolsEnvironmentProvider);
  if (environment == null) return;
  final store = read(libraryStoreProvider);
  final inputs = [
    for (final i in items)
      if (pdfMergeItemOf(i, store) case final m?) m,
  ];
  if (inputs.isEmpty) return;
  await openPdfMerge(context, environment, inputs);
}

/// Runs a PDF's "Sign…" from its file menu: the viewer opens in sign mode (HOM-30).
Future<void> runPdfSign(BuildContext context, ProviderRead read, MediaItem item) async {
  final file = pdfViewerFileOf(item, read(libraryStoreProvider));
  if (file == null || !context.mounted) return;
  await openDocumentViewer(context, read, file, startWith: PdfViewerStartTool.sign);
}

/// Opens PDF to photos on [item], a Dovo PDF (its photos saved beside it) or a linked one.
Future<void> runPdfToPhotos(BuildContext context, ProviderRead read, MediaItem item) async {
  final store = read(libraryStoreProvider);
  final id = EntryId.tryParse(item.id.value);
  final entry = id == null || store == null ? null : store.reader.entry(id);
  final QuickToolInput? input;
  if (entry != null && !entry.isTrashed) {
    input = QuickToolInput.ofEntry(entry, store!.paths.entryFile(entry.id, entry.displayName));
  } else {
    final path = FileActionTarget.of(item).localPath;
    input = path == null ? null : QuickToolInput(path: path, name: item.name);
  }
  if (input == null || !context.mounted) return;
  await openQuickTool(context, pdfToPhotosTool, [input]);
}

/// Wraps a document viewer with the page tools' scope when they are wired here (the PDF viewer
/// then shows "Organise pages" and "Merge with…"); [startWith] opens it in a tool at once (the file
/// menu's "Sign…", HOM-30).
Widget withPdfTools(ProviderRead read, Widget viewer, {PdfViewerStartTool? startWith}) {
  final environment = read(pdfToolsEnvironmentProvider);
  if (environment == null) return viewer;
  return PdfToolsScope(environment: environment, startWith: startWith, child: viewer);
}

/// PDF to photos' pages drawn by [documents]; its failures read as the image tools' reasons.
final class PdfPagesOfDocuments implements QuickPdfPages {
  /// Pages of [documents].
  const PdfPagesOfDocuments(this.documents);

  /// The platform's documents.
  final PdfDocuments documents;

  @override
  Future<QuickPdfDocument> open(String path) => _guard(() async {
        final info = await documents.open(path);
        return QuickPdfDocument(
          handle: info.handle,
          pageSizes: [for (final s in info.pageSizes) (s.displayWidth, s.displayHeight)],
          locked: info.locked,
        );
      });

  @override
  Future<Uint8List> render(int handle, int page, {required int maxWidth, required int maxHeight}) =>
      _guard(() async => (await documents.thumbnail(handle, page, maxWidth: maxWidth, maxHeight: maxHeight)).png);

  @override
  Future<void> close(int handle) => _guard(() => documents.close(handle));

  static Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on PdfException catch (e) {
      throw ImageEngineException(
        switch (e.code) {
          PdfErrorCode.damaged || PdfErrorCode.notFound => ImageErrorCode.invalid,
          PdfErrorCode.passwordRequired || PdfErrorCode.unsupported || PdfErrorCode.notSupportedOnDevice => ImageErrorCode.unsupported,
          PdfErrorCode.ioError || PdfErrorCode.noSpace => ImageErrorCode.io,
          PdfErrorCode.cancelled => ImageErrorCode.cancelled,
          PdfErrorCode.invalidArgument => ImageErrorCode.tooLarge,
          PdfErrorCode.internal => ImageErrorCode.platform,
        },
        'pdf ${e.code.name}',
      );
    }
  }
}

/// The S4 overrides of the app root: the engine of [platform] (iOS, macOS and Android have
/// the PDF plugin; [engine] is a test seam) and the handlers, each present only once its tools are
/// reported. With [support] (the app support folder) the saved signatures live in
/// `<support>/signatures` ([signatures] is a test seam).
List<Override> pdfToolsOverrides({required TargetPlatform platform, PdfToolsEngine? engine, String? support, SignatureStore? signatures}) {
  final native = platform == TargetPlatform.iOS || platform == TargetPlatform.macOS || platform == TargetPlatform.android;
  final apple = platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;
  final store = signatures ??
      (native && support != null
          ? FileSignatureStore.inAppSupport(
              support,
              // iCloud and device backups skip the folder (Android: HOM-30A's backup rules).
              excludeFromBackup: apple ? (path) => NativeBackupFlags().setExcludedFromBackup(path, excluded: true) : null,
            )
          : null);
  final chosen = engine ??
      (native ? PdfToolsEngine(documents: PlatformPdfDocuments(), tools: PlatformPdfPageTools(), annotate: PlatformPdfAnnotateEngine()) : null);
  return [
    if (chosen != null) pdfToolsEngineProvider.overrideWithValue(chosen),
    if (store != null) signatureStoreProvider.overrideWithValue(store),
    if (native && support != null) pdfColorMemoryProvider.overrideWithValue(PdfColorMemory(file: File('$support/pdf_colors.json'))),
    // PDF to photos draws pages with the same documents the viewer shows.
    if (chosen != null) quickPdfPagesProvider.overrideWithValue(PdfPagesOfDocuments(chosen.documents)),
    // Remove background's signature mode adds to the same Saved signatures the sign tool places.
    savedSignatureAdderProvider.overrideWith((ref) {
      final tools = ref.watch(pdfToolsSupportedProvider).value ?? const {};
      final saved = tools.contains(PdfTool.sign) ? ref.watch(signatureStoreProvider) : null;
      return saved == null ? null : (png) => saved.add(png, kind: SignatureKind.imported).then((_) {});
    }),
    // Settings › Storage lists the saved signatures where the sign tool is available.
    storageSignatureStoreProvider.overrideWith((ref) {
      final tools = ref.watch(pdfToolsSupportedProvider).value ?? const {};
      return tools.contains(PdfTool.sign) ? ref.watch(signatureStoreProvider) : null;
    }),
    signaturePhotoPickerProvider.overrideWith((ref) {
      final staging = ref.watch(importStagingDirectoryProvider);
      return native && staging != null ? signaturePhotoPicker(pdfToolsStagingIn(staging)) : null;
    }),
    signatureFilePickerProvider.overrideWith((ref) {
      final staging = ref.watch(importStagingDirectoryProvider);
      return native && staging != null ? signaturePhotoPicker(pdfToolsStagingIn(staging), fromFiles: true) : null;
    }),
    pdfPageToolsHandlerProvider.overrideWith((ref) {
      final tools = ref.watch(pdfToolsSupportedProvider).value ?? const {};
      if (ref.watch(pdfToolsEnvironmentProvider) == null || !canOrganise(tools) || !tools.contains(PdfTool.merge)) return null;
      return (context, action, item) => runPdfFileTool(context, ProviderScope.containerOf(context, listen: false).read, action, item);
    }),
    signPdfHandlerProvider.overrideWith((ref) {
      final tools = ref.watch(pdfToolsSupportedProvider).value ?? const {};
      final environment = ref.watch(pdfToolsEnvironmentProvider);
      if (environment == null || environment.annotate == null || environment.signatures == null || !tools.contains(PdfTool.sign)) return null;
      return (context, item) => runPdfSign(context, ProviderScope.containerOf(context, listen: false).read, item);
    }),
    // A PDF's file menu "Save pages as photos" opens PDF to photos where the photo tool is offered.
    pdfToPhotosHandlerProvider.overrideWith((ref) {
      if (!ref.watch(quickToolsProvider).contains(pdfToPhotosTool)) return null;
      return (context, item) => runPdfToPhotos(context, ProviderScope.containerOf(context, listen: false).read, item);
    }),
    mergeIntoPdfHandlerProvider.overrideWith((ref) {
      final tools = ref.watch(pdfToolsSupportedProvider).value ?? const {};
      if (ref.watch(pdfToolsEnvironmentProvider) == null || !tools.contains(PdfTool.merge)) return null;
      return (context, items) => runMergeIntoPdf(context, ProviderScope.containerOf(context, listen: false).read, items);
    }),
  ];
}

/// The photo viewer's Make PDF where the PDF tools can merge: turns the Dovo photo [entry] into a
/// one-page PDF beside it (the merge tool with one image), then says where it went with an Open
/// action, since nothing on the photo's screen shows the new file.
Future<void> Function(BuildContext context, PhotoViewerEntry entry)? photoMakePdfHandler(Ref ref) {
  final environment = ref.watch(pdfToolsEnvironmentProvider);
  final merges = ref.watch(pdfToolsSupportedProvider).value?.contains(PdfTool.merge) ?? false;
  final store = ref.watch(libraryStoreProvider);
  if (environment == null || !merges || store == null) return null;
  return (context, entry) async {
    final id = entry.entryId;
    final file = id == null ? null : store.reader.entry(id);
    if (file == null) return;
    final photo = PdfMergeItem(path: store.paths.entryFile(file.id, file.displayName), displayName: file.displayName, isImage: true, entryId: file.id);
    final saved = await makePdfFromPhotos(context, environment, [photo]);
    if (saved == null || !context.mounted) return;
    final savedEntry = saved.entryId == null ? null : store.reader.entry(saved.entryId!);
    final read = ProviderScope.containerOf(context, listen: false).read;
    DovoToast.show(
      context,
      'Saved as ${saved.displayName}',
      kind: DovoToastKind.success,
      actionLabel: savedEntry == null ? null : 'Open',
      onAction: savedEntry == null
          ? null
          : () => unawaited(openDocumentViewer(
              context, read, viewerFileOfEntry(savedEntry, store.paths.entryFile(savedEntry.id, savedEntry.displayName)))),
    );
  };
}
