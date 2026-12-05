// What the Edit hub's quick actions run. Every one runs a tool that already exists elsewhere in
// the app:
//
// * Photo: the photo tools of dovo_photo's catalog open their own screen (Convert photo and the
//   rest, quick_tool_screen.dart); "Rotate photo" (a turned copy, photo_rotation.dart) and "Photos
//   to PDF" (HOM-28's images-as-pages merge) run here ([runEditHubShellPhotoTool]), from the hub
//   and from a Photo tools sheet (the photo viewer's ⋯ menu, the library's selection bar). The hub
//   first picks photos through HOM-28's picker sheet: from the library, or from the device's photo
//   library or Files (imported into the library first, through the app's device picks). "Edit
//   photo" waits for the photo editor (S8) behind `editHubPhotoEditorEnabled`.
// * Document: Merge PDFs, Organise pages, Annotate, Sign and Compress (HOM-28…HOM-31); each first
//   picks PDFs from the library or Files (Merge two or more), then runs the app's action
//   ([EditHubActions]) or, for Compress, the file menu's handler.
//
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

import 'dart:async';

import 'package:dovo_documents/viewers.dart' show PdfMergeItem, PdfViewerStartTool, showPdfMergePicker;
import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dovo_photo/tools.dart'
    show QuickToolAccepts, QuickToolDefinition, QuickToolId, QuickToolInput, RotatedCopyOutcome, openQuickTool, saveRotatedCopyOf;
import 'package:dovo_photo/viewer.dart' show resolvePhotoViewerEntry;

import '../library/file_actions/file_action_providers.dart' show compressPdfHandlerProvider;
import '../library/files/library_store_providers.dart' show libraryStoreProvider;
import '../library/import/device_import.dart' show DevicePickKind;
import '../library/import/import_providers.dart' show importServiceProvider;
import '../library/photos/photos_tab_providers.dart' show readDovoPhotos;
import '../library/thumbs/library_thumbnail.dart' show LibraryThumbnail;
import 'edit_hub_model.dart';
import 'edit_hub_providers.dart';

/// The pickers offer at most this many files (newest first), as the merge picker does.
const int _pickerLimit = 2000;

// ---------------------------------------------------------------------------------------------
// Pickers.
// ---------------------------------------------------------------------------------------------

/// The library's PDFs as picker items, newest first.
List<PdfMergeItem> _pdfCandidates(LibraryStore store) => _candidates(store, (e) => e.docKind == DocumentKind.pdf, isImage: false);

/// The library's photos as picker items, newest first.
List<PdfMergeItem> _photoCandidates(LibraryStore store) => _candidates(store, (e) => e.kind == FileKind.photo, isImage: true);

List<PdfMergeItem> _candidates(LibraryStore store, bool Function(FileEntry e) keep, {required bool isImage}) {
  final entries = store.reader.allEntries().where(keep).toList()..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
  return [
    for (final e in entries.take(_pickerLimit))
      PdfMergeItem(path: store.paths.entryFile(e.id, e.displayName), displayName: e.displayName, isImage: isImage, entryId: e.id),
  ];
}

/// Picks library PDFs (or from Files): one, or with [many] at least [min] confirmed with [confirm].
Future<List<PdfMergeItem>> _pickPdfs(
  BuildContext context,
  EditHubActions? actions,
  LibraryStore store, {
  required String title,
  bool many = false,
  int min = 2,
  String confirm = 'Merge',
}) {
  final device = actions?.devicePicks?.call(context, DevicePickKind.pdfs);
  return showPdfMergePicker(
    context,
    candidates: _pdfCandidates(store),
    title: title,
    searchHint: 'Search PDFs',
    emptyTitle: 'No PDFs in Dovo yet',
    emptyIcon: DovoIcons.pdf,
    confirmLabel: many ? confirm : 'Choose',
    minPicks: many ? min : 1,
    single: !many,
    pickFromFiles: device?.files,
  );
}

/// Picks library photos (or from Photos or Files): one, or with [many] at least [min] confirmed
/// with [confirm].
Future<List<PdfMergeItem>> _pickPhotos(
  BuildContext context,
  EditHubActions? actions,
  LibraryStore store, {
  required String title,
  bool many = false,
  int min = 2,
  String confirm = 'Merge',
  String Function(int picked)? confirmFor,
}) {
  final device = actions?.devicePicks?.call(context, DevicePickKind.photos);
  return showPdfMergePicker(
    context,
    candidates: _photoCandidates(store),
    title: title,
    searchHint: 'Search photos',
    emptyTitle: 'No photos in Dovo yet',
    emptyIcon: DovoIcons.photos,
    confirmLabel: many ? confirm : 'Choose',
    confirmLabelFor: many ? confirmFor : null,
    minPicks: many ? min : 1,
    single: !many,
    pickFromPhotos: device?.photos,
    pickFromFiles: device?.files,
    leadingBuilder: (item) {
      // Looked up per row, so a photo just picked from the device has its thumbnail too.
      final entry = item.entryId == null ? null : store.reader.entry(item.entryId!);
      return SizedBox.square(
        dimension: 40,
        child: DovoDepth.clip(
          borderRadius: DovoRadius.tileAll,
          child: entry == null || entry.kind != FileKind.photo
              ? const DovoIconTile(DovoIcons.photo, size: 40)
              : LibraryThumbnail(
                  itemId: entry.id.value,
                  source: item.path,
                  modifiedAt: entry.modifiedAt,
                  placeholder: const DovoIcon(DovoIcons.photo, size: 20, color: DovoColors.textSecondary),
                ),
        ),
      );
    },
  );
}

FileEntry? _entryOf(LibraryStore store, PdfMergeItem item) {
  final id = item.entryId;
  final entry = id == null ? null : store.reader.entry(id);
  return entry == null || entry.isTrashed ? null : entry;
}

/// Picks the photos (or PDFs) of a photo tool with the hub's pickers: the photo tools' picker
/// ([QuickToolsPort.pick], lib/wiring/photo_wiring.dart) and the hub's own start of a tool.
Future<List<QuickToolInput>> pickEditHubQuickToolInputs(
  BuildContext context,
  EditHubActions? actions,
  LibraryStore store, {
  required String title,
  required bool multiple,
  int min = 1,
  QuickToolAccepts accepts = QuickToolAccepts.photos,
}) async {
  final picked = accepts == QuickToolAccepts.pdfs
      ? await _pickPdfs(context, actions, store, title: title, many: multiple, min: min, confirm: 'Choose')
      : await _pickPhotos(context, actions, store, title: title, many: multiple, min: min, confirm: 'Choose');
  return [
    for (final item in picked)
      if (_entryOf(store, item) case final entry?)
        QuickToolInput.ofEntry(entry, item.path)
      else
        QuickToolInput(path: item.path, name: item.displayName),
  ];
}

// ---------------------------------------------------------------------------------------------
// Running the tools.
// ---------------------------------------------------------------------------------------------

/// Runs [tool]: picks library PDFs, then opens the tool on them.
Future<void> runEditHubDocumentTool(BuildContext context, WidgetRef ref, EditHubDocumentTool tool) async {
  final store = ref.read(libraryStoreProvider);
  if (store == null) return;
  final actions = ref.read(editHubActionsProvider);
  if (tool == EditHubDocumentTool.merge) {
    final merge = actions?.mergePdfs;
    if (merge == null) return;
    final picked = await _pickPdfs(context, actions, store, title: tool.label, many: true);
    if (picked.length < 2 || !context.mounted) return;
    await merge(context, picked);
    return;
  }
  final picked = await _pickPdfs(context, actions, store, title: 'Choose a PDF');
  final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
  if (entry == null || !context.mounted) return;
  final path = store.paths.entryFile(entry.id, entry.displayName);
  final run = ref.read(editHubActionsProvider);
  switch (tool) {
    case EditHubDocumentTool.merge:
      return;
    case EditHubDocumentTool.organise:
      await run?.organisePdf?.call(context, entry, path);
    case EditHubDocumentTool.annotate:
      await run?.openDocument?.call(context, entry, path, startWith: PdfViewerStartTool.annotate);
    case EditHubDocumentTool.sign:
      await run?.openDocument?.call(context, entry, path, startWith: PdfViewerStartTool.sign);
    case EditHubDocumentTool.compress:
      final item = run?.mediaOf?.call(entry, path);
      if (item != null) await ref.read(compressPdfHandlerProvider)?.call(context, item);
  }
}

/// Runs [tool]: picks library photos (PDFs for PDF to photos), then runs the tool on them: its
/// own screen for the catalog's tools, [runEditHubShellPhotoTool] for Rotate photo and Photos to
/// PDF, the photo editor for Edit photo.
Future<void> runEditHubPhotoTool(BuildContext context, WidgetRef ref, QuickToolDefinition tool) async {
  final store = ref.read(libraryStoreProvider);
  if (store == null) return;
  final actions = ref.read(editHubActionsProvider);
  if (tool.builder != null) {
    final multiple = tool.inputs.multiple;
    final inputs = await pickEditHubQuickToolInputs(
      context,
      actions,
      store,
      title: switch (tool.accepts) {
        QuickToolAccepts.photos => multiple ? 'Choose photos' : 'Choose a photo',
        QuickToolAccepts.pdfs => multiple ? 'Choose PDFs' : 'Choose a PDF',
      },
      multiple: multiple,
      min: tool.inputs.min,
      accepts: tool.accepts,
    );
    if (!tool.inputs.accepts(inputs.length) || !context.mounted) return;
    await openQuickTool(context, tool, inputs);
    return;
  }
  switch (tool.id) {
    case QuickToolId.photosToPdf:
      if (actions?.photosToPdf == null) return;
      final picked = await _pickPhotos(context, actions, store, title: tool.title, many: true, min: tool.inputs.min,
          // One photo makes a PDF beside it; several open the merge screen.
          confirmFor: (n) => n <= 1 ? 'Make PDF' : 'Merge $n');
      final photos = [for (final item in picked) if (_entryOf(store, item) case final entry?) entry];
      if (photos.isEmpty || !context.mounted) return;
      await runEditHubShellPhotoTool(context, tool, photos);
    case QuickToolId.rotate:
      final picked = await _pickPhotos(context, actions, store, title: 'Choose a photo');
      final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
      if (entry == null || !context.mounted) return;
      await runEditHubShellPhotoTool(context, tool, [entry]);
    case QuickToolId.editPhoto:
      final edit = ref.read(editHubEditPhotoHandlerProvider);
      if (edit == null) return;
      final picked = await _pickPhotos(context, actions, store, title: 'Choose a photo');
      final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
      if (entry == null || !context.mounted) return;
      await edit(context, entry);
    default:
      return;
  }
}

/// Runs Rotate photo or Photos to PDF on library [photos] already chosen (in the hub's picker or a
/// Photo tools sheet): Rotate photo asks which way and saves a turned copy beside the photo; Photos
/// to PDF makes one PDF of them, a page each ([EditHubActions.photosToPdf]).
Future<void> runEditHubShellPhotoTool(BuildContext context, QuickToolDefinition tool, List<FileEntry> photos) async {
  if (photos.isEmpty) return;
  final read = ProviderScope.containerOf(context, listen: false).read;
  final store = read(libraryStoreProvider);
  if (store == null) return;
  switch (tool.id) {
    case QuickToolId.photosToPdf:
      await read(editHubActionsProvider)?.photosToPdf?.call(context, [
        for (final e in photos)
          PdfMergeItem(path: store.paths.entryFile(e.id, e.displayName), displayName: e.displayName, isImage: true, entryId: e.id),
      ]);
    case QuickToolId.rotate:
      await _rotateAndSaveCopy(context, photos.first);
    default:
      return;
  }
}

/// The turns "Rotate and save a copy" offers, in sheet order.
const List<(int turns, String label, IconData icon)> _rotations = [
  (1, 'Rotate right', DovoIcons.rotateRight),
  (3, 'Rotate left', DovoIcons.rotateLeft),
  (2, 'Upside down', DovoIcons.rotateUpsideDown),
];

/// Asks which way to turn the library photo [entry], then saves the rotated copy next to it; the
/// original never changes.
Future<void> _rotateAndSaveCopy(BuildContext context, FileEntry entry) async {
  final read = ProviderScope.containerOf(context, listen: false).read;
  final imports = read(importServiceProvider);
  final store = read(libraryStoreProvider);
  if (imports == null || store == null) return;
  final turns = await showDovoSheet<int>(
    context,
    title: 'Rotate and save a copy',
    builder: (sheetContext) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoGroupedList(
          children: [
            for (final (turns, label, icon) in _rotations)
              DovoListTile(
                key: ValueKey('edit-hub-rotate-$turns'),
                leading: DovoIconTile(icon),
                title: label,
                borderRadius: BorderRadius.zero,
                semanticLabel: label,
                onTap: () => Navigator.of(sheetContext).pop(turns),
              ),
          ],
        ),
        const SizedBox(height: DovoSpacing.sm),
        Text(
          'A new file is saved next to the photo; the original stays as it is.',
          style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35),
        ),
      ],
    ),
  );
  if (turns == null || !context.mounted) return;
  final photo = readDovoPhotos(store).where((p) => p.id == entry.id).firstOrNull;
  if (photo == null) return;
  final outcome = await saveRotatedCopyOf(imports, resolvePhotoViewerEntry(photo, store: store), turns);
  if (!context.mounted) return;
  final ok = outcome == RotatedCopyOutcome.saved;
  DovoToast.show(
    context,
    switch (outcome) {
      RotatedCopyOutcome.saved => 'Saved a rotated copy',
      RotatedCopyOutcome.notMade => 'The rotated copy couldn’t be made',
      RotatedCopyOutcome.notSaved => 'The rotated copy couldn’t be saved',
    },
    kind: ok ? DovoToastKind.success : DovoToastKind.error,
    icon: ok ? DovoIcons.rotateRight : null,
  );
}

/// Opens a Recent PDF tool output in its viewer.
Future<void> openEditHubRecentFile(BuildContext context, WidgetRef ref, FileEntry entry) async {
  final store = ref.read(libraryStoreProvider);
  final live = store?.reader.entry(entry.id);
  if (store == null || live == null || live.isTrashed) return;
  final path = store.paths.entryFile(live.id, live.displayName);
  final open = ref.read(editHubActionsProvider)?.openDocument;
  if (open != null) unawaited(open(context, live, path));
}
