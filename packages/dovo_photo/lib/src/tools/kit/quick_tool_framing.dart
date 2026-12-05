// A photo moved and zoomed inside a slot that crops it (a device's screen, a cell of a layout, a
// wallpaper's screen): drag it in the preview to choose what shows, pinch to zoom, double tap to
// centre. [QuickFraming] says which part of the photo fills the slot, in numbers that hold at any
// size, so the preview (drawn from a small copy) and the saved file cut the same part.
//
// A drag or pinch is one live gesture (quick_tool_link.dart): while the finger is down each step
// changes the settings shown and the preview draws them itself, at the screen's rate, with no
// engine call; the engine renders once when the finger lifts, if the photo moved. A double tap
// glides the photo back to the middle the same way.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'quick_tool_link.dart';
import 'quick_tool_zoom.dart';

/// A rectangle of a photo in its pixels.
typedef QuickWindow = ({double left, double top, double width, double height});

/// Which part of a photo fills a slot of a given shape: [zoom] in from the largest part of that
/// shape, moved by [x] and [y] from the middle (-1 and 1: the photo's left or right, top or bottom
/// edge at the slot's edge). Every value fills the slot; nothing shows past the photo's edges.
@immutable
final class QuickFraming {
  /// The part of the photo; [zoom] is at least 1 and [x], [y] are -1 to 1.
  const QuickFraming({this.zoom = 1, this.x = 0, this.y = 0});

  /// The middle of the photo, as large as the slot's shape allows.
  static const QuickFraming centred = QuickFraming();

  /// How far it is zoomed in.
  final double zoom;

  /// Where it is moved to, across and down.
  final double x, y;

  /// The most a part is zoomed in: until its short side is this many of the photo's pixels.
  static const double fewestPixels = 8;

  /// The part of a [width] x [height] photo that fills a slot [ratio] wide over high.
  QuickWindow windowOf(num width, num height, double ratio) {
    final (w0, h0) = width / height > ratio ? (height * ratio, height.toDouble()) : (width.toDouble(), width / ratio);
    final z = zoom.clamp(1.0, _maxZoom(w0, h0));
    final w = w0 / z, h = h0 / z;
    return (left: (width - w) / 2 * (1 + x.clamp(-1.0, 1.0)), top: (height - h) / 2 * (1 + y.clamp(-1.0, 1.0)), width: w, height: h);
  }

  static double _maxZoom(double w0, double h0) => math.max(1.0, math.min(w0, h0) / fewestPixels);

  /// This framing after a gesture on a slot [ratio] wide over high showing a [width] x [height]
  /// photo: the fingers moved by [dx] and [dy] (fractions of the slot's width and height) to
  /// [focal] (a point of the slot, 0 to 1 across and down) and pinched by [zoomBy]. The photo
  /// follows the fingers and stays filling the slot.
  QuickFraming moved(num width, num height, double ratio, {double dx = 0, double dy = 0, double zoomBy = 1, Offset focal = const Offset(0.5, 0.5)}) {
    final before = windowOf(width, height, ratio);
    final (w0, h0) = width / height > ratio ? (height * ratio, height.toDouble()) : (width.toDouble(), width / ratio);
    final z = (zoom.clamp(1.0, _maxZoom(w0, h0)) * zoomBy).clamp(1.0, _maxZoom(w0, h0));
    final w = w0 / z, h = h0 / z;
    // The photo's point that was under the fingers is under them again, at the zoom now.
    final px = before.left + (focal.dx - dx) * before.width, py = before.top + (focal.dy - dy) * before.height;
    final left = px - focal.dx * w, top = py - focal.dy * h;
    double along(double start, double room) => room <= 0 ? 0 : (start / (room / 2) - 1).clamp(-1.0, 1.0);
    return QuickFraming(zoom: z, x: along(left, width - w), y: along(top, height - h));
  }

  /// The framing [t] of the way from [a] to [b] (a double tap's glide).
  static QuickFraming lerp(QuickFraming a, QuickFraming b, double t) =>
      QuickFraming(zoom: a.zoom + (b.zoom - a.zoom) * t, x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t);

  @override
  bool operator ==(Object other) => other is QuickFraming && other.zoom == zoom && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(zoom, x, y);
}

/// What one finger gesture on a slot did: the fingers moved by [dx] and [dy] (fractions of the
/// slot), pinched by [zoomBy] around [focal] (a point of the slot, 0 to 1).
typedef QuickSlotGesture = ({double dx, double dy, double zoomBy, Offset focal});

/// A slot of the preview's picture whose photo is moved: where it is ([rect], fractions of the
/// picture), the [value] that places its photo, how a step of a gesture changes it ([move]) and
/// what a double tap sets ([centred]), gliding there through [lerp] when given. Steps build on each
/// other within a gesture, even when they come faster than the screen rebuilds.
@immutable
final class QuickFrameSlot<T> {
  /// The slot at [rect].
  const QuickFrameSlot({required this.rect, required this.value, required this.move, required this.centred, required this.onChanged, this.lerp, this.key});

  /// The value [t] of the way between two (null: a double tap jumps).
  final T Function(T a, T b, double t)? lerp;

  /// Where it is in the picture: 0 to 1 across and down.
  final Rect rect;

  /// What places its photo now.
  final T value;

  /// [value] after one step of a drag or pinch.
  final T Function(T value, QuickSlotGesture gesture) move;

  /// What a double tap sets.
  final T centred;

  /// Takes each new value.
  final ValueChanged<T> onChanged;

  /// Its key (tests).
  final Key? key;

  Widget _area(bool centres) => _SlotArea<T>(key: key, slot: this, centres: centres);
}

/// The layer over a preview whose picture, [aspect] wide over high and fitted in the band, has
/// [slots] whose photos are moved: a drag or pinch starting on a slot moves its photo, a double
/// tap centres it; anywhere else the band zooms the view. Zoomed in, a double tap goes back to fit
/// instead.
class QuickFramingStage extends StatelessWidget {
  /// The layer.
  const QuickFramingStage({super.key, required this.aspect, required this.slots, required this.label});

  /// The picture's width over height.
  final double aspect;

  /// Its slots.
  final List<QuickFrameSlot<Object?>> slots;

  /// What the layer says to screen readers.
  final String label;

  @override
  Widget build(BuildContext context) {
    final zoomed = QuickZoomScope.of(context) > 1.001;
    return LayoutBuilder(builder: (context, box) {
      final picture = quickPictureRect(Size(math.max(1, box.maxWidth), math.max(1, box.maxHeight)), aspect);
      return Semantics(
        label: label,
        child: Stack(children: [
          for (final slot in slots)
            Positioned.fromRect(
              rect: Rect.fromLTWH(
                picture.left + slot.rect.left * picture.width,
                picture.top + slot.rect.top * picture.height,
                slot.rect.width * picture.width,
                slot.rect.height * picture.height,
              ),
              child: slot._area(!zoomed),
            ),
        ]),
      );
    });
  }
}

class _SlotArea<T> extends StatefulWidget {
  const _SlotArea({super.key, required this.slot, required this.centres});

  final QuickFrameSlot<T> slot;
  final bool centres;

  @override
  State<_SlotArea<T>> createState() => _SlotAreaState<T>();
}

class _SlotAreaState<T> extends State<_SlotArea<T>> with SingleTickerProviderStateMixin {
  double _lastScale = 1;

  /// The value while a gesture goes on.
  T? _live;

  /// The screen whose live layer a gesture runs on, while one does.
  QuickToolLink? _gesture;

  late final AnimationController _glide = AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
  int _glideRun = 0;

  @override
  void dispose() {
    _glide.dispose();
    _end();
    super.dispose();
  }

  void _begin() {
    if (_gesture != null) return;
    _gesture = QuickToolScope.of(context);
    _gesture?.beginLive();
  }

  void _end() {
    final link = _gesture;
    _gesture = null;
    link?.endLive();
  }

  /// Glides the photo to the middle, live, then renders once.
  void _centre() {
    final slot = widget.slot;
    final lerp = slot.lerp;
    if (lerp == null) {
      slot.onChanged(slot.centred);
      return;
    }
    _abandonGlide();
    _begin();
    final run = _glideRun;
    final from = slot.value, to = slot.centred;
    void step() {
      if (run == _glideRun) widget.slot.onChanged(lerp(from, to, Curves.easeOutCubic.transform(_glide.value)));
    }

    _glide
      ..value = 0
      ..addListener(step);
    _glide.forward().whenCompleteOrCancel(() {
      _glide.removeListener(step);
      // A newer glide or a drag took over; it ends the live gesture itself.
      if (run != _glideRun) return;
      if (mounted) widget.slot.onChanged(to);
      _end();
    });
  }

  /// Stops a glide where it is; the gesture taking over keeps its live gesture.
  void _abandonGlide() {
    _glideRun++;
    _glide.stop();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final size = Size(math.max(1, box.maxWidth), math.max(1, box.maxHeight));
        final slot = widget.slot;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTap: widget.centres ? _centre : null,
          onScaleStart: (_) {
            _abandonGlide();
            _lastScale = 1;
            _live = slot.value;
            _begin();
          },
          onScaleEnd: (_) {
            _live = null;
            _end();
          },
          onScaleUpdate: (d) {
            final zoomBy = d.scale / _lastScale;
            _lastScale = d.scale;
            final next = slot.move(_live ?? slot.value, (
              dx: d.focalPointDelta.dx / size.width,
              dy: d.focalPointDelta.dy / size.height,
              zoomBy: zoomBy,
              focal: Offset(d.localFocalPoint.dx / size.width, d.localFocalPoint.dy / size.height),
            ));
            _live = next;
            slot.onChanged(next);
          },
        );
      });
}
