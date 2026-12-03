// OWNER: VED-02
//
// Undo history of Still Photo Mode (BUILD_PLAN v1.2 VED-02): the shared snapshot history of
// package:dovo_data/history.dart over the recipe, in memory only. Recipes are small immutable values
// that share unchanged groups, so snapshots are cheap. Slider drags coalesce: a step with the same
// `coalesceKey` as the newest entry within `coalesceWindow` replaces that entry's `after` (one undo
// per drag). Limits are v1.1's [HistoryPolicy] (entry limit; recipes count no bytes).
// `PhotoEditorController` (VED-03) owns one.

import 'package:dovo_data/history.dart';

import '../../session/history.dart' show HistoryPolicy;
import 'photo_recipe.dart';

/// One step of a [PhotoHistory].
typedef PhotoHistoryEntry = UndoStep<PhotoRecipe>;

/// Snapshot undo/redo over one recipe (see the file header).
final class PhotoHistory extends SnapshotHistory<PhotoRecipe> {
  /// Creates a history positioned at [initial].
  PhotoHistory(super.initial, {HistoryPolicy policy = const HistoryPolicy(), super.coalesceWindow, super.clock})
      : super(limits: policy);

  /// Entry limit (oldest entries are evicted first).
  HistoryPolicy get policy => limits;

  /// Records the step to [next] under [label]. Returns false (and records nothing) when [next]
  /// equals [current]. Discards the redo tail. Throws [ArgumentError] when [next] belongs to
  /// another recipe (different id).
  @override
  bool record(String label, PhotoRecipe next, {String? coalesceKey}) {
    if (next.id != current.id) throw ArgumentError.value(next.id, 'next', 'belongs to another recipe');
    return super.record(label, next, coalesceKey: coalesceKey);
  }
}
