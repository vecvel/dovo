// The gesture of a tool's layer over the preview (a photo moved in its slot, a brush): the fingers
// on the band as one gesture, from the first touching down to the last lifting.
//
// A gesture starts only from a point the layer claims (a slot, the picture). Once it has started
// every finger that lands anywhere on the band joins it, so a pinch whose second finger lands off
// the slot, or a moment after the first one moved, still pinches the photo; neither the band's own
// zoom nor the page's scroll gets a finger of it. Steps carry how the fingers moved since the step
// before: the middle of the fingers and how far apart they are. A finger landing or lifting resets
// both without a step, so the photo never jumps when the count changes.

import 'package:flutter/gestures.dart';

/// One step of a band gesture: the fingers' middle now ([focal], the layer's points as the
/// gesture started; [globalFocal], the screen's), how far it moved since the step before
/// ([delta], the layer's points), how much further apart the fingers are ([scaleBy]) and how many
/// are down ([pointers]).
typedef QuickBandStep = ({Offset focal, Offset globalFocal, Offset delta, double scaleBy, int pointers});

/// Claims the fingers of a band gesture (see the file comment).
class QuickBandGestureRecognizer extends OneSequenceGestureRecognizer {
  /// A gesture that starts where [claims] says; with [eager] it starts on contact, else once the
  /// first finger moves [slop] points or a second one lands.
  QuickBandGestureRecognizer({required this.claims, this.eager = false, this.slop = 4, super.debugOwner});

  /// Whether a first finger landing at a point of the layer starts a gesture.
  final bool Function(Offset local) claims;

  /// Whether the gesture starts on contact.
  final bool eager;

  /// How far the first finger moves before the gesture starts.
  final double slop;

  /// The gesture started, at the first finger's landing point.
  void Function(Offset local, Offset global)? onStart;

  /// The fingers moved, or one landed or lifted ([QuickBandStep.delta] zero, [QuickBandStep.scaleBy] 1).
  void Function(QuickBandStep step)? onUpdate;

  /// The last finger lifted (true) or the gesture was lost (false).
  void Function(bool lifted)? onEnd;

  final Map<int, (Offset local, Offset global)> _at = {};
  Offset? _down;
  bool _accepted = false;
  bool _started = false;
  Offset _focal = Offset.zero;
  double _span = 0;

  /// Whether a gesture is going on.
  bool get active => _accepted;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    // Every finger joins a gesture going on; a new one starts only where the layer claims it.
    if (_at.isNotEmpty) return super.isPointerAllowed(event);
    return claims(event.localPosition) && super.isPointerAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    startTrackingPointer(event.pointer, event.transform);
    _at[event.pointer] = (event.localPosition, event.position);
    if (_at.length == 1) {
      _down = event.localPosition;
      if (eager) _accept();
    } else if (_accepted) {
      // A finger joining the gesture is this gesture's at once.
      resolvePointer(event.pointer, GestureDisposition.accepted);
      _rebase();
    } else {
      _accept();
    }
  }

  void _accept() {
    if (_accepted) return;
    _accepted = true;
    resolve(GestureDisposition.accepted);
  }

  @override
  void acceptGesture(int pointer) {
    if (_started) return;
    _started = true;
    final down = _down ?? _at.values.first.$1;
    onStart?.call(down, _at.values.first.$2);
    _rebase();
    // One finger: the first step is from where it landed, so the photo or brush follows it from
    // there, not from where it crossed the slop.
    if (_at.length == 1) _focal = down;
  }

  @override
  void rejectGesture(int pointer) {
    stopTrackingPointer(pointer);
  }

  /// The fingers' middle and spread as they are now, without a step.
  void _rebase({bool notify = true}) {
    if (_at.isEmpty) return;
    final (focal, global) = _middle();
    _focal = focal;
    _span = _spread(focal);
    if (notify && _started) onUpdate?.call((focal: focal, globalFocal: global, delta: Offset.zero, scaleBy: 1, pointers: _at.length));
  }

  (Offset, Offset) _middle() {
    var l = Offset.zero, g = Offset.zero;
    for (final (local, global) in _at.values) {
      l += local;
      g += global;
    }
    return (l / _at.length.toDouble(), g / _at.length.toDouble());
  }

  double _spread(Offset focal) {
    if (_at.length < 2) return 0;
    var sum = 0.0;
    for (final (local, _) in _at.values) {
      sum += (local - focal).distance;
    }
    return sum / _at.length;
  }

  @override
  void handleEvent(PointerEvent event) {
    if (!_at.containsKey(event.pointer)) return;
    if (event is PointerMoveEvent) {
      _at[event.pointer] = (event.localPosition, event.position);
      if (!_accepted && (event.localPosition - (_down ?? event.localPosition)).distance <= slop) return;
      _accept();
      if (!_started) return;
      final (focal, global) = _middle();
      final span = _spread(focal);
      final scaleBy = _span > 0 && span > 0 ? span / _span : 1.0;
      final delta = focal - _focal;
      _focal = focal;
      _span = span;
      if (delta != Offset.zero || scaleBy != 1) {
        onUpdate?.call((focal: focal, globalFocal: global, delta: delta, scaleBy: scaleBy, pointers: _at.length));
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _at.remove(event.pointer);
      if (!_accepted && _at.isEmpty) {
        // A tap: not a gesture of this layer (a double tap may want it).
        resolvePointer(event.pointer, GestureDisposition.rejected);
      }
      stopTrackingPointer(event.pointer);
      if (_at.isNotEmpty) _rebase();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    final started = _started;
    _at.clear();
    _down = null;
    _accepted = false;
    _started = false;
    _span = 0;
    if (started) onEnd?.call(true);
  }

  @override
  String get debugDescription => 'band gesture';
}
