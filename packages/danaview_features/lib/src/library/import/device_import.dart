// Picking straight from the device for the tools that work on library files (the Edit hub's photo
// and PDF tools, the merge screen's "Add files"): the system photo picker (PHPicker without a
// library permission, so a limited library works too) or the file picker, then the one import
// path (ImportService), so a pick also shows in Library and a file already in Danaview is not
// copied twice: the library's copy is handed back instead. Photos are asked for as photos, so a
// Live Photo comes as its still (HEIC or JPEG, which every photo tool reads). Nothing is logged
// (rule 30).

import 'package:danaview_library/danaview_library.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'import_pickers.dart';
import 'import_providers.dart';

/// What a tool takes from the device.
enum DevicePickKind {
  /// Photos.
  photos,

  /// PDFs.
  pdfs,

  /// PDFs and photos (the merge).
  photosAndPdfs;

  /// Whether the system photo picker can bring something this kind takes.
  bool get fromPhotos => this != pdfs;

  /// The file picker's Apple types.
  List<String> get utis => switch (this) {
        photos => const ['public.image'],
        pdfs => const ['com.adobe.pdf'],
        photosAndPdfs => const ['com.adobe.pdf', 'public.image'],
      };

  /// The file picker's MIME types (Android).
  List<String> get mimeTypes => switch (this) {
        photos => const ['image/*'],
        pdfs => const ['application/pdf'],
        photosAndPdfs => const ['application/pdf', 'image/*'],
      };

  /// Whether [entry] is something this kind takes.
  bool accepts(FileEntry entry) => switch (this) {
        photos => entry.kind == FileKind.photo,
        pdfs => entry.docKind == DocumentKind.pdf,
        photosAndPdfs => entry.kind == FileKind.photo || entry.docKind == DocumentKind.pdf,
      };
}

/// What a device pick brought into the library.
final class DevicePickResult {
  /// A result.
  const DevicePickResult({this.entries = const [], this.failed = 0, this.rejected = 0});

  /// The library entries, in pick order: new ones, or the library's copy of a file already in
  /// Danaview.
  final List<FileEntry> entries;

  /// Picks that couldn't be copied into Danaview.
  final int failed;

  /// Picks the tool can't take (the desktop file dialog has no type filter); they stay in Library.
  final int rejected;

  /// Nothing was picked (cancelled).
  bool get isEmpty => entries.isEmpty && failed == 0 && rejected == 0;
}

/// Picks from the device and imports the picks (into `Imported`).
final class DeviceImport {
  /// Picks with [picker], imports through [service].
  const DeviceImport({required this.picker, required this.service});

  /// The system pickers.
  final ImportPicker picker;

  /// The import queue.
  final ImportService service;

  /// Whether "From Photos" can be offered for [kind].
  bool canPickPhotos(DevicePickKind kind) => kind.fromPhotos && picker.canPickPhotos;

  /// Photos from the system photo picker, [multiple] or one. Throws [ImportPickException].
  Future<DevicePickResult> fromPhotos({required bool multiple}) async =>
      _import(await picker.pickPhotos(filter: PhotoPickFilter.photos, limit: multiple ? 0 : 1), DevicePickKind.photos, multiple);

  /// Files of [kind] from the system file picker, [multiple] or one. Throws [ImportPickException].
  Future<DevicePickResult> fromFiles(DevicePickKind kind, {required bool multiple}) async =>
      _import(await picker.pickFiles(allowMultiple: multiple, utis: kind.utis, mimeTypes: kind.mimeTypes), kind, multiple);

  Future<DevicePickResult> _import(List<ImportSource> sources, DevicePickKind kind, bool multiple) async {
    if (sources.isEmpty) return const DevicePickResult();
    final items = await service.importAll(multiple ? sources : sources.take(1), duplicates: DuplicatePolicy.skip);
    final entries = <FileEntry>[];
    var failed = 0;
    var rejected = 0;
    for (final item in items) {
      final entry = item.state == ImportItemState.done ? item.entry : (item.state == ImportItemState.skipped ? item.duplicateOf : null);
      if (entry == null) {
        if (item.state != ImportItemState.cancelled) failed++;
      } else if (!kind.accepts(entry)) {
        rejected++;
      } else if (!entries.any((e) => e.id == entry.id)) {
        entries.add(entry);
      }
    }
    return DevicePickResult(entries: entries, failed: failed, rejected: rejected);
  }
}

/// Device picks for the tools, or null without a picker or an import queue (DANAVIEW_FILES_HOME
/// off): the pickers then offer only what is already in Danaview.
final deviceImportProvider = Provider<DeviceImport?>((ref) {
  final picker = ref.watch(importPickerProvider);
  final service = ref.watch(importServiceProvider);
  return picker == null || service == null ? null : DeviceImport(picker: picker, service: service);
});
