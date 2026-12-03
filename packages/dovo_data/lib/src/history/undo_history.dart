// One undo history for every editor: a linear list of entries with a cursor. Entries `[0, position)`
// are applied, the rest can be redone. What an entry holds is the caller's: state snapshots before
// and after a step, or an inverse and a forward command. Recording drops the redo tail; the limits
// drop the oldest entries (the newest is always kept); an entry with the same coalescing key as
// the newest one can be merged into it while nothing else was recorded or undone in between.

import 'package:meta/meta.dart';

/// What the history needs to know about an entry.
abstract interface class UndoRecord {
  /// The label the undo and redo buttons show ("Split", "Exposure", ...).
  String get label;

  /// The coalescing key of the step that made the entry, or null.
  String? get coalesceKey;

  /// When the entry last changed (the coalescing window counts from here).
  DateTime get at;

  /// Approximate retained size in bytes (0 when the caller does not count bytes).
  int get approxBytes;
}

/// History limits: at most [maxEntries] entries and about [maxApproxBytes] bytes; the oldest
/// entries are dropped first and the newest is always kept.
@immutable
final class UndoLimits {
  /// Creates limits (defaults: 200 entries, 48 MB).
  const UndoLimits({this.maxEntries = 200, this.maxApproxBytes = 48 * 1024 * 1024})
      : assert(maxEntries >= 1),
        assert(maxApproxBytes >= 0);

  /// Most entries kept.
  final int maxEntries;

  /// Most approximate bytes kept (see [UndoRecord.approxBytes]).
  final int maxApproxBytes;

  @override
  bool operator ==(Object other) =>
      other is UndoLimits && other.maxEntries == maxEntries && other.maxApproxBytes == maxApproxBytes;

  @override
  int get hashCode => Object.hash(maxEntries, maxApproxBytes);

  @override
  String toString() => 'UndoLimits($maxEntries entries, $maxApproxBytes B)';
}

/// What the undo/redo buttons and a history list show.
@immutable
final class UndoStatus {
  /// Creates a status.
  const UndoStatus({required this.position, required this.length, this.undoLabel, this.redoLabel});

  /// Empty history.
  static const UndoStatus empty = UndoStatus(position: 0, length: 0);

  /// Number of entries that can be undone (entries `[0, position)` are applied).
  final int position;

  /// Number of entries kept (undoable + redoable).
  final int length;

  /// Label of the entry undo would revert, or null.
  final String? undoLabel;

  /// Label of the entry redo would re-apply, or null.
  final String? redoLabel;

  /// Whether undo is possible.
  bool get canUndo => position > 0;

  /// Whether redo is possible.
  bool get canRedo => position < length;

  /// Number of entries redo could re-apply.
  int get redoable => length - position;

  @override
  bool operator ==(Object other) =>
      other is UndoStatus &&
      other.position == position &&
      other.length == length &&
      other.undoLabel == undoLabel &&
      other.redoLabel == redoLabel;

  @override
  int get hashCode => Object.hash(position, length, undoLabel, redoLabel);

  @override
  String toString() => 'UndoStatus($position/$length, undo: $undoLabel, redo: $redoLabel)';
}

/// A linear undo history of [E] entries with a cursor (see the file header).
final class UndoHistory<E extends UndoRecord> {
  /// Creates an empty history.
  UndoHistory({this.limits = const UndoLimits()});

  /// Entry and byte limits.
  final UndoLimits limits;

  final List<E> _entries = [];
  int _position = 0;
  int _bytes = 0;

  /// Whether the newest entry may still absorb a step with its coalescing key.
  bool _coalescing = false;

  /// The kept entries, oldest first.
  List<E> get entries => List.unmodifiable(_entries);

  /// Number of applied entries (the cursor).
  int get position => _position;

  /// Number of kept entries.
  int get length => _entries.length;

  /// The entry at [index], oldest first.
  E operator [](int index) => _entries[index];

  /// Approximate bytes held by the kept entries.
  int get approxBytes => _bytes;

  /// Whether undo is possible.
  bool get canUndo => _position > 0;

  /// Whether redo is possible.
  bool get canRedo => _position < _entries.length;

  /// The entry undo would revert, or null.
  E? get undoEntry => canUndo ? _entries[_position - 1] : null;

  /// The entry redo would re-apply, or null.
  E? get redoEntry => canRedo ? _entries[_position] : null;

  /// What the undo/redo buttons show.
  UndoStatus get status => UndoStatus(
        position: _position,
        length: _entries.length,
        undoLabel: undoEntry?.label,
        redoLabel: redoEntry?.label,
      );

  /// Labels of the newest [max] entries, newest first (redoable ones included).
  List<String> recentLabels(int max) => [for (final e in _entries.reversed.take(max < 0 ? 0 : max)) e.label];

  /// Whether a step with [key] made at [now] merges into the newest entry: the same non-null key,
  /// nothing recorded without a key, undone or redone since, and [now] within [window] of the
  /// entry's [UndoRecord.at].
  bool coalescesWith(String? key, DateTime now, Duration window) {
    if (key == null || !_coalescing || _position != _entries.length) return false;
    final top = _entries.last;
    final since = now.difference(top.at);
    return top.coalesceKey == key && !since.isNegative && since <= window;
  }

  /// Records [entry] after the cursor: drops the redo tail, appends, then drops the oldest entries
  /// past the limits.
  void push(E entry) {
    while (_entries.length > _position) {
      _bytes -= _entries.removeLast().approxBytes;
    }
    _entries.add(entry);
    _bytes += entry.approxBytes;
    while (_entries.length > 1 && (_entries.length > limits.maxEntries || _bytes > limits.maxApproxBytes)) {
      _bytes -= _entries.removeAt(0).approxBytes;
    }
    _position = _entries.length;
    _coalescing = entry.coalesceKey != null;
  }

  /// Replaces the newest entry with [merged] (a coalesced step); call only when [coalescesWith]
  /// said so. The entry stays open for further merges.
  void merge(E merged) {
    replace(_entries.length - 1, merged);
    _coalescing = true;
  }

  /// Removes the newest entry (a coalesced step that came back to where it started); call only
  /// when [coalescesWith] said so.
  void dropNewest() {
    _bytes -= _entries.removeLast().approxBytes;
    _position = _entries.length;
    _coalescing = false;
  }

  /// Rewrites the entry at [index] in place (the cursor and the limits are unchanged).
  void replace(int index, E entry) {
    _bytes += entry.approxBytes - _entries[index].approxBytes;
    _entries[index] = entry;
  }

  /// Moves [steps] entries back (negative) or forward (positive), clamped to the kept entries.
  /// Returns the entries passed, in the order they were passed (empty when nothing moved).
  List<E> jump(int steps) {
    final target = (_position + steps).clamp(0, _entries.length);
    if (target == _position) return const [];
    final passed = target < _position
        ? _entries.sublist(target, _position).reversed.toList()
        : _entries.sublist(_position, target);
    _position = target;
    _coalescing = false;
    return passed;
  }

  /// Undoes up to [steps] entries; returns them, newest first.
  List<E> undo([int steps = 1]) => jump(-steps);

  /// Redoes up to [steps] entries; returns them, oldest first.
  List<E> redo([int steps = 1]) => jump(steps);

  /// Drops every entry.
  void clear() {
    _entries.clear();
    _position = 0;
    _bytes = 0;
    _coalescing = false;
  }

  @override
  String toString() => 'UndoHistory($_position/${_entries.length}, $_bytes B)';
}
