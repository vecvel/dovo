// OWNER: HOM-29
//
// Ties a PDF markup model (annotate or sign) to the native viewer: puts the viewer into the
// session's mode, pushes the mode and the model's items (and the selected one) to the preview
// whenever they change, in order and without overlapping calls, and hands the viewer's events to
// [PdfMarkupSession.handle]. The model stays the truth: the viewer only shows it.

import 'dart:async';

import 'package:dovo_documents/pdf.dart';
import 'package:flutter/foundation.dart';

import 'pdf_markup_history.dart';

/// One markup session of model [M] on one viewer.
abstract class PdfMarkupSession<M extends PdfMarkupHistory> {
  /// A session of [model] on viewer [viewId].
  PdfMarkupSession({required this.engine, required this.viewId, required this.model, this.onError});

  /// The engine.
  final PdfAnnotateEngine engine;

  /// The viewer.
  final int viewId;

  /// The session's state.
  final M model;

  /// A preview call failed (the viewer went away, the platform refused).
  final void Function(PdfException error)? onError;

  StreamSubscription<PdfAnnotateEvent>? _events;
  Future<void> _queue = Future<void>.value();
  PdfAnnotateMode? _sentMode;
  List<PdfAnnotateItem>? _sentItems;
  String? _sentSelected;
  bool _stopped = false;

  /// The viewer mode the session wants now.
  @protected
  PdfAnnotateMode get viewerMode;

  /// Whether [stop] ran.
  @protected
  bool get stopped => _stopped;

  /// Applies a viewer event to the model.
  FutureOr<void> handle(PdfAnnotateEvent event);

  /// Puts the viewer into the session's mode and starts listening.
  Future<void> start() async {
    model.addListener(_sync);
    _events = engine.events(viewId).listen(handle);
    _sentMode = viewerMode;
    await engine.setMode(viewId, _sentMode);
    _sentItems = const [];
    await engine.show(viewId, const []);
    if (model.items.isNotEmpty) _sync();
  }

  /// Leaves the session's mode (the preview goes); safe to call twice.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    model.removeListener(_sync);
    unawaited(_events?.cancel());
    // Queued pushes check [_stopped] before every call, and the channel keeps call order, so no
    // preview reaches the viewer after this.
    try {
      await engine.setMode(viewId, null);
    } on PdfException {
      // The viewer is gone already.
    }
  }

  void _sync() {
    if (_stopped) return;
    final mode = viewerMode;
    final items = model.items;
    final selected = model.selectedId;
    final sendMode = mode != _sentMode;
    final sendItems = !identical(items, _sentItems) || selected != _sentSelected;
    if (!sendMode && !sendItems) return;
    if (sendMode) _sentMode = mode;
    if (sendItems) {
      _sentItems = items;
      _sentSelected = selected;
    }
    _queue = _queue.then((_) async {
      if (_stopped) return;
      try {
        if (sendMode) await engine.setMode(viewId, mode);
        if (sendItems && !_stopped) await engine.show(viewId, items, selectedId: selected);
      } on PdfException catch (e) {
        if (!_stopped) onError?.call(e);
      }
    });
  }

  /// Waits until every change so far reached the viewer (tests).
  Future<void> get settled => _queue;
}
