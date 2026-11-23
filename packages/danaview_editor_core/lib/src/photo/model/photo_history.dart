// OWNER: VED-02
//
// Undo history of Still Photo Mode (BUILD_PLAN v1.2 VED-02): the v1.1 snapshot model (ARCH §7.3)
// over the recipe, in memory only. Each entry keeps the whole recipe before and after a step;
// recipes are small immutable values that share unchanged groups, so snapshots are cheap. Slider
// drags coalesce: a step with the same `coalesceKey` as the newest entry within
// [PhotoHistory.coalesceWindow] replaces that entry's `after` (one undo per drag). The history
// reuses v1.1's [HistoryPolicy] (entry limit; the byte limit does not apply to recipes) and
// [HistoryStatus] for the undo/redo buttons. `PhotoEditorController` (VED-03) owns one.

import '../../session/history.dart' show HistoryPolicy, HistoryStatus;
import 'photo_recipe.dart';

/// One step of a [PhotoHistory].
final class PhotoHistoryEntry {
  PhotoHistoryEntry._(this.label, this.before, this.after, this.coalesceKey, this.at);

  /// History label ("Exposure", "Crop", …; never user text).
  final String label;

  /// The recipe before the step.
  final PhotoRecipe before;

  /// The recipe after the step.
  PhotoRecipe after;

  /// The coalescing key of the step, or null.
  final String? coalesceKey;

  /// When the step last changed.
  DateTime at;

  @override
  String toString() => 'PhotoHistoryEntry($label${coalesceKey == null ? '' : ', key $coalesceKey'})';
}

/// Snapshot undo/redo over one recipe (see the file header).
final class PhotoHistory {
  /// Creates a history positioned at [initial].
  PhotoHistory(PhotoRecipe initial, {this.policy = const HistoryPolicy(), this.coalesceWindow = const Duration(seconds: 1), DateTime Function()? clock})
      : _current = initial,
        _clock = clock ?? DateTime.now;

  /// Entry limit (oldest entries are evicted first).
  final HistoryPolicy policy;

  /// How long after the newest step a step with the same coalescing key merges into it.
  final Duration coalesceWindow;

  final DateTime Function() _clock;
  final List<PhotoHistoryEntry> _entries = [];
  int _position = 0;
  PhotoRecipe _current;

  /// The recipe at the cursor.
  PhotoRecipe get current => _current;

  /// The entries kept, oldest first (entries `[0, status.position)` are applied).
  List<PhotoHistoryEntry> get entries => List.unmodifiable(_entries);

  /// What the undo/redo buttons show.
  HistoryStatus get status => HistoryStatus(
        position: _position,
        length: _entries.length,
        undoLabel: _position > 0 ? _entries[_position - 1].label : null,
        redoLabel: _position < _entries.length ? _entries[_position].label : null,
      );

  /// Records the step to [next] under [label]. Returns false (and records nothing) when [next]
  /// equals [current]. Discards the redo tail. Throws [ArgumentError] when [next] belongs to
  /// another recipe (different id).
  bool record(String label, PhotoRecipe next, {String? coalesceKey}) {
    if (next.id != _current.id) throw ArgumentError.value(next.id, 'next', 'belongs to another recipe');
    if (next == _current) return false;
    final now = _clock();
    if (_position < _entries.length) _entries.removeRange(_position, _entries.length);
    final last = _entries.isEmpty ? null : _entries.last;
    if (coalesceKey != null && last != null && last.coalesceKey == coalesceKey && now.difference(last.at) <= coalesceWindow) {
      last
        ..after = next
        ..at = now;
      if (last.after == last.before) {
        _entries.removeLast(); // the drag came back to where it started
      }
    } else {
      _entries.add(PhotoHistoryEntry._(label, _current, next, coalesceKey, now));
      while (_entries.length > policy.maxEntries) {
        _entries.removeAt(0);
      }
    }
    _position = _entries.length;
    _current = next;
    return true;
  }

  /// Reverts the newest applied step and returns the recipe, or null when there is nothing to undo.
  PhotoRecipe? undo() {
    if (_position == 0) return null;
    _position--;
    return _current = _entries[_position].before;
  }

  /// Re-applies the next step and returns the recipe, or null when there is nothing to redo.
  PhotoRecipe? redo() {
    if (_position == _entries.length) return null;
    final entry = _entries[_position++];
    return _current = entry.after;
  }

  /// Clears the history and positions it at [recipe] (after opening another recipe or a revert).
  void reset(PhotoRecipe recipe) {
    _entries.clear();
    _position = 0;
    _current = recipe;
  }
}
