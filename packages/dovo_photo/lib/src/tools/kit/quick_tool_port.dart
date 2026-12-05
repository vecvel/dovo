// What the photo tools need from the library and the app's file flows, as a port the app shell
// fills (ENGINE_TODO §7.2: a media package never imports the app shell): the photo picker (the
// library's, with "From Photos" and "From Files"), saving into the Dovo library, getting files out
// (Save to Photos, Save to Files, share), opening saved photos and the library's thumbnails.
// Without a port the tools pick nothing and save nowhere (widget tests fill a fake one).

import 'dart:typed_data';

import 'package:dovo_library/core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'quick_tool.dart';
import 'quick_tool_input.dart';

/// What a tool's picker offers.
enum QuickToolAccepts {
  /// Photos.
  photos,

  /// PDFs (a tool that makes photos from PDF pages).
  pdfs,
}

/// Picks photos (or PDFs) for a tool: from the library, the photo library or Files (device picks
/// arrive imported into the library). [multiple] allows several, at least [min]; empty when
/// cancelled.
typedef QuickToolPicker = Future<List<QuickToolInput>> Function(
  BuildContext context, {
  required String title,
  required bool multiple,
  int min,
  QuickToolAccepts accepts,
});

/// A new file to save into the library: [path] (moved in), shown as [name], into [folder] (null:
/// the library root).
typedef QuickLibraryItem = ({String path, String name, String mime, FolderId? folder});

/// Saves [items] into the library, a name clash keeping both; each item's entry, or null where it
/// failed.
typedef QuickToolLibrarySave = Future<List<FileEntry?>> Function(List<QuickLibraryItem> items);

/// Opens saved library photos (the photo viewer on [entries]).
typedef QuickToolOpener = Future<void> Function(BuildContext context, List<FileEntry> entries);

/// A square thumbnail of [input], [size] points.
typedef QuickToolThumbnail = Widget Function(QuickToolInput input, {required double size});

/// Runs [tool], one the app shell runs (Rotate photo, Photos to PDF), on [inputs] already chosen:
/// the flow Editor › Photo runs once its picker is done.
typedef QuickShellToolRun = Future<void> Function(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs);

/// The library and file flows the photo tools use; a null one hides what needs it.
@immutable
final class QuickToolsPort {
  /// A port.
  const QuickToolsPort({
    this.pick,
    this.saveToLibrary,
    this.fileOut,
    this.openSaved,
    this.thumbnail,
    this.shellTools = const [],
    this.runShellTool,
  });

  /// The picker ("Add photos", "Change photo").
  final QuickToolPicker? pick;

  /// Saving into the Dovo library.
  final QuickToolLibrarySave? saveToLibrary;

  /// Save to Photos, Save to Files (or Downloads) and share.
  final FileOutPort? fileOut;

  /// Opens saved library photos from the result sheet.
  final QuickToolOpener? openSaved;

  /// The library's thumbnails (a neutral tile without).
  final QuickToolThumbnail? thumbnail;

  /// The tools without a screen of their own that the app shell runs on photos already chosen
  /// (Rotate photo, Photos to PDF), where it can; the Photo tools sheet lists them too.
  final List<QuickToolDefinition> shellTools;

  /// Runs one of [shellTools]; null offers none of them.
  final QuickShellToolRun? runShellTool;
}

/// The photo tools' port; the app shell overrides it.
final quickToolsPortProvider = Provider<QuickToolsPort>((ref) => const QuickToolsPort(), name: 'quickToolsPortProvider');

/// Saves [items] through [imports] (moving each file in, a name clash keeping both); each item's
/// entry, or null where its import failed. The app shell's [QuickToolsPort.saveToLibrary].
Future<List<FileEntry?>> importQuickToolOutputs(ImportService imports, List<QuickLibraryItem> items) async {
  final ids = [
    for (final item in items)
      imports.enqueue(
        ImportSource.file(item.path, displayName: item.name, mime: item.mime, stagedCopy: true),
        target: item.folder,
        duplicates: DuplicatePolicy.keepBoth,
      ),
  ];
  return [
    for (final id in ids)
      await imports.result(id).then<FileEntry?>(
            (item) => item.state == ImportItemState.done ? item.entry : null,
            onError: (Object _) => null,
          ),
  ];
}

/// A PDF opened for a tool that makes photos of its pages: a handle for the other calls and each
/// page's size in points as shown (rotation applied).
@immutable
final class QuickPdfDocument {
  /// A document; [locked] when a password is needed (it then has no pages).
  const QuickPdfDocument({required this.handle, required this.pageSizes, this.locked = false});

  /// The handle, valid until [QuickPdfPages.close].
  final int handle;

  /// Each page's width and height in points, as shown.
  final List<(double, double)> pageSizes;

  /// A password is needed.
  final bool locked;

  /// Its pages.
  int get pageCount => pageSizes.length;
}

/// The pages of PDFs drawn as pictures, from the system's PDF engine; the app shell supplies it.
/// Every call throws an [Exception] when the file can't be read.
abstract interface class QuickPdfPages {
  /// Opens [path] read-only.
  Future<QuickPdfDocument> open(String path);

  /// Page [page] (from 0) of [handle] drawn into at most [maxWidth] x [maxHeight] pixels, as PNG.
  Future<Uint8List> render(int handle, int page, {required int maxWidth, required int maxHeight});

  /// Releases [handle].
  Future<void> close(int handle);
}

/// The PDF pages of this device, or null (tools that take PDFs are not offered).
final quickPdfPagesProvider = Provider<QuickPdfPages?>((ref) => null, name: 'quickPdfPagesProvider');
