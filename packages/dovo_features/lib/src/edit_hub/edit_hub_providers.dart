// The Edit hub's providers. What the hub can reach inside dovo_features (the library, its import
// queue, the file menu's handlers) it reads here; what lives outside it (the PDF engine's
// capabilities, the document viewer, the merge and organise screens, the device pickers) the app
// overrides in lib/wiring/edit_hub_wiring.dart.

import 'package:dovo_documents/viewers.dart' show PdfDevicePick, PdfMergeItem, PdfViewerStartTool, SignatureStore;
import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart' show QuickToolDefinition, QuickToolId, quickToolOf, quickToolsProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/file_actions/file_action_providers.dart'
    show compressPdfHandlerProvider, mergeIntoPdfHandlerProvider, pdfPageToolsHandlerProvider, signPdfHandlerProvider;
import '../library/files/library_store_providers.dart' show libraryRevisionProvider, libraryStoreProvider;
import '../library/import/device_import.dart' show DevicePickKind;
import '../library/import/import_providers.dart' show importServiceProvider;
import 'edit_hub_model.dart';

/// Whether the hub offers "Edit photo". Off until the photo editor lands (S8, Still Photo Mode),
/// which flips it on together with [editHubEditPhotoHandlerProvider].
const bool editHubPhotoEditorEnabled = false;

/// Opens the photo editor on a picked photo (S8 overrides it); null hides "Edit photo".
final editHubEditPhotoHandlerProvider = Provider<Future<void> Function(BuildContext context, FileEntry photo)?>((ref) => null);

/// The tools of dovo_photo's catalog this build offers, in hub order (empty without a library):
/// those with their own screen that this build, platform and engine run ([quickToolsProvider]),
/// and the ones the hub runs itself where their handler is wired: Rotate photo (the import queue),
/// Photos to PDF (the merge) and Edit photo (S8). The Photo section lists the photo ones; PDF to
/// photos lists under Document.
final editHubPhotoToolsProvider = Provider<List<QuickToolDefinition>>((ref) {
  if (ref.watch(libraryStoreProvider) == null) return const [];
  final built = {for (final tool in ref.watch(quickToolsProvider)) tool.id: tool};
  bool runsHere(QuickToolId id) => switch (id) {
        QuickToolId.rotate => ref.watch(importServiceProvider) != null,
        QuickToolId.photosToPdf => ref.watch(mergeIntoPdfHandlerProvider) != null,
        QuickToolId.editPhoto => editHubPhotoEditorEnabled && ref.watch(editHubEditPhotoHandlerProvider) != null,
        _ => false,
      };
  return [
    for (final id in QuickToolId.values)
      if (built[id] ?? (runsHere(id) ? quickToolOf(id) : null) case final tool?) tool,
  ];
});

/// What this platform's PDF engine offers the hub; the app overrides [editHubPdfSupportProvider]
/// with it.
@immutable
final class EditHubPdfSupport {
  /// The engine's offer.
  const EditHubPdfSupport({this.tools = const {}, this.signatures});

  /// No PDF tools (the default).
  static const EditHubPdfSupport none = EditHubPdfSupport();

  /// The PDF tools the platform reports and the engine runs.
  final Set<EditHubDocumentTool> tools;

  /// The Sign tool's saved signatures, where this build and platform sign PDFs; null hides them.
  final SignatureStore? signatures;
}

/// What this platform's PDF engine offers the hub (lib/wiring/edit_hub_wiring.dart); none by
/// default.
final editHubPdfSupportProvider = Provider<EditHubPdfSupport>((ref) => EditHubPdfSupport.none);

/// The PDF tools the hub offers, in tile order (empty without a library): those the engine offers
/// ([editHubPdfSupportProvider]) whose handler the file menu uses is wired too, so the hub never
/// offers a tool that can't run.
final editHubDocumentToolsProvider = Provider<List<EditHubDocumentTool>>((ref) {
  if (ref.watch(libraryStoreProvider) == null) return const [];
  final tools = ref.watch(editHubPdfSupportProvider).tools;
  return [
    if (tools.contains(EditHubDocumentTool.merge) && ref.watch(mergeIntoPdfHandlerProvider) != null) EditHubDocumentTool.merge,
    if (tools.contains(EditHubDocumentTool.organise) && ref.watch(pdfPageToolsHandlerProvider) != null) EditHubDocumentTool.organise,
    if (tools.contains(EditHubDocumentTool.annotate)) EditHubDocumentTool.annotate,
    if (tools.contains(EditHubDocumentTool.sign) && ref.watch(signPdfHandlerProvider) != null) EditHubDocumentTool.sign,
    if (tools.contains(EditHubDocumentTool.compress) && ref.watch(compressPdfHandlerProvider) != null) EditHubDocumentTool.compress,
  ];
});

/// The Sign tool's saved signatures the hub lists (null without a library or where signing isn't
/// wired). They are stored data, not a tool: the hub's Document tab lists them under its tools
/// (owner 2026-11-25).
final editHubSignatureStoreProvider = Provider<SignatureStore?>((ref) {
  if (ref.watch(libraryStoreProvider) == null) return null;
  return ref.watch(editHubPdfSupportProvider).signatures;
});

/// The PDF tool outputs (live; empty without a library).
final editHubPdfOutputsProvider = Provider<List<FileEntry>>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return const [];
  ref.watch(libraryRevisionProvider);
  try {
    return editHubPdfOutputs(store);
  } on Object {
    return const [];
  }
});

/// The device sources of a library picker: "From Photos" and "From Files" (null hides one).
typedef EditHubDevicePicks = ({PdfDevicePick? photos, PdfDevicePick? files});

/// What the app wires into the hub's actions: the tools themselves live outside dovo_features.
/// A null action leaves its tool doing nothing once its file is picked (Merge doesn't open its
/// picker at all).
@immutable
final class EditHubActions {
  /// The app's actions.
  const EditHubActions({
    this.devicePicks,
    this.mergePdfs,
    this.photosToPdf,
    this.organisePdf,
    this.openDocument,
    this.mediaOf,
  });

  /// "From Photos" and "From Files" of a picker of [DevicePickKind]; null offers neither.
  final EditHubDevicePicks Function(BuildContext context, DevicePickKind kind)? devicePicks;

  /// Opens the merge screen on the picked PDFs (Merge PDFs).
  final Future<void> Function(BuildContext context, List<PdfMergeItem> items)? mergePdfs;

  /// Photos to PDF on library photos, a page each: one photo becomes a PDF beside it at once,
  /// several open the merge screen.
  final Future<void> Function(BuildContext context, List<PdfMergeItem> photos)? photosToPdf;

  /// Opens a PDF ([entry], its file at `path`) in the page organiser (Organise pages).
  final Future<void> Function(BuildContext context, FileEntry entry, String path)? organisePdf;

  /// Opens a PDF ([entry], its file at `path`) in its viewer, in annotate or sign mode with
  /// `startWith` (Annotate, Sign, a Recent PDF).
  final Future<void> Function(BuildContext context, FileEntry entry, String path, {PdfViewerStartTool? startWith})? openDocument;

  /// The file menu's item of a library [entry] whose file is at `path` (Compress runs the file
  /// menu's handler on it).
  final MediaItem Function(FileEntry entry, String path)? mediaOf;
}

/// The app's actions of the hub (lib/wiring/edit_hub_wiring.dart); null runs nothing.
final editHubActionsProvider = Provider<EditHubActions?>((ref) => null);
