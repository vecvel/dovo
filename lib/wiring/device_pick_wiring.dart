// "From Photos" and "From Files" of the library pickers (the Edit hub's photo and PDF tools, the
// merge screen's "Add files"): one place that turns a device pick into picker items. The pick is
// imported into the library through the one import path (DeviceImport: deduplicated, it also shows
// in Library), so every tool keeps working on library entries. Failures are said in a toast.
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

// The Files & Media Home surfaces are reached through their own entry files under lib/src/.
// ignore_for_file: implementation_imports

import 'package:danaview_documents/danaview_documents.dart' show PdfDevicePick, PdfMergeItem;
import 'package:danaview_features/src/library/files/library_store_providers.dart' show libraryStoreProvider;
import 'package:danaview_features/src/library/import/device_import.dart';
import 'package:danaview_features/src/library/import/import_pickers.dart' show ImportPickException;
import 'package:danaview_library/danaview_library.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/widgets.dart';

import 'documents_wiring.dart' show ProviderRead;

/// The device sources a library picker of [kind] offers: "From Photos" where the photo picker can
/// bring something [kind] takes, "From Files" always; both null without device picks.
({PdfDevicePick? photos, PdfDevicePick? files}) devicePickSources(ProviderRead read, DevicePickKind kind) {
  final device = read(deviceImportProvider);
  if (device == null) return (photos: null, files: null);
  return (
    photos: device.canPickPhotos(kind) ? (context, {required multiple}) => _run(context, read, kind, () => device.fromPhotos(multiple: multiple)) : null,
    files: (context, {required multiple}) => _run(context, read, kind, () => device.fromFiles(kind, multiple: multiple)),
  );
}

/// The picker item of the library [entry] in [store].
PdfMergeItem pickerItemOfEntry(LibraryStore store, FileEntry entry) => PdfMergeItem(
      path: store.paths.entryFile(entry.id, entry.displayName),
      displayName: entry.displayName,
      isImage: entry.kind == FileKind.photo,
      entryId: entry.id,
    );

Future<List<PdfMergeItem>> _run(BuildContext context, ProviderRead read, DevicePickKind kind, Future<DevicePickResult> Function() pick) async {
  final store = read(libraryStoreProvider);
  if (store == null) return const [];
  DevicePickResult result;
  try {
    result = await pick();
  } on ImportPickException catch (e) {
    if (context.mounted) {
      DanaviewToast.show(
        context,
        e.unsupported ? "This device can't pick files here." : "Couldn't open the picker. Please try again.",
        kind: DanaviewToastKind.error,
      );
    }
    return const [];
  } on Object {
    if (context.mounted) DanaviewToast.show(context, "Couldn't add to Danaview. Please try again.", kind: DanaviewToastKind.error);
    return const [];
  }
  final problem = devicePickProblem(result, kind);
  if (problem != null && context.mounted) DanaviewToast.show(context, problem, kind: DanaviewToastKind.error);
  return [for (final e in result.entries) pickerItemOfEntry(store, e)];
}

/// What went wrong with [result], said to the user, or null when every pick arrived.
String? devicePickProblem(DevicePickResult result, DevicePickKind kind) {
  if (result.rejected > 0) {
    return switch (kind) {
      DevicePickKind.photos => 'Only photos can be used here.',
      DevicePickKind.pdfs => 'Only PDFs can be used here.',
      DevicePickKind.photosAndPdfs => 'Only PDFs and photos can be used here.',
    };
  }
  if (result.failed > 0) {
    return result.failed == 1 && result.entries.isEmpty ? "Couldn't add it to Danaview." : "Couldn't add ${result.failed} to Danaview.";
  }
  return null;
}
