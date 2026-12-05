// Where a photo tool's results go: the Dovo library (next to the original photo), Photos, Files
// (Downloads on Android) or the share sheet. The files a run made are handed over and the result
// says how many arrived. Originals are never written. Pure Dart; nothing is logged.

import 'package:dovo_library/core.dart';
import 'package:meta/meta.dart';

import 'quick_tool_input.dart';
import 'quick_tool_port.dart';
import 'quick_tool_run.dart';

/// Where results are saved.
enum QuickSaveTarget {
  /// The Dovo library, next to each original (the library root for photos from elsewhere).
  dovo,

  /// The system photo library.
  photos,

  /// Files (Downloads on Android, the save dialog on desktops).
  files,

  /// The share sheet.
  share,
}

/// The targets [port] offers, in chip order.
List<QuickSaveTarget> quickSaveTargets(QuickToolsPort port) {
  final out = port.fileOut?.capabilities;
  return [
    if (port.saveToLibrary != null) QuickSaveTarget.dovo,
    if (out != null && out.canSaveToPhotos) QuickSaveTarget.photos,
    if (out?.primarySaveTarget != null) QuickSaveTarget.files,
    if (out != null && out.canShare) QuickSaveTarget.share,
  ];
}

/// The chip label of [target] with [port]'s platform ("Downloads" on Android).
String quickSaveTargetLabel(QuickSaveTarget target, QuickToolsPort port) => switch (target) {
      QuickSaveTarget.dovo => 'Dovo',
      QuickSaveTarget.photos => 'Photos',
      QuickSaveTarget.files => port.fileOut?.capabilities.primarySaveTarget == SaveOutTarget.downloads ? 'Downloads' : 'Files',
      QuickSaveTarget.share => 'Share',
    };

/// What saving did.
@immutable
final class QuickSaveOutcome {
  /// [saved] files arrived at [target], [failed] didn't; [entries] are the library's new files.
  const QuickSaveOutcome({
    required this.target,
    this.saved = 0,
    this.failed = 0,
    this.cancelled = false,
    this.denied = false,
    this.entries = const [],
  });

  /// Where they went.
  final QuickSaveTarget target;

  /// Files saved (or shared).
  final int saved;

  /// Files that couldn't be saved.
  final int failed;

  /// The user closed the save dialog or the share sheet without saving.
  final bool cancelled;

  /// The system refused (Photos access).
  final bool denied;

  /// The new library files (target [QuickSaveTarget.dovo]).
  final List<FileEntry> entries;
}

/// Hands [outputs] (made from [photos]) to [target] through [port].
Future<QuickSaveOutcome> saveQuickToolOutputs(
  QuickToolsPort port,
  List<QuickToolOutput> outputs,
  List<QuickToolInput> photos,
  QuickSaveTarget target,
) async {
  if (outputs.isEmpty) return QuickSaveOutcome(target: target);
  switch (target) {
    case QuickSaveTarget.dovo:
      final save = port.saveToLibrary;
      if (save == null) return QuickSaveOutcome(target: target, failed: outputs.length);
      final entries = await save([
        for (final o in outputs)
          (path: o.path, name: o.name, mime: o.mime, folder: o.inputs.isEmpty ? null : photos[o.inputs.first].folderId),
      ]);
      final saved = entries.whereType<FileEntry>().toList(growable: false);
      return QuickSaveOutcome(target: target, saved: saved.length, failed: outputs.length - saved.length, entries: saved);
    case QuickSaveTarget.photos || QuickSaveTarget.files:
      final out = port.fileOut;
      final where = target == QuickSaveTarget.photos ? SaveOutTarget.photos : out?.capabilities.primarySaveTarget;
      if (out == null || where == null) return QuickSaveOutcome(target: target, failed: outputs.length);
      try {
        final result = await out.saveOut(_files(outputs), where);
        if (result.cancelled) return QuickSaveOutcome(target: target, cancelled: true);
        return QuickSaveOutcome(target: target, saved: result.saved, failed: result.failed);
      } on FileOutException catch (e) {
        return QuickSaveOutcome(target: target, failed: outputs.length, denied: e.error == FileOutError.denied);
      }
    case QuickSaveTarget.share:
      final out = port.fileOut;
      if (out == null) return QuickSaveOutcome(target: target, failed: outputs.length);
      try {
        final result = await out.share(_files(outputs));
        return result.completed
            ? QuickSaveOutcome(target: target, saved: outputs.length)
            : QuickSaveOutcome(target: target, cancelled: true);
      } on FileOutException {
        return QuickSaveOutcome(target: target, failed: outputs.length);
      }
  }
}

List<OutFile> _files(List<QuickToolOutput> outputs) => [
      for (final o in outputs) OutFile(path: o.path, displayName: o.name, mime: o.mime),
    ];
