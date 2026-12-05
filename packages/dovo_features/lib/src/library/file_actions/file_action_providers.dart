// OWNER: HOM-22
// EXTENDED: HOM-28 (the PDF page tools' single-file handler, [pdfPageToolsHandlerProvider], and the
// labels of "Organise pages" and "Merge with…".)
// EXTENDED: HOM-30 (the "Sign…" handler, [signPdfHandlerProvider], with its label, icon and id.)
//
// Providers of the file actions (ARCH v1.2 V2-117, V2-118; BUILD_PLAN HOM-22): the library-side
// actions over the open store (null while no store is open), the
// getting-files-out port (the native plugin on iOS, macOS and Android; the app root overrides it
// with a [DesktopFileOut] on Windows and Linux) and the optional "Merge into PDF" handler that
// HOM-28 supplies through the app root (INT-103), and the "Compress…" handler of HOM-31. Labels and icons of every action live here too,
// so the single-file menu and the multi-select bar say the same thing. The MP4 rewrap port (NAT-02)
// behind Save as MP4 and Save to Photos is dovo_data's; the app root fills its provider here.

import 'package:dovo_data/files.dart' show MediaRewrapPort;
import 'package:dovo_library/core.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../files/library_store_providers.dart';
import 'file_out_ports.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// The file-out platform of [platform].
FileOutPlatform fileOutPlatformOf(TargetPlatform platform) => switch (platform) {
      TargetPlatform.iOS => FileOutPlatform.iOS,
      TargetPlatform.android => FileOutPlatform.android,
      TargetPlatform.macOS => FileOutPlatform.macOS,
      TargetPlatform.windows => FileOutPlatform.windows,
      TargetPlatform.linux || TargetPlatform.fuchsia => FileOutPlatform.linux,
    };

/// The MP4 rewrap port of Save as MP4 and Save to Photos, or null where there is none.
final mediaRewrapPortProvider = Provider<MediaRewrapPort?>((ref) => null);

/// The library-side file actions, or null without a library store.
final libraryFileActionsProvider = Provider<LibraryFileActions?>((ref) {
  final store = ref.watch(libraryStoreProvider);
  return store == null ? null : LibraryFileActions(store);
});

/// Getting files out: the native plugin on iOS, macOS and Android; null on Windows and Linux until
/// the app root overrides it with a [DesktopFileOut] over its save dialog.
final fileOutPortProvider = Provider<FileOutPort?>((ref) {
  final platform = fileOutPlatformOf(defaultTargetPlatform);
  return switch (platform) {
    FileOutPlatform.iOS || FileOutPlatform.android || FileOutPlatform.macOS => NativeFileOut(platform),
    FileOutPlatform.windows || FileOutPlatform.linux => null,
  };
});

/// Merges PDFs and photos into a new PDF (HOM-28, wired by the app root); null hides the action.
typedef MergeIntoPdfHandler = Future<void> Function(BuildContext context, List<MediaItem> items);

/// The "Merge into PDF" handler, or null (the action is hidden).
final mergeIntoPdfHandlerProvider = Provider<MergeIntoPdfHandler?>((ref) => null);

/// Opens a PDF's page tools from its file menu (HOM-28, wired by the app root): [action] is
/// [FileAction.organisePages] or [FileAction.mergeWith].
typedef PdfPageToolsHandler = Future<void> Function(BuildContext context, FileAction action, MediaItem item);

/// The PDF page tools handler, or null (the actions are hidden).
final pdfPageToolsHandlerProvider = Provider<PdfPageToolsHandler?>((ref) => null);

/// Compresses one PDF into a new file (HOM-31, wired by the app root).
typedef CompressPdfHandler = Future<void> Function(BuildContext context, MediaItem item);

/// The "Compress…" handler, or null (the action is hidden).
final compressPdfHandlerProvider = Provider<CompressPdfHandler?>((ref) => null);

/// Opens one PDF in the viewer's sign mode (HOM-30, wired by the app root where the platform
/// reports the sign tool).
typedef SignPdfHandler = Future<void> Function(BuildContext context, MediaItem item);

/// The "Sign…" handler, or null (the action is hidden).
final signPdfHandlerProvider = Provider<SignPdfHandler?>((ref) => null);

/// Opens PDF to photos on one PDF (wired by the app root where the photo tool is offered).
typedef PdfToPhotosHandler = Future<void> Function(BuildContext context, MediaItem item);

/// The "Save pages as photos" handler, or null (the action is hidden).
final pdfToPhotosHandlerProvider = Provider<PdfToPhotosHandler?>((ref) => null);

/// The label of [action]; [capabilities] names the save action, [favourite] says whether the
/// single item is starred already, [group] picks the short multi-select labels.
String fileActionLabel(FileAction action, {FileOutCapabilities? capabilities, bool favourite = false, bool group = false}) =>
    switch (action) {
      FileAction.share => 'Share',
      FileAction.copyTo => group ? 'Copy' : 'Copy to…',
      FileAction.moveTo => group ? 'Move' : 'Move to…',
      FileAction.rename => 'Rename',
      FileAction.info => 'File info',
      FileAction.openIn => 'Open in another app',
      FileAction.favourite => group ? 'Favourite' : (favourite ? 'Remove from favourites' : 'Add to favourites'),
      FileAction.saveOut => (capabilities ?? FileOutCapabilities.of(fileOutPlatformOf(defaultTargetPlatform))).saveLabel,
      FileAction.saveToPhotos => 'Save to Photos',
      FileAction.saveAsMp4 => 'Save as MP4',
      FileAction.mergeIntoPdf => 'Merge into PDF',
      FileAction.organisePages => 'Organise pages',
      FileAction.mergeWith => 'Merge with…',
      FileAction.compressPdf => 'Compress…',
      FileAction.signPdf => 'Sign…',
      FileAction.pdfToPhotos => 'Save pages as photos',
      FileAction.delete => 'Delete',
    };

/// The icon of [action].
IconData fileActionIcon(FileAction action, {bool favourite = false}) => switch (action) {
      FileAction.share => DovoIcons.share,
      FileAction.copyTo => DovoIcons.copy,
      FileAction.moveTo => DovoIcons.move,
      FileAction.rename => DovoIcons.edit,
      FileAction.info => DovoIcons.info,
      FileAction.openIn => DovoIcons.openExternal,
      FileAction.favourite => favourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
      FileAction.saveOut => DovoIcons.export,
      FileAction.saveToPhotos => DovoIcons.photoAdd,
      FileAction.saveAsMp4 => DovoIcons.video,
      FileAction.mergeIntoPdf => DovoIcons.pdf,
      FileAction.organisePages => DovoIcons.organise,
      FileAction.mergeWith => DovoIcons.merge,
      FileAction.compressPdf => DovoIcons.compress,
      FileAction.signPdf => DovoIcons.sign,
      FileAction.pdfToPhotos => DovoIcons.pdfToPhotos,
      FileAction.delete => DovoIcons.delete,
    };

/// The stable id of [action] in keys and tests (`file-share`, `file-move-to`, …).
String fileActionId(FileAction action) => switch (action) {
      FileAction.share => 'file-share',
      FileAction.copyTo => 'file-copy-to',
      FileAction.moveTo => 'file-move-to',
      FileAction.rename => 'file-rename',
      FileAction.info => 'file-info',
      FileAction.openIn => 'file-open-in',
      FileAction.favourite => 'file-favourite',
      FileAction.saveOut => 'file-save-out',
      FileAction.saveToPhotos => 'file-save-photos',
      FileAction.saveAsMp4 => 'file-save-mp4',
      FileAction.mergeIntoPdf => 'file-merge-pdf',
      FileAction.organisePages => 'file-organise-pages',
      FileAction.mergeWith => 'file-merge-with',
      FileAction.compressPdf => 'file-compress-pdf',
      FileAction.signPdf => 'file-sign-pdf',
      FileAction.pdfToPhotos => 'file-pdf-to-photos',
      FileAction.delete => 'file-delete',
    };
