// OWNER: CORE-19
//
// Sub-barrel of the snapshot-history editing session (ARCH §7.3), exported by `ops.dart`:
// `EditSession` (apply, dryRun, begin/commit/cancel transactions, undo/redo/jump,
// applyPoolChange, applyPoolEdit, updateView, retainedMedia), `SessionTransaction`,
// `UndoLimits`, `HistoryEntry`, `UndoStatus`, `HistoryStep` and the media-reference helpers.

export 'edit_session.dart';
export 'package:dovo_data/history.dart' show UndoLimits, UndoStatus;

export 'history.dart';
export 'media_refs.dart';
