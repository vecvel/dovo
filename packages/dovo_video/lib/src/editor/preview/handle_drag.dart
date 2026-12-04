// The handle drag of the crop and mask frames: a press on a handle opens one transaction, moves
// update it, the release commits it and a cancel rolls it back.

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/editor_providers.dart';
import '../editor_scope.dart';
import '../state/editor_controller.dart';

/// An open handle drag: its transaction, the handle, the value at the press and where it was.
typedef HandleDrag<H, S> = ({EditTransaction tx, H handle, S start, Offset origin});

/// Handle dragging for an overlay with handles of type [H] whose drags start from a value [S].
mixin HandleDragState<W extends ConsumerStatefulWidget, H extends Object, S extends Object> on ConsumerState<W> {
  HandleDrag<H, S>? _drag;

  /// The handle being dragged, or null.
  H? get activeHandle => _drag?.handle;

  /// The open drag, or null.
  HandleDrag<H, S>? get openDrag {
    final drag = _drag;
    return drag != null && drag.tx.isOpen ? drag : null;
  }

  /// How far from a handle a press still hits it (larger on touch).
  double get handleSlop => switch (defaultTargetPlatform) {
        TargetPlatform.iOS || TargetPlatform.android || TargetPlatform.fuchsia => 22,
        _ => 12,
      };

  /// The editor of the overlay.
  EditorController get editor => ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier);

  /// Starts dragging [handle] from [start], pressed at [origin], in a transaction labelled [label].
  void beginHandleDrag(H handle, S start, Offset origin, String label) {
    cancelHandleDrag();
    _drag = (tx: editor.beginTransaction(label), handle: handle, start: start, origin: origin);
    setState(() {});
  }

  /// Commits the drag.
  void endHandleDrag([DragEndDetails? _]) {
    final tx = _drag?.tx;
    _drag = null;
    if (tx != null && tx.isOpen) tx.commit();
    if (mounted) setState(() {});
  }

  /// Rolls the drag back.
  void cancelHandleDrag() {
    final tx = _drag?.tx;
    _drag = null;
    if (tx != null && tx.isOpen) tx.cancel();
  }

  /// [child] with the pan recognizer that drives the drag; [onStart] and [onUpdate] are the
  /// overlay's own.
  Widget handleDragDetector({
    required HitTestBehavior behavior,
    required GestureDragStartCallback onStart,
    required GestureDragUpdateCallback onUpdate,
    required Widget child,
  }) =>
      RawGestureDetector(
        behavior: behavior,
        gestures: <Type, GestureRecognizerFactory>{
          PanGestureRecognizer: GestureRecognizerFactoryWithHandlers<PanGestureRecognizer>(
            () => PanGestureRecognizer(debugOwner: this),
            (r) => r
              ..dragStartBehavior = DragStartBehavior.down
              ..onStart = onStart
              ..onUpdate = onUpdate
              ..onEnd = endHandleDrag
              ..onCancel = cancelHandleDrag,
          ),
        },
        child: child,
      );

  @override
  void dispose() {
    final tx = _drag?.tx;
    _drag = null;
    if (tx != null && tx.isOpen) tx.commit();
    super.dispose();
  }
}
