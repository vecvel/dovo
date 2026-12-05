import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter/gestures.dart';

/// Claims the pointer on contact, so a drag on a control (a colour picker's thumb, an eyedropper's
/// loupe) never loses to a scrolling ancestor.
class DovoEagerDragRecognizer extends OneSequenceGestureRecognizer {
  /// The finger touched down at a local point.
  void Function(Offset local)? onStart;

  /// The finger moved (and, on lifting, where it lifted).
  void Function(Offset local)? onUpdate;

  /// The finger lifted or was cancelled.
  VoidCallback? onEnd;

  /// The pointer was cancelled (called before [onEnd]).
  VoidCallback? onCancel;

  int? _pointer;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    startTrackingPointer(event.pointer, event.transform);
    _pointer = event.pointer;
    resolve(GestureDisposition.accepted);
    onStart?.call(event.localPosition);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      onUpdate?.call(event.localPosition);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      if (event is PointerUpEvent) onUpdate?.call(event.localPosition);
      if (event is PointerCancelEvent) onCancel?.call();
      final pointer = _pointer;
      _pointer = null;
      onEnd?.call();
      if (pointer != null) stopTrackingPointer(pointer);
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
  }

  @override
  String get debugDescription => 'eager drag';
}
