// Undo over immutable states: each step keeps the state before and after it, and the history
// keeps the state at the cursor. Steps with the same coalescing key merge (one undo per slider
// drag); a merged step that comes back to its start is dropped.

import 'package:meta/meta.dart';

import 'undo_history.dart';

/// One step of a [SnapshotHistory]: the state [before] and [after] it.
@immutable
final class UndoStep<S> implements UndoRecord {
  /// Creates a step.
  const UndoStep({required this.label, required this.before, required this.after, required this.at, this.coalesceKey});

  @override
  final String label;

  /// The state before the step (restored by undo).
  final S before;

  /// The state after the step (restored by redo).
  final S after;

  @override
  final String? coalesceKey;

  @override
  final DateTime at;

  @override
  int get approxBytes => 0;

  UndoStep<S> _between(S before, S after, DateTime at) =>
      UndoStep(label: label, before: before, after: after, at: at, coalesceKey: coalesceKey);

  @override
  String toString() => 'UndoStep($label${coalesceKey == null ? '' : ', key $coalesceKey'})';
}

/// Snapshot undo/redo over one state (see the file header).
class SnapshotHistory<S> {
  /// Creates a history positioned at [initial].
  SnapshotHistory(
    S initial, {
    UndoLimits limits = const UndoLimits(),
    this.coalesceWindow = const Duration(seconds: 1),
    DateTime Function()? clock,
  })  : _current = initial,
        _clock = clock ?? DateTime.now,
        _history = UndoHistory(limits: limits);

  /// How long after the newest step a step with the same coalescing key merges into it.
  final Duration coalesceWindow;

  final DateTime Function() _clock;
  final UndoHistory<UndoStep<S>> _history;
  S _current;

  /// The state at the cursor.
  S get current => _current;

  /// Entry limit (oldest steps are dropped first).
  UndoLimits get limits => _history.limits;

  /// The steps kept, oldest first (steps `[0, status.position)` are applied).
  List<UndoStep<S>> get entries => _history.entries;

  /// Every state kept, oldest first: the first step's before, then each step's after.
  List<S> get states {
    final h = _history;
    return [h.length == 0 ? _current : h[0].before, for (var i = 0; i < h.length; i++) h[i].after];
  }

  /// What the undo/redo buttons show.
  UndoStatus get status => _history.status;

  /// Whether undo is possible.
  bool get canUndo => _history.canUndo;

  /// Whether redo is possible.
  bool get canRedo => _history.canRedo;

  /// Records the step to [next] under [label]. Returns false (and records nothing) when [next]
  /// equals [current]. Drops the redo tail.
  bool record(String label, S next, {String? coalesceKey}) {
    if (next == _current) return false;
    final now = _clock();
    if (_history.coalescesWith(coalesceKey, now, coalesceWindow)) {
      final top = _history[_history.length - 1];
      if (top.before == next) {
        _history.dropNewest();
      } else {
        _history.merge(top._between(top.before, next, now));
      }
    } else {
      _history.push(UndoStep(label: label, before: _current, after: next, at: now, coalesceKey: coalesceKey));
    }
    _current = next;
    return true;
  }

  /// Reverts the newest applied step and returns the state, or null when there is nothing to undo.
  S? undo() {
    final passed = _history.undo();
    return passed.isEmpty ? null : _current = passed.single.before;
  }

  /// Re-applies the next step and returns the state, or null when there is nothing to redo.
  S? redo() {
    final passed = _history.redo();
    return passed.isEmpty ? null : _current = passed.single.after;
  }

  /// Replaces the state at the cursor without recording a step (the steps around it follow).
  void replaceCurrent(S state) {
    final h = _history;
    final i = h.position;
    if (i > 0) h.replace(i - 1, h[i - 1]._between(h[i - 1].before, state, h[i - 1].at));
    if (i < h.length) h.replace(i, h[i]._between(state, h[i].after, h[i].at));
    _current = state;
  }

  /// Clears the history and positions it at [state].
  void reset(S state) {
    _history.clear();
    _current = state;
  }
}
