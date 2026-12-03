// OWNER: HOM-29
//
// The items of one PDF markup session (annotate or sign) with undo / redo and the selected item:
// a history of immutable lists, capped at [PdfMarkupHistory.historyLimit] steps. Each step that
// drops the selected item also drops the selection.

import 'package:dovo_documents/pdf.dart';
import 'package:flutter/foundation.dart';

/// Items, undo / redo and selection shared by the annotate and sign models.
abstract class PdfMarkupHistory extends ChangeNotifier {
  /// Undo keeps at most this many steps.
  static const int historyLimit = 200;

  final List<List<PdfAnnotateItem>> _history = [const []];
  int _index = 0;
  String? _selectedId;

  /// The session's items, oldest first.
  List<PdfAnnotateItem> get items => _history[_index];

  /// There is something to save (or to lose).
  bool get isDirty => items.isNotEmpty;

  /// Undo is possible.
  bool get canUndo => _index > 0;

  /// Redo is possible.
  bool get canRedo => _index < _history.length - 1;

  /// The selected item's id, or null.
  String? get selectedId => _selectedId;

  /// Every step kept for undo and redo, oldest first.
  @protected
  List<List<PdfAnnotateItem>> get steps => _history;

  /// Item [id] of the current step, or null.
  @protected
  PdfAnnotateItem? itemById(String id) {
    for (final i in items) {
      if (i.id == id) return i;
    }
    return null;
  }

  /// Sets the selection without notifying (the caller notifies or commits next).
  @protected
  void selectQuietly(String? id) => _selectedId = id;

  /// Adds [next] as a new step (dropping any redo steps) and notifies.
  @protected
  void commit(List<PdfAnnotateItem> next) {
    _history.removeRange(_index + 1, _history.length);
    _history.add(List.unmodifiable(next));
    if (_history.length > historyLimit + 1) _history.removeAt(0);
    _index = _history.length - 1;
    _dropStaleSelection();
    notifyListeners();
  }

  /// Replaces the current step with [next] without adding an undo step or notifying.
  @protected
  void replaceCurrent(List<PdfAnnotateItem> next) => _history[_index] = List.unmodifiable(next);

  /// Removes item [id] (one undo step); false when it isn't there.
  bool remove(String id) {
    if (itemById(id) == null) return false;
    commit([
      for (final i in items)
        if (i.id != id) i,
    ]);
    return true;
  }

  /// Selects item [id] (null or an unknown id deselects).
  void select(String? id) {
    final next = id != null && itemById(id) != null ? id : null;
    if (next == _selectedId) return;
    _selectedId = next;
    notifyListeners();
  }

  /// Steps back.
  void undo() {
    if (!canUndo) return;
    _index--;
    _dropStaleSelection();
    notifyListeners();
  }

  /// Steps forward again.
  void redo() {
    if (!canRedo) return;
    _index++;
    _dropStaleSelection();
    notifyListeners();
  }

  void _dropStaleSelection() {
    if (_selectedId != null && itemById(_selectedId!) == null) _selectedId = null;
  }
}
