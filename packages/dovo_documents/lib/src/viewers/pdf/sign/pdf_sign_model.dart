// OWNER: HOM-30
//
// The state of one sign session in the PDF viewer (HOM plan §8.5 "place and resize it on a page"):
// the chosen saved signature, the signatures placed on the pages (image stamps in page space) with
// undo / redo (a history of immutable lists, capped), and the selected one. Placing centres the
// signature on the tapped point at a size that suits the page, kept inside the page and upright as
// the page is shown (on a page turned 90° or 270° the stamp's rect is its footprint in page space and
// its image is turned back by the page's rotation); moving and resizing replace a stamp (one undo
// step each). An ink colour recolours the selected stamp (one undo step) and every one placed
// after it; the recoloured images are files the viewer makes ([addInked]), the saved signature is
// never changed. The native viewer only previews what this model
// holds; nothing is written until Save. Nothing here logs a path (rule 30).

import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:dovo_documents/pdf.dart';
import 'package:flutter/foundation.dart';

import '../../signatures/signature_store.dart';

/// The sign session of one PDF.
class PdfSignModel extends ChangeNotifier {
  /// An empty session.
  PdfSignModel();

  /// Undo keeps at most this many steps.
  static const int historyLimit = 200;

  /// A placed signature is at most this wide (points) …
  static const double maxPlacedWidth = 180;

  /// … and at most this share of the page's width.
  static const double maxPageShare = 0.4;

  /// … and at most this tall (points).
  static const double maxPlacedHeight = 90;

  final List<List<PdfAnnotateItem>> _history = [const []];
  int _index = 0;
  String? _selectedId;
  SavedSignature? _signature;
  int _nextId = 0;
  int? _ink;

  /// Recoloured images by (source image, colour), and each one's source.
  final Map<(String, int), String> _inked = {};
  final Map<String, String> _sourceOf = {};

  /// Stamps placed before their recoloured image was ready (they take it in their placing step).
  final Set<String> _waitingForInk = {};

  /// Stamps recoloured before their recoloured image was ready (they take it as their own step).
  final Set<String> _recolourWaiting = {};

  /// The colour new and selected signatures are drawn in, or null for each one as it was saved.
  int? get ink => _ink;

  set ink(int? value) {
    if (value == _ink) return;
    _ink = value;
    final id = _selectedId;
    if (id != null) _recolour(id, step: true);
    notifyListeners();
  }

  /// The (source image, colour) pairs whose recoloured image is still needed: the chosen
  /// signature's and the selected stamp's.
  Set<(String, int)> get inkNeeded {
    final c = _ink;
    if (c == null) return const {};
    return {
      if (_signature case final s?) (s.path, c),
      if (_selectedId case final id?)
        if (_byId(id)?.stamp case final st?) (sourceOf(st.imagePath), c),
      for (final id in {..._waitingForInk, ..._recolourWaiting})
        if (_byId(id)?.stamp case final st?) (sourceOf(st.imagePath), c),
    }..removeWhere(_inked.containsKey);
  }

  /// The saved image behind the (maybe recoloured) image [path].
  String sourceOf(String path) => _sourceOf[path] ?? path;

  /// Records the recoloured [path] of [source] in [color]; stamps that waited for it take it.
  void addInked(String source, int color, String path) {
    _inked[(source, color)] = path;
    _sourceOf[path] = source;
    if (color != _ink) return;
    final recolour = [
      for (final id in _recolourWaiting)
        if (_byId(id)?.stamp case final st? when sourceOf(st.imagePath) == source) id,
    ];
    _recolourWaiting.removeAll(recolour);
    if (recolour.isNotEmpty) {
      _commit([
        for (final i in items) recolour.contains(i.id) ? PdfAnnotateItem.stamp(i.id, _withImage(i.stamp!, path)) : i,
      ]);
    }
    final waiting = [
      for (final id in _waitingForInk)
        if (_byId(id)?.stamp case final st? when sourceOf(st.imagePath) == source) id,
    ];
    if (waiting.isEmpty) return;
    // The colour was asked for already: the stamps take it in the step that asked.
    _history[_index] = List.unmodifiable([
      for (final i in items) waiting.contains(i.id) ? PdfAnnotateItem.stamp(i.id, _withImage(i.stamp!, path)) : i,
    ]);
    _waitingForInk.removeAll(waiting);
    notifyListeners();
  }

  /// The image a stamp of [source] shows in the current ink.
  String _imageFor(String source) {
    final c = _ink;
    if (c == null) return source;
    return _inked[(source, c)] ?? source;
  }

  static PdfStamp _withImage(PdfStamp s, String path) =>
      PdfStamp(pageIndex: s.pageIndex, rect: s.rect, imagePath: path, rotationDegrees: s.rotationDegrees);

  void _recolour(String id, {required bool step}) {
    final st = _byId(id)?.stamp;
    if (st == null) return;
    final c = _ink;
    final source = sourceOf(st.imagePath);
    final path = _imageFor(source);
    _recolourWaiting.remove(id);
    if (c != null && !_inked.containsKey((source, c))) _recolourWaiting.add(id);
    if (path == st.imagePath) return;
    _commit([for (final i in items) i.id == id ? PdfAnnotateItem.stamp(id, _withImage(st, path)) : i]);
  }

  /// The signature the next tap places, or null.
  SavedSignature? get signature => _signature;

  set signature(SavedSignature? value) {
    if (value == _signature) return;
    _signature = value;
    notifyListeners();
  }

  /// The placed signatures, oldest first.
  List<PdfAnnotateItem> get items => _history[_index];

  /// The placed stamps, oldest first.
  List<PdfStamp> get stamps => [for (final i in items) i.stamp!];

  /// Something is placed (to save, or to lose).
  bool get isDirty => items.isNotEmpty;

  /// Undo is possible.
  bool get canUndo => _index > 0;

  /// Redo is possible.
  bool get canRedo => _index < _history.length - 1;

  /// The selected stamp's id, or null.
  String? get selectedId => _selectedId;

  /// The pages that carry a signature, in order.
  List<int> get signedPages => (items.map((i) => i.pageIndex).toSet().toList())..sort();

  /// Saved signature images in use by placed (or undoable) stamps, recoloured ones by their source.
  Set<String> get pathsInUse => {
        for (final step in _history)
          for (final i in step) sourceOf(i.stamp!.imagePath),
      };

  PdfAnnotateItem? _byId(String id) {
    for (final i in items) {
      if (i.id == id) return i;
    }
    return null;
  }

  /// The stamp of item [id], or null.
  PdfStamp? stampOf(String id) => _byId(id)?.stamp;

  void _commit(List<PdfAnnotateItem> next) {
    _history.removeRange(_index + 1, _history.length);
    _history.add(List.unmodifiable(next));
    if (_history.length > historyLimit + 1) _history.removeAt(0);
    _index = _history.length - 1;
    if (_selectedId != null && _byId(_selectedId!) == null) _selectedId = null;
    notifyListeners();
  }

  /// The rect (page space) of [signature] placed upright and centred on [point] of [page].
  static PdfRect placedRect(SavedSignature signature, Offset point, PdfPageSize page) {
    final aspect = signature.aspectRatio;
    // The size as seen on screen, from the page as it is shown.
    var w = math.min(maxPlacedWidth, page.displayWidth * maxPageShare);
    var h = w / aspect;
    if (h > maxPlacedHeight) {
      h = maxPlacedHeight;
      w = h * aspect;
    }
    // Its footprint in (unrotated) page space.
    final quarter = page.rotation % 180 != 0;
    final pw = math.min(quarter ? h : w, page.width);
    final ph = math.min(quarter ? w : h, page.height);
    final x = (point.dx - pw / 2).clamp(0.0, math.max(0.0, page.width - pw)).toDouble();
    final y = (point.dy - ph / 2).clamp(0.0, math.max(0.0, page.height - ph)).toDouble();
    return PdfRect(x, y, pw, ph);
  }

  /// The image turn (clockwise) that shows a stamp upright on [page].
  static double uprightRotation(PdfPageSize page) => ((360 - page.rotation % 360) % 360).toDouble();

  /// Places the chosen signature upright and centred on [point] of page [pageIndex] ([page]) and
  /// selects it; one undo step. Returns its id, or null without a signature.
  String? place(int pageIndex, Offset point, PdfPageSize page) {
    final signature = _signature;
    if (signature == null) return null;
    final item = PdfAnnotateItem.stamp(
      's${++_nextId}',
      PdfStamp(
        pageIndex: pageIndex,
        rect: placedRect(signature, point, page),
        imagePath: _imageFor(signature.path),
        rotationDegrees: uprightRotation(page),
      ),
    );
    if (_ink case final c? when !_inked.containsKey((signature.path, c))) _waitingForInk.add(item.id);
    _selectedId = item.id;
    _commit([...items, item]);
    return item.id;
  }

  /// Moves or resizes stamp [id] to [rect] (one undo step); false when it isn't there or nothing
  /// changed.
  bool move(String id, PdfRect rect) {
    final current = _byId(id)?.stamp;
    if (current == null || rect.width <= 0 || rect.height <= 0) return false;
    if (current.rect.x == rect.x && current.rect.y == rect.y && current.rect.width == rect.width && current.rect.height == rect.height) return false;
    _commit([for (final i in items) i.id == id ? PdfAnnotateItem.stamp(id, current.withRect(rect)) : i]);
    return true;
  }

  /// Removes stamp [id] (one undo step); false when it isn't there.
  bool remove(String id) {
    if (_byId(id) == null) return false;
    _commit([
      for (final i in items)
        if (i.id != id) i,
    ]);
    return true;
  }

  /// Selects stamp [id] (null or an unknown id deselects).
  void select(String? id) {
    final next = id != null && _byId(id) != null ? id : null;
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
    if (_selectedId != null && _byId(_selectedId!) == null) _selectedId = null;
  }
}
