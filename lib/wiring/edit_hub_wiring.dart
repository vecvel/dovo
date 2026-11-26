// The Edit hub's data and actions (the phone's Edit tab root; lib/edit_hub/edit_hub_screen.dart
// draws it). One place to start any edit: the video editor's projects (DOVO_EDITOR), the photo
// tools and the S4 PDF tools (DOVO_FILES_HOME). Every quick action here runs a tool that
// already exists elsewhere in the app:
//
// * Photo: "Rotate and save a copy" (the photo viewer's Save rotated copy, photo_rotation.dart) and
//   "Merge photos into a PDF" (HOM-28's images-as-pages merge). Each first picks photos through
//   HOM-28's picker sheet: from the library, or from the device's photo library or Files (imported
//   into the library first, device_pick_wiring.dart). "Edit photo" waits for the photo editor (S8)
//   behind [editHubPhotoEditorEnabled].
// * Document: Merge PDFs, Organise pages, Annotate, Sign and Compress (HOM-28…HOM-31), each shown
//   only where the platform reports the tool and its handler is wired; each first picks PDFs from
//   the library or Files (Merge two or more).
// * Recent: the newest video projects and PDF tool outputs mixed. The tools record no source for
//   their outputs, so an output is a live library PDF whose name carries the tool's suffix
//   ("(edited)", "(merged)", "(annotated)", "(signed)", "(compressed)", with or without a name
//   clash's " (2)"), dated by when it was added.
// * Search: the hub's field filters, in memory, what the hub already loaded: projects by name,
//   tools by label and keyword ("pdf", "shrink", "signature"), PDF tool outputs by file name.
//
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

// The Files & Media Home surfaces are reached through their own entry files under lib/src/, as the
// S2–S4 wiring does.
// ignore_for_file: implementation_imports

import 'dart:async';

import 'package:dovo_documents/dovo_documents.dart';
import 'package:dovo_features/chrome.dart' show DovoFrameScrollView, DovoLibraryFrame, DovoLibraryTopBar, dovoInnerTopInset;
import 'package:dovo_features/dovo_features.dart' show HomeProject;
import 'package:dovo_features/src/flags.dart';
import 'package:dovo_features/src/library/file_actions/file_actions.dart'
    show compressPdfHandlerProvider, mergeIntoPdfHandlerProvider, pdfPageToolsHandlerProvider, signPdfHandlerProvider;
import 'package:dovo_features/src/library/files/library_store_providers.dart' show libraryRevisionProvider, libraryStoreProvider;
import 'package:dovo_features/src/library/import/device_import.dart' show DevicePickKind;
import 'package:dovo_features/src/library/import/import_providers.dart' show importServiceProvider;
import 'package:dovo_features/src/library/photo_viewer/photo_rotation.dart';
import 'package:dovo_features/src/library/photo_viewer/photo_viewer_entry.dart' show resolvePhotoViewerEntry;
import 'package:dovo_features/src/library/photos/photos_tab_providers.dart' show readDovoPhotos;
import 'package:dovo_features/src/library/thumbs/library_thumbnail.dart' show LibraryThumbnail;
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_pdf/dovo_pdf.dart' show PdfTool, canOrganise;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'device_pick_wiring.dart' show devicePickSources;
import 'documents_wiring.dart' show ProviderRead, openDocumentViewer, pdfCapabilitiesProvider, viewerFileOfEntry;
import 'files_home_wiring.dart' show mediaItemOfEntry;
import 'pdf_tools_wiring.dart' show pdfToolsEnvironmentProvider, pdfToolsSupportedProvider, signatureStoreProvider;

/// Whether the hub offers "Edit photo". Off until the photo editor lands (S8, Still Photo Mode),
/// which flips it on together with [editHubEditPhotoHandlerProvider].
const bool editHubPhotoEditorEnabled = false;

/// How many items the Recent section lists at most.
const int editHubRecentLimit = 10;

/// The pickers offer at most this many files (newest first), as the merge picker does.
const int editHubPickerLimit = 2000;

/// A photo tool of the hub.
enum EditHubPhotoTool {
  /// The photo viewer's Save rotated copy.
  rotateCopy('Rotate photo', DovoIcons.rotateRight),

  /// HOM-28's merge of photos as pages.
  mergeIntoPdf('Photos to PDF', DovoIcons.pdf),

  /// The photo editor (S8; hidden until [editHubPhotoEditorEnabled]).
  editPhoto('Edit photo', DovoIcons.editPhoto);

  const EditHubPhotoTool(this.label, this.icon);

  /// The tile's label.
  final String label;

  /// The tile's glyph.
  final IconData icon;

  /// The tile's key.
  ValueKey<String> get key => ValueKey('edit-hub-photo-$name');
}

/// A PDF tool of the hub (S4).
enum EditHubDocumentTool {
  /// Merge PDFs (HOM-28).
  merge('Merge PDFs', DovoIcons.merge),

  /// Organise pages (HOM-28).
  organise('Organise pages', DovoIcons.grid),

  /// Annotate (HOM-29).
  annotate('Annotate', DovoIcons.annotate),

  /// Sign (HOM-30).
  sign('Sign', DovoIcons.sign),

  /// Compress (HOM-31).
  compress('Compress', DovoIcons.compress);

  const EditHubDocumentTool(this.label, this.icon);

  /// The tile's label.
  final String label;

  /// The tile's glyph.
  final IconData icon;

  /// The tile's key.
  ValueKey<String> get key => ValueKey('edit-hub-document-$name');
}

/// Opens the photo editor on a picked photo (S8 overrides it); null hides "Edit photo".
final editHubEditPhotoHandlerProvider = Provider<Future<void> Function(BuildContext context, FileEntry photo)?>((ref) => null);

/// The photo tools this build offers, in tile order (empty with DOVO_FILES_HOME off).
final editHubPhotoToolsProvider = Provider<List<EditHubPhotoTool>>((ref) {
  if (!FeatureFlags.filesHomeEnabled || ref.watch(libraryStoreProvider) == null) return const [];
  return [
    if (ref.watch(importServiceProvider) != null) EditHubPhotoTool.rotateCopy,
    if (ref.watch(mergeIntoPdfHandlerProvider) != null) EditHubPhotoTool.mergeIntoPdf,
    if (editHubPhotoEditorEnabled && ref.watch(editHubEditPhotoHandlerProvider) != null) EditHubPhotoTool.editPhoto,
  ];
});

/// The PDF tools this platform reports and this build wires, in tile order (empty with
/// DOVO_FILES_HOME off). Each needs the platform's capabilities ([pdfCapabilitiesProvider]) to
/// list it and the same handler the file menu uses, so the hub never offers a tool that can't run.
final editHubDocumentToolsProvider = Provider<List<EditHubDocumentTool>>((ref) {
  if (!FeatureFlags.filesHomeEnabled || ref.watch(libraryStoreProvider) == null) return const [];
  final caps = ref.watch(pdfCapabilitiesProvider).valueOrNull?.tools ?? const <PdfTool>{};
  final supported = ref.watch(pdfToolsSupportedProvider).valueOrNull ?? const <PdfTool>{};
  final environment = ref.watch(pdfToolsEnvironmentProvider);
  final tools = caps.intersection(supported);
  return [
    if (tools.contains(PdfTool.merge) && ref.watch(mergeIntoPdfHandlerProvider) != null) EditHubDocumentTool.merge,
    if (canOrganise(tools) && ref.watch(pdfPageToolsHandlerProvider) != null) EditHubDocumentTool.organise,
    if (caps.contains(PdfTool.annotate) && environment?.annotate != null) EditHubDocumentTool.annotate,
    if (caps.contains(PdfTool.sign) && ref.watch(signPdfHandlerProvider) != null) EditHubDocumentTool.sign,
    if (caps.contains(PdfTool.compress) && ref.watch(compressPdfHandlerProvider) != null) EditHubDocumentTool.compress,
  ];
});

/// The Sign tool's saved signatures, where this build and platform sign PDFs and the store is
/// wired; null hides them. They are stored data, not a tool: the hub's Document tab lists them
/// under its tools (owner 2026-11-25), and Settings › Privacy no longer does.
final editHubSignatureStoreProvider = Provider<SignatureStore?>((ref) {
  if (!FeatureFlags.filesHomeEnabled || ref.watch(libraryStoreProvider) == null) return null;
  final supported = ref.watch(pdfToolsSupportedProvider).valueOrNull ?? const <PdfTool>{};
  return supported.contains(PdfTool.sign) ? ref.watch(signatureStoreProvider) : null;
});

/// The words a hub search finds the saved signatures by, besides "Saved signatures".
const List<String> editHubSavedSignaturesKeywords = ['signature', 'signatures', 'autograph', 'sign', 'manage'];

/// Opens Edit › Document › Saved signatures on [store] (add, rename, delete).
Future<void> openEditHubSavedSignatures(BuildContext context, SignatureStore store) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _SavedSignaturesPage(store: store)));

// ---------------------------------------------------------------------------------------------
// Recent edits.
// ---------------------------------------------------------------------------------------------

/// The PDF tools' output suffixes and the kind of edit each names.
const Map<String, String> editHubOutputKinds = {
  'edited': 'Edited PDF',
  'merged': 'Merged PDF',
  'annotated': 'Annotated PDF',
  'signed': 'Signed PDF',
  'compressed': 'Compressed PDF',
};

final RegExp _outputName = RegExp(r' \((edited|merged|annotated|signed|compressed)\)(?: \(\d+\))?\.pdf$', caseSensitive: false);

/// The kind of edit [name] names ("Merged PDF"), or null when it is no PDF tool's output.
String? editHubOutputKindOf(String name) {
  final m = _outputName.firstMatch(name);
  return m == null ? null : editHubOutputKinds[m[1]!.toLowerCase()];
}

/// The library's PDF tool outputs, newest added first, at most [limit].
List<FileEntry> editHubPdfOutputs(LibraryStore store, {int limit = editHubRecentLimit}) {
  final rows = store.reader.db.select(
    'SELECT id FROM entries WHERE trashed_at IS NULL AND ('
    '${[for (final _ in editHubOutputKinds.keys) 'display_name LIKE ?'].join(' OR ')}'
    ') ORDER BY added_at DESC, id DESC LIMIT ?',
    [for (final k in editHubOutputKinds.keys) '% ($k)%.pdf', limit * 4],
  );
  final out = <FileEntry>[];
  for (final row in rows) {
    final entry = store.reader.entry(EntryId.parse(row['id'] as String));
    if (entry == null || entry.isTrashed || entry.docKind != DocumentKind.pdf || editHubOutputKindOf(entry.displayName) == null) continue;
    out.add(entry);
    if (out.length >= limit) break;
  }
  return out;
}

/// The PDF tool outputs (live; empty with DOVO_FILES_HOME off or without a library).
final editHubPdfOutputsProvider = Provider<List<FileEntry>>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (!FeatureFlags.filesHomeEnabled || store == null) return const [];
  ref.watch(libraryRevisionProvider);
  try {
    return editHubPdfOutputs(store);
  } on Object {
    return const [];
  }
});

/// One row of the Recent section.
sealed class EditHubRecent {
  const EditHubRecent();

  /// When it was last edited (a project) or saved (a tool's output).
  DateTime get at;

  /// The row's key.
  ValueKey<String> get key;
}

/// A video project.
final class EditHubRecentProject extends EditHubRecent {
  /// The row of [project].
  const EditHubRecentProject(this.project);

  /// The project.
  final HomeProject project;

  @override
  DateTime get at => project.updatedAt;

  @override
  ValueKey<String> get key => ValueKey('edit-hub-recent-project-${project.id}');
}

/// A PDF tool's output.
final class EditHubRecentFile extends EditHubRecent {
  /// The row of [entry], whose edit is [kind] ("Merged PDF").
  const EditHubRecentFile(this.entry, this.kind);

  /// The library file.
  final FileEntry entry;

  /// The kind of edit.
  final String kind;

  @override
  DateTime get at => entry.addedAt;

  @override
  ValueKey<String> get key => ValueKey('edit-hub-recent-file-${entry.id.value}');
}

/// [projects] and [files] mixed, newest first, at most [limit].
List<EditHubRecent> editHubRecentEdits({
  List<HomeProject> projects = const [],
  List<FileEntry> files = const [],
  int limit = editHubRecentLimit,
}) {
  final all = <EditHubRecent>[
    for (final p in projects) EditHubRecentProject(p),
    for (final f in files)
      if (editHubOutputKindOf(f.displayName) case final kind?) EditHubRecentFile(f, kind),
  ]..sort((a, b) {
      final c = b.at.compareTo(a.at);
      return c != 0 ? c : a.key.value.compareTo(b.key.value);
    });
  return all.take(limit).toList(growable: false);
}

// ---------------------------------------------------------------------------------------------
// Search.
// ---------------------------------------------------------------------------------------------

/// The words a hub search matches a photo tool by, besides its label.
List<String> editHubPhotoToolKeywords(EditHubPhotoTool tool) => switch (tool) {
      EditHubPhotoTool.rotateCopy => const ['rotate', 'turn', 'orientation', 'photo', 'image', 'picture', 'copy'],
      EditHubPhotoTool.mergeIntoPdf => const ['pdf', 'photos', 'images', 'pictures', 'convert', 'combine', 'merge', 'scan'],
      EditHubPhotoTool.editPhoto => const ['edit', 'adjust', 'crop', 'filter', 'photo', 'image', 'picture'],
    };

/// The words a hub search matches a PDF tool by, besides its label.
List<String> editHubDocumentToolKeywords(EditHubDocumentTool tool) => switch (tool) {
      EditHubDocumentTool.merge => const ['pdf', 'merge', 'combine', 'join', 'document'],
      EditHubDocumentTool.organise => const ['pdf', 'organize', 'pages', 'reorder', 'arrange', 'rotate', 'delete', 'split', 'document'],
      EditHubDocumentTool.annotate => const ['pdf', 'markup', 'highlight', 'draw', 'notes', 'comment', 'document'],
      EditHubDocumentTool.sign => const ['pdf', 'signature', 'autograph', 'document'],
      EditHubDocumentTool.compress => const ['pdf', 'shrink', 'reduce', 'smaller', 'size', 'document'],
    };

/// The query's words, lowercased; empty for a blank query.
List<String> editHubQueryTerms(String query) =>
    query.trim().toLowerCase().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList(growable: false);

bool _matches(List<String> terms, String haystack) {
  final text = haystack.toLowerCase();
  return terms.every(text.contains);
}

/// What a hub search finds: projects by name, tools by label and keyword, recent edits by file
/// name, each in the hub's own order.
@immutable
final class EditHubSearchResults {
  /// The matches.
  const EditHubSearchResults({
    this.projects = const [],
    this.photoTools = const [],
    this.documentTools = const [],
    this.recentFiles = const [],
    this.savedSignatures = false,
  });

  /// The matching video projects.
  final List<HomeProject> projects;

  /// The matching photo tools.
  final List<EditHubPhotoTool> photoTools;

  /// The matching PDF tools.
  final List<EditHubDocumentTool> documentTools;

  /// The matching PDF tool outputs.
  final List<EditHubRecentFile> recentFiles;

  /// Whether the saved signatures match (their own row, not a tool).
  final bool savedSignatures;

  /// Whether nothing matched.
  bool get isEmpty =>
      projects.isEmpty && photoTools.isEmpty && documentTools.isEmpty && recentFiles.isEmpty && !savedSignatures;
}

/// Searches what the hub already shows, in memory: [projects] by name, [photoTools] and
/// [documentTools] by label and keyword, the PDF tool outputs [files] by file name, and the saved
/// signatures (when [signatures] shows them) by name and keyword. Every word of [query] must match
/// (case-insensitive); a blank query finds nothing.
EditHubSearchResults searchEditHub(
  String query, {
  List<HomeProject> projects = const [],
  List<EditHubPhotoTool> photoTools = const [],
  List<EditHubDocumentTool> documentTools = const [],
  List<FileEntry> files = const [],
  bool signatures = false,
}) {
  final terms = editHubQueryTerms(query);
  if (terms.isEmpty) return const EditHubSearchResults();
  return EditHubSearchResults(
    projects: [for (final p in projects) if (_matches(terms, p.name)) p],
    photoTools: [
      for (final t in photoTools)
        if (_matches(terms, [t.label, ...editHubPhotoToolKeywords(t)].join(' '))) t,
    ],
    documentTools: [
      for (final t in documentTools)
        if (_matches(terms, [t.label, ...editHubDocumentToolKeywords(t)].join(' '))) t,
    ],
    recentFiles: [
      for (final f in files)
        if (editHubOutputKindOf(f.displayName) case final kind? when _matches(terms, f.displayName)) EditHubRecentFile(f, kind),
    ],
    savedSignatures: signatures && _matches(terms, ['Saved signatures', ...editHubSavedSignaturesKeywords].join(' ')),
  );
}

// ---------------------------------------------------------------------------------------------
// Pickers.
// ---------------------------------------------------------------------------------------------

/// The library's PDFs as picker items, newest first.
List<PdfMergeItem> editHubPdfCandidates(LibraryStore store) => _candidates(store, (e) => e.docKind == DocumentKind.pdf, isImage: false);

/// The library's photos as picker items, newest first.
List<PdfMergeItem> editHubPhotoCandidates(LibraryStore store) => _candidates(store, (e) => e.kind == FileKind.photo, isImage: true);

List<PdfMergeItem> _candidates(LibraryStore store, bool Function(FileEntry e) keep, {required bool isImage}) {
  final entries = store.reader.allEntries().where(keep).toList()..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
  return [
    for (final e in entries.take(editHubPickerLimit))
      PdfMergeItem(path: store.paths.entryFile(e.id, e.displayName), displayName: e.displayName, isImage: isImage, entryId: e.id),
  ];
}

Future<List<PdfMergeItem>> _pickPdfs(BuildContext context, ProviderRead read, LibraryStore store, {required String title, bool many = false}) {
  final device = devicePickSources(read, DevicePickKind.pdfs);
  return showPdfMergePicker(
    context,
    candidates: editHubPdfCandidates(store),
    title: title,
    searchHint: 'Search PDFs',
    emptyTitle: 'No PDFs in Dovo yet',
    emptyIcon: DovoIcons.pdf,
    confirmLabel: many ? 'Merge' : 'Choose',
    minPicks: many ? 2 : 1,
    single: !many,
    pickFromFiles: device.files,
  );
}

Future<List<PdfMergeItem>> _pickPhotos(BuildContext context, ProviderRead read, LibraryStore store, {required String title, bool many = false}) {
  final device = devicePickSources(read, DevicePickKind.photos);
  return showPdfMergePicker(
    context,
    candidates: editHubPhotoCandidates(store),
    title: title,
    searchHint: 'Search photos',
    emptyTitle: 'No photos in Dovo yet',
    emptyIcon: DovoIcons.photos,
    confirmLabel: many ? 'Merge' : 'Choose',
    minPicks: many ? 2 : 1,
    single: !many,
    pickFromPhotos: device.photos,
    pickFromFiles: device.files,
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

// ---------------------------------------------------------------------------------------------
// Running the tools.
// ---------------------------------------------------------------------------------------------

/// Runs [tool]: picks library PDFs, then opens the tool on them.
Future<void> runEditHubDocumentTool(BuildContext context, ProviderRead read, EditHubDocumentTool tool) async {
  final store = read(libraryStoreProvider);
  if (store == null) return;
  if (tool == EditHubDocumentTool.merge) {
    final environment = read(pdfToolsEnvironmentProvider);
    if (environment == null) return;
    final picked = await _pickPdfs(context, read, store, title: tool.label, many: true);
    if (picked.length < 2 || !context.mounted) return;
    await openPdfMerge(context, environment, picked);
    return;
  }
  final picked = await _pickPdfs(context, read, store, title: 'Choose a PDF');
  final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
  if (entry == null || !context.mounted) return;
  final path = store.paths.entryFile(entry.id, entry.displayName);
  final file = viewerFileOfEntry(entry, path);
  final item = mediaItemOfEntry(entry, path);
  switch (tool) {
    case EditHubDocumentTool.merge:
      return;
    case EditHubDocumentTool.organise:
      final environment = read(pdfToolsEnvironmentProvider);
      if (environment != null) await openPdfOrganiser(context, environment, file);
    case EditHubDocumentTool.annotate:
      await openDocumentViewer(context, read, file, fileMenuItem: item, startWith: PdfViewerStartTool.annotate);
    case EditHubDocumentTool.sign:
      await openDocumentViewer(context, read, file, fileMenuItem: item, startWith: PdfViewerStartTool.sign);
    case EditHubDocumentTool.compress:
      await read(compressPdfHandlerProvider)?.call(context, item);
  }
}

/// Runs [tool]: picks library photos, then runs the tool on them.
Future<void> runEditHubPhotoTool(BuildContext context, ProviderRead read, EditHubPhotoTool tool) async {
  final store = read(libraryStoreProvider);
  if (store == null) return;
  switch (tool) {
    case EditHubPhotoTool.mergeIntoPdf:
      final environment = read(pdfToolsEnvironmentProvider);
      if (environment == null) return;
      final picked = await _pickPhotos(context, read, store, title: tool.label, many: true);
      if (picked.length < 2 || !context.mounted) return;
      await openPdfMerge(context, environment, picked);
    case EditHubPhotoTool.rotateCopy:
      final picked = await _pickPhotos(context, read, store, title: 'Choose a photo');
      final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
      if (entry == null || !context.mounted) return;
      await rotateAndSaveCopy(context, read, entry);
    case EditHubPhotoTool.editPhoto:
      final edit = read(editHubEditPhotoHandlerProvider);
      if (edit == null) return;
      final picked = await _pickPhotos(context, read, store, title: 'Choose a photo');
      final entry = picked.isEmpty ? null : _entryOf(store, picked.first);
      if (entry == null || !context.mounted) return;
      await edit(context, entry);
  }
}

/// The turns "Rotate and save a copy" offers, in sheet order.
const List<(int turns, String label, IconData icon)> editHubRotations = [
  (1, 'Rotate right', DovoIcons.rotateRight),
  (3, 'Rotate left', DovoIcons.rotateLeft),
  (2, 'Upside down', DovoIcons.rotateUpsideDown),
];

/// Asks which way to turn the library photo [entry], then saves the rotated copy next to it (the
/// photo viewer's Save rotated copy); the original never changes.
Future<void> rotateAndSaveCopy(BuildContext context, ProviderRead read, FileEntry entry) async {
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
            for (final (turns, label, icon) in editHubRotations)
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
Future<void> openEditHubRecentFile(BuildContext context, ProviderRead read, FileEntry entry) async {
  final store = read(libraryStoreProvider);
  final live = store?.reader.entry(entry.id);
  if (store == null || live == null || live.isTrashed) return;
  final path = store.paths.entryFile(live.id, live.displayName);
  unawaited(openDocumentViewer(context, read, viewerFileOfEntry(live, path), fileMenuItem: mediaItemOfEntry(live, path)));
}


/// Edit › Document › Saved signatures: the Sign tool's saved signatures (add, rename, delete).
class _SavedSignaturesPage extends StatelessWidget {
  const _SavedSignaturesPage({required this.store});

  final SignatureStore store;

  @override
  Widget build(BuildContext context) {
    // A Scaffold, like every pushed page: its Material gives the texts the kit's style.
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: 'Saved signatures',
          subtitle: 'Used by Sign in any PDF',
          onBack: () => Navigator.of(context).maybePop(),
        ),
        body: LayoutBuilder(
          builder: (context, constraints) => DovoFrameScrollView(
            padding: DovoSpacing.pageInsets(constraints.maxWidth).copyWith(
              top: dovoInnerTopInset,
              bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
            ),
            children: [SavedSignaturesSettingsSection(store: store)],
          ),
        ),
      ),
    );
  }
}
