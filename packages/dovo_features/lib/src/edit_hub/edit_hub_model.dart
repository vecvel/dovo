// The Edit hub's data: its tools, its Recent rows and its search.
//
// * Tools: the photo tools ("Rotate photo", "Photos to PDF", "Edit photo" once S8 lands) and the
//   S4 PDF tools (Merge PDFs, Organise pages, Annotate, Sign, Compress).
// * Recent: the newest video projects and PDF tool outputs mixed. The tools record no source for
//   their outputs, so an output is a live library PDF whose name carries the tool's suffix
//   ("(edited)", "(merged)", "(annotated)", "(signed)", "(compressed)", with or without a name
//   clash's " (2)"), dated by when it was added.
// * Search: the hub's field filters, in memory, what the hub already loaded: projects by name,
//   tools by label and keyword ("pdf", "shrink", "signature"), PDF tool outputs by file name.
//
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../library/home/home_projects.dart' show HomeProject;

/// How many items the Recent section lists at most.
const int editHubRecentLimit = 10;

/// A photo tool of the hub.
enum EditHubPhotoTool {
  /// The photo viewer's Save rotated copy.
  rotateCopy('Rotate photo', 'Save a turned copy', DovoIcons.rotateRight),

  /// HOM-28's merge of photos as pages.
  mergeIntoPdf('Photos to PDF', 'Make one PDF from photos', DovoIcons.pdf),

  /// The photo editor (S8; hidden until `editHubPhotoEditorEnabled`).
  editPhoto('Edit photo', 'Crop, adjust and filter', DovoIcons.editPhoto);

  const EditHubPhotoTool(this.label, this.subtitle, this.icon);

  /// The row's title.
  final String label;

  /// The row's line under the title: what the tool does.
  final String subtitle;

  /// The row's glyph.
  final IconData icon;

  /// The row's key.
  ValueKey<String> get key => ValueKey('edit-hub-photo-$name');
}

/// A PDF tool of the hub (S4).
enum EditHubDocumentTool {
  /// Merge PDFs (HOM-28).
  merge('Merge PDFs', 'Join PDFs into one', DovoIcons.merge),

  /// Organise pages (HOM-28).
  organise('Organise pages', 'Reorder, rotate and remove pages', DovoIcons.grid),

  /// Annotate (HOM-29).
  annotate('Annotate', 'Highlight, draw and add notes', DovoIcons.annotate),

  /// Sign (HOM-30).
  sign('Sign', 'Add your signature to a PDF', DovoIcons.sign),

  /// Compress (HOM-31).
  compress('Compress', 'Make a PDF smaller', DovoIcons.compress);

  const EditHubDocumentTool(this.label, this.subtitle, this.icon);

  /// The row's title.
  final String label;

  /// The row's line under the title: what the tool does.
  final String subtitle;

  /// The row's glyph.
  final IconData icon;

  /// The row's key.
  ValueKey<String> get key => ValueKey('edit-hub-document-$name');
}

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

/// The words a hub search finds the saved signatures by, besides "Saved signatures".
const List<String> editHubSavedSignaturesKeywords = ['signature', 'signatures', 'autograph', 'sign', 'manage'];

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
