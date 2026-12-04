// OWNER: AIS-17
//
// The state of the transcript view (AI_STUDIO_PLAN §4.3 U11), outside Riverpod and the widget tree
// so the playhead can move the current line without rebuilding the view:
//
// * [TranscriptController.current] (a `ValueListenable`) is the index of the cue under the playhead;
//   only the rows listen to it. [TranscriptController.onPlayhead] returns the row to scroll to when
//   the view should follow (playing, following, and the current line changed).
// * Following: on by default; scrolling by hand pauses it ([pauseFollow]); the Follow chip resumes
//   it ([resumeFollow]).
// * Find: a case-insensitive query over the cues' text; [matches] (cue indices), the active match
//   and next/previous with wrap-around.
// * Line selection (long-press or Shift-click): a set of cue ids with toggle and Shift-extend.
// * The cue being edited (one rich editor at a time) and the cursor it opens at.

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show TextRange;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

/// The index of the cue of [cues] (sorted, disjoint) that contains [t], or null.
int? cueIndexAt(List<SubtitleCue> cues, TimeUs t) {
  var lo = 0;
  var hi = cues.length - 1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    final c = cues[mid];
    if (t < c.start) {
      hi = mid - 1;
    } else if (t >= c.end) {
      lo = mid + 1;
    } else {
      return mid;
    }
  }
  return null;
}

/// The transcript view's state (see the file header).
class TranscriptController extends ChangeNotifier {
  List<SubtitleCue> _cues = const [];
  final ValueNotifier<int?> _current = ValueNotifier<int?>(null);
  final ValueNotifier<bool> _following = ValueNotifier<bool>(true);

  String _query = '';
  List<int> _matches = const [];
  int _match = -1;

  final Set<ItemId> _selected = <ItemId>{};
  bool _selecting = false;
  ItemId? _anchor;

  ItemId? _editing;
  int? _editCursor;

  /// The cues shown (sorted by start).
  List<SubtitleCue> get cues => _cues;

  /// The index of the cue under the playhead, or null.
  ValueListenable<int?> get current => _current;

  /// Whether the view follows the playhead while playing.
  ValueListenable<bool> get following => _following;

  /// The find query.
  String get query => _query;

  /// The cue indices whose text matches [query] (in order).
  List<int> get matches => _matches;

  /// The position of the active match in [matches], or -1.
  int get activeMatch => _match;

  /// The cue index of the active match, or null.
  int? get activeMatchIndex => _match < 0 || _match >= _matches.length ? null : _matches[_match];

  /// Whether line selection is on.
  bool get selecting => _selecting;

  /// The selected lines.
  Set<ItemId> get selected => Set.unmodifiable(_selected);

  /// The cue being edited, or null.
  ItemId? get editing => _editing;

  /// The UTF-16 offset the editor opens at (null: the end), consumed by the editor.
  int? takeEditCursor() {
    final c = _editCursor;
    _editCursor = null;
    return c;
  }

  /// Sets the cues; keeps the current line, matches, selection and editing consistent with them.
  /// [playhead] places the current line.
  void setCues(List<SubtitleCue> cues, {TimeUs? playhead}) {
    if (identical(cues, _cues)) return;
    _cues = cues;
    if (playhead != null) _current.value = cueIndexAt(cues, playhead);
    final ids = {for (final c in cues) c.id};
    _selected.removeWhere((id) => !ids.contains(id));
    if (_selected.isEmpty) _selecting = false;
    if (_editing != null && !ids.contains(_editing)) _editing = null;
    _rematch(keepActive: true);
    notifyListeners();
  }

  /// Moves the current line to the cue under [t]; returns the row to scroll to when the view should
  /// follow it ([playing] and following, and the line changed), else null.
  int? onPlayhead(TimeUs t, {required bool playing}) {
    final index = cueIndexAt(_cues, t);
    if (index == _current.value) return null;
    _current.value = index;
    return playing && _following.value ? index : null;
  }

  /// Pauses following (the user scrolled by hand).
  void pauseFollow() => _following.value = false;

  /// Resumes following; returns the row to scroll to (the current line), or null.
  int? resumeFollow() {
    _following.value = true;
    return _current.value;
  }

  // ---- Find -------------------------------------------------------------------------------------

  /// Sets the find query; returns the first match at or after the current line (or the first
  /// match), or null.
  int? setQuery(String query) {
    final q = query.trim();
    if (q == _query) return activeMatchIndex;
    _query = q;
    _rematch(keepActive: false);
    if (_matches.isNotEmpty) {
      final from = _current.value ?? 0;
      final at = _matches.indexWhere((i) => i >= from);
      _match = at < 0 ? 0 : at;
    }
    notifyListeners();
    return activeMatchIndex;
  }

  /// Moves to the next match (wrapping); returns its cue index, or null.
  int? nextMatch() => _step(1);

  /// Moves to the previous match (wrapping); returns its cue index, or null.
  int? previousMatch() => _step(-1);

  int? _step(int d) {
    if (_matches.isEmpty) return null;
    _match = ((_match < 0 ? (d > 0 ? -1 : 0) : _match) + d) % _matches.length;
    notifyListeners();
    return activeMatchIndex;
  }

  void _rematch({required bool keepActive}) {
    final previous = activeMatchIndex;
    if (_query.isEmpty) {
      _matches = const [];
      _match = -1;
      return;
    }
    final q = _query.toLowerCase();
    _matches = [
      for (var i = 0; i < _cues.length; i++)
        if (_cues[i].text.toLowerCase().contains(q)) i,
    ];
    if (_matches.isEmpty) {
      _match = -1;
    } else if (keepActive && previous != null) {
      final at = _matches.indexWhere((i) => i >= previous);
      _match = at < 0 ? _matches.length - 1 : at;
    } else {
      _match = 0;
    }
  }

  /// The UTF-16 ranges of [text] that match the query (empty without a query).
  List<TextRange> matchRangesIn(String text) => matchRanges(text, _query);

  /// The UTF-16 ranges of [text] that contain [query] (case-insensitive).
  static List<TextRange> matchRanges(String text, String query) {
    if (query.isEmpty) return const [];
    final t = text.toLowerCase();
    final q = query.toLowerCase();
    // Lower-casing can change lengths for a few scripts; fall back to no marks then.
    if (t.length != text.length) return const [];
    final out = <TextRange>[];
    var from = 0;
    while (true) {
      final at = t.indexOf(q, from);
      if (at < 0) break;
      out.add(TextRange(start: at, end: at + q.length));
      from = at + q.length;
    }
    return out;
  }

  // ---- Line selection ---------------------------------------------------------------------------

  /// Starts line selection with [cue] (long-press).
  void startSelection(ItemId cue) {
    _editing = null;
    _selecting = true;
    _selected
      ..clear()
      ..add(cue);
    _anchor = cue;
    notifyListeners();
  }

  /// Adds or removes [cue] (a tap in line selection).
  void toggle(ItemId cue) {
    if (!_selected.remove(cue)) _selected.add(cue);
    _anchor = cue;
    _selecting = _selected.isNotEmpty;
    notifyListeners();
  }

  /// Selects the lines from the anchor to [cue] (Shift-click); starts line selection when off.
  void extendTo(ItemId cue) {
    final anchor = _anchor;
    final a = anchor == null ? -1 : _indexOf(anchor);
    final b = _indexOf(cue);
    if (b < 0) return;
    _editing = null;
    _selecting = true;
    if (a < 0) {
      _selected.add(cue);
      _anchor = cue;
    } else {
      final lo = a < b ? a : b;
      final hi = a < b ? b : a;
      for (var i = lo; i <= hi; i++) {
        _selected.add(_cues[i].id);
      }
    }
    notifyListeners();
  }

  /// Ends line selection.
  void clearSelection() {
    if (!_selecting && _selected.isEmpty) return;
    _selected.clear();
    _selecting = false;
    _anchor = null;
    notifyListeners();
  }

  /// The selected cues in order.
  List<SubtitleCue> get selectedCues => [for (final c in _cues) if (_selected.contains(c.id)) c];

  /// Whether the selected lines are two or more neighbours (so they can merge).
  bool get selectionIsContiguous {
    if (_selected.length < 2) return false;
    var first = -1;
    var last = -1;
    for (var i = 0; i < _cues.length; i++) {
      if (!_selected.contains(_cues[i].id)) continue;
      if (first < 0) first = i;
      last = i;
    }
    return first >= 0 && last - first + 1 == _selected.length;
  }

  // ---- Editing ----------------------------------------------------------------------------------

  /// Opens the editor on [cue], with the cursor at [cursor] (UTF-16; null: the end).
  void edit(ItemId cue, {int? cursor}) {
    if (_editing == cue && cursor == null) return;
    _editing = cue;
    _editCursor = cursor;
    notifyListeners();
  }

  /// Closes the editor.
  void stopEditing() {
    if (_editing == null) return;
    _editing = null;
    _editCursor = null;
    notifyListeners();
  }

  int _indexOf(ItemId id) {
    for (var i = 0; i < _cues.length; i++) {
      if (_cues[i].id == id) return i;
    }
    return -1;
  }

  @override
  void dispose() {
    _current.dispose();
    _following.dispose();
    super.dispose();
  }
}
