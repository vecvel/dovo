import 'package:dovo_data/history.dart';
import 'package:test/test.dart';

final class _Entry implements UndoRecord {
  _Entry(this.label, {this.coalesceKey, DateTime? at, this.approxBytes = 0}) : at = at ?? DateTime.utc(2026);

  @override
  final String label;
  @override
  final String? coalesceKey;
  @override
  final DateTime at;
  @override
  final int approxBytes;
}

DateTime _t(int ms) => DateTime.utc(2026).add(Duration(milliseconds: ms));

void main() {
  group('UndoHistory', () {
    test('push, undo, redo and the status', () {
      final h = UndoHistory<_Entry>();
      expect(h.status, UndoStatus.empty);
      h
        ..push(_Entry('a'))
        ..push(_Entry('b'));
      expect(h.status, const UndoStatus(position: 2, length: 2, undoLabel: 'b'));
      expect([for (final e in h.undo()) e.label], ['b']);
      expect(h.status, const UndoStatus(position: 1, length: 2, undoLabel: 'a', redoLabel: 'b'));
      expect(h.status.redoable, 1);
      expect([for (final e in h.redo()) e.label], ['b']);
      expect(h.redo(), isEmpty);
      expect(h.canRedo, isFalse);
    });

    test('multi-step jumps clamp and return entries in the order passed', () {
      final h = UndoHistory<_Entry>();
      for (final l in ['a', 'b', 'c', 'd']) {
        h.push(_Entry(l));
      }
      expect([for (final e in h.undo(3)) e.label], ['d', 'c', 'b']);
      expect([for (final e in h.jump(-9)) e.label], ['a']);
      expect(h.jump(-1), isEmpty);
      expect([for (final e in h.redo(2)) e.label], ['a', 'b']);
      expect([for (final e in h.jump(9)) e.label], ['c', 'd']);
      expect(h.jump(0), isEmpty);
    });

    test('recording after an undo drops the redo tail and its bytes', () {
      final h = UndoHistory<_Entry>()
        ..push(_Entry('a', approxBytes: 10))
        ..push(_Entry('b', approxBytes: 20))
        ..undo()
        ..push(_Entry('c', approxBytes: 5));
      expect([for (final e in h.entries) e.label], ['a', 'c']);
      expect(h.approxBytes, 15);
      expect(h.recentLabels(5), ['c', 'a']);
      expect(h.recentLabels(-1), isEmpty);
    });

    test('limits drop the oldest entries and always keep the newest', () {
      final byCount = UndoHistory<_Entry>(limits: const UndoLimits(maxEntries: 2));
      for (final l in ['a', 'b', 'c']) {
        byCount.push(_Entry(l));
      }
      expect([for (final e in byCount.entries) e.label], ['b', 'c']);
      expect(byCount.position, 2);

      final byBytes = UndoHistory<_Entry>(limits: const UndoLimits(maxApproxBytes: 25));
      for (final l in ['a', 'b', 'c']) {
        byBytes.push(_Entry(l, approxBytes: 10));
      }
      expect([for (final e in byBytes.entries) e.label], ['b', 'c']);
      expect(byBytes.approxBytes, 20);
      byBytes.push(_Entry('huge', approxBytes: 100));
      expect([for (final e in byBytes.entries) e.label], ['huge']);
      expect(byBytes.approxBytes, 100);
    });

    test('coalescing: same key, within the window, nothing undone or recorded since', () {
      const w = Duration(seconds: 1);
      final h = UndoHistory<_Entry>()..push(_Entry('Type', coalesceKey: 'k', at: _t(0)));
      expect(h.coalescesWith('k', _t(1000), w), isTrue);
      expect(h.coalescesWith('k', _t(1001), w), isFalse);
      expect(h.coalescesWith('k', _t(-1), w), isFalse, reason: 'a clock that went back');
      expect(h.coalescesWith('other', _t(10), w), isFalse);
      expect(h.coalescesWith(null, _t(10), w), isFalse);

      h.merge(_Entry('Type', coalesceKey: 'k', at: _t(900), approxBytes: 7));
      expect(h.length, 1);
      expect(h.approxBytes, 7);
      expect(h.coalescesWith('k', _t(1800), w), isTrue, reason: 'the window counts from the last change');

      h
        ..undo()
        ..redo();
      expect(h.coalescesWith('k', _t(1000), w), isFalse, reason: 'undo closes the entry');

      h
        ..push(_Entry('Type', coalesceKey: 'k', at: _t(0)))
        ..push(_Entry('Split', at: _t(0)));
      expect(h.coalescesWith('k', _t(10), w), isFalse);
    });

    test('dropNewest, replace and clear', () {
      final h = UndoHistory<_Entry>()
        ..push(_Entry('a', approxBytes: 1))
        ..push(_Entry('b', coalesceKey: 'k', approxBytes: 2));
      h.dropNewest();
      expect(h.status, const UndoStatus(position: 1, length: 1, undoLabel: 'a'));
      expect(h.approxBytes, 1);
      h.replace(0, _Entry('a2', approxBytes: 4));
      expect(h[0].label, 'a2');
      expect(h.approxBytes, 4);
      h.clear();
      expect(h.status, UndoStatus.empty);
      expect(h.approxBytes, 0);
    });
  });

  group('SnapshotHistory', () {
    test('records, undoes and redoes states; equal states record nothing', () {
      final h = SnapshotHistory<int>(0);
      expect(h.record('one', 0), isFalse);
      expect(h.record('one', 1), isTrue);
      expect(h.record('two', 2), isTrue);
      expect(h.states, [0, 1, 2]);
      expect(h.undo(), 1);
      expect(h.current, 1);
      expect(h.status.redoLabel, 'two');
      expect(h.redo(), 2);
      expect(h.redo(), isNull);
      expect(h.undo(), 1);
      expect(h.undo(), 0);
      expect(h.undo(), isNull);
    });

    test('a drag coalesces into one step and is dropped when it comes back to its start', () {
      var now = _t(0);
      final h = SnapshotHistory<int>(0, clock: () => now);
      h.record('Exposure', 1, coalesceKey: 'exposure');
      now = _t(500);
      h.record('Exposure', 2, coalesceKey: 'exposure');
      expect(h.entries, hasLength(1));
      expect((h.entries.single.before, h.entries.single.after), (0, 2));
      now = _t(1400);
      h.record('Exposure', 3, coalesceKey: 'exposure');
      expect(h.entries, hasLength(1), reason: 'within the window of the last change');
      now = _t(1500);
      h.record('Exposure', 0, coalesceKey: 'exposure');
      expect(h.entries, isEmpty);
      expect(h.current, 0);
      now = _t(5000);
      h
        ..record('Exposure', 1, coalesceKey: 'exposure')
        ..record('Exposure', 2, coalesceKey: 'exposure');
      now = _t(9000);
      h.record('Exposure', 3, coalesceKey: 'exposure');
      expect(h.entries, hasLength(2), reason: 'outside the window');
    });

    test('replaceCurrent rewrites the state at the cursor for both neighbouring steps', () {
      final h = SnapshotHistory<String>('a')
        ..record('', 'b')
        ..record('', 'c')
        ..undo()
        ..replaceCurrent('B');
      expect(h.current, 'B');
      expect(h.states, ['a', 'B', 'c']);
      expect(h.redo(), 'c');
      expect(h.undo(), 'B');
      expect(h.undo(), 'a');
      expect(h.redo(), 'B');

      final empty = SnapshotHistory<String>('a')..replaceCurrent('z');
      expect(empty.states, ['z']);
    });

    test('the step limit keeps the newest steps', () {
      final h = SnapshotHistory<int>(0, limits: const UndoLimits(maxEntries: 3));
      for (var i = 1; i <= 5; i++) {
        h.record('', i);
      }
      expect(h.states, [2, 3, 4, 5]);
      var steps = 0;
      while (h.undo() != null) {
        steps++;
      }
      expect(steps, 3);
      expect(h.current, 2);
    });

    test('reset clears the steps', () {
      final h = SnapshotHistory<int>(0)
        ..record('', 1)
        ..reset(7);
      expect(h.current, 7);
      expect(h.status, UndoStatus.empty);
      expect(h.states, [7]);
    });
  });
}
