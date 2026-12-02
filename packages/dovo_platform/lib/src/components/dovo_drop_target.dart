import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// In-house desktop file/folder drop target backed by `dovo/platform_drop`.
///
/// Tracks mounted targets and dispatches drag-enter, drag-update, drag-exit, and drop events to
/// whichever enabled target lies under the cursor.
class DovoDropTarget extends StatefulWidget {
  const DovoDropTarget({
    super.key,
    required this.child,
    this.enable = true,
    this.onDragEntered,
    this.onDragUpdated,
    this.onDragExited,
    this.onDragDone,
  });

  final Widget child;
  final bool enable;
  final ValueChanged<Offset>? onDragEntered;
  final ValueChanged<Offset>? onDragUpdated;
  final ValueChanged<Offset>? onDragExited;
  final ValueChanged<List<String>>? onDragDone;

  @override
  State<DovoDropTarget> createState() => _DovoDropTargetState();
}

class _DovoDropTargetState extends State<DovoDropTarget> {
  static const MethodChannel _channel = MethodChannel('dovo/platform_drop');
  static final List<_DovoDropTargetState> _targets = <_DovoDropTargetState>[];
  static bool _channelInitialized = false;
  static _DovoDropTargetState? _hoveredTarget;
  static Offset _lastOffset = Offset.zero;

  static void _ensureChannel() {
    if (_channelInitialized) return;
    _channelInitialized = true;
    _channel.setMethodCallHandler(_handleMethodCall);
  }

  static Future<Object?> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'entered':
        _updateHover(_parseOffset(call.arguments));
      case 'updated':
        _updateHover(_parseOffset(call.arguments));
      case 'exited':
        final prev = _hoveredTarget;
        _hoveredTarget = null;
        if (prev != null && prev.mounted && prev.widget.enable) {
          prev.widget.onDragExited?.call(_lastOffset);
        }
      case 'dropped':
        final args = call.arguments;
        Offset at = _lastOffset;
        List<String> paths = const <String>[];
        if (args is Map) {
          final x = (args['x'] as num?)?.toDouble();
          final y = (args['y'] as num?)?.toDouble();
          if (x != null && y != null) {
            at = Offset(x, y);
            _lastOffset = at;
          }
          final rawPaths = args['paths'];
          if (rawPaths is List) {
            paths = [for (final item in rawPaths) if (item is String && item.isNotEmpty) item];
          }
        } else if (args is List) {
          paths = [for (final item in args) if (item is String && item.isNotEmpty) item];
        }
        final target = _hitTest(at) ?? _hoveredTarget;
        _hoveredTarget = null;
        if (target != null && target.mounted && target.widget.enable) {
          target.widget.onDragDone?.call(paths);
        }
    }
    return null;
  }

  static Offset _parseOffset(Object? arguments) {
    if (arguments is List && arguments.length >= 2) {
      final x = (arguments[0] as num?)?.toDouble() ?? 0.0;
      final y = (arguments[1] as num?)?.toDouble() ?? 0.0;
      return Offset(x, y);
    }
    if (arguments is Map) {
      final x = (arguments['x'] as num?)?.toDouble() ?? 0.0;
      final y = (arguments['y'] as num?)?.toDouble() ?? 0.0;
      return Offset(x, y);
    }
    return _lastOffset;
  }

  static void _updateHover(Offset globalPosition) {
    _lastOffset = globalPosition;
    final hit = _hitTest(globalPosition);
    if (hit == _hoveredTarget) {
      if (hit != null && hit.mounted && hit.widget.enable) {
        hit.widget.onDragUpdated?.call(globalPosition);
      }
      return;
    }
    final previous = _hoveredTarget;
    _hoveredTarget = hit;
    if (previous != null && previous.mounted && previous.widget.enable) {
      previous.widget.onDragExited?.call(globalPosition);
    }
    if (hit != null && hit.mounted && hit.widget.enable) {
      hit.widget.onDragEntered?.call(globalPosition);
    }
  }

  static _DovoDropTargetState? _hitTest(Offset globalPosition) {
    for (var i = _targets.length - 1; i >= 0; i--) {
      final candidate = _targets[i];
      if (!candidate.mounted || !candidate.widget.enable) continue;
      final renderObject = candidate.context.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.hasSize || !renderObject.attached) continue;
      final local = renderObject.globalToLocal(globalPosition);
      if ((Offset.zero & renderObject.size).contains(local)) {
        return candidate;
      }
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _ensureChannel();
    _targets.add(this);
  }

  @override
  void dispose() {
    _targets.remove(this);
    if (_hoveredTarget == this) {
      _hoveredTarget = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      // Keep zero layout impact while anchoring a RenderBox for drop hit-testing.
      child: widget.child,
    );
  }
}
