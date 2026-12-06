// Looking closer at a photo tool's preview: pinch the band to zoom, drag to pan once zoomed, double
// tap to go back to fit. Only the view changes, never the result. What a tool lays over the picture
// (a colour picker, a divider, a photo moved in its frame) zooms with it, so its taps and drags
// land on the same spot of the picture at any zoom.
//
// The band's own gestures are tuned so they never fight the page: at fit a one-finger drag still
// scrolls the page and only a pinch zooms; zoomed in, a drag pans the picture. A tool's layer gets
// its drags before the page's scroll does, and before the band's own pan when they start on it.

import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DeviceGestureSettings;
import 'package:flutter/widgets.dart';

/// Zooms and pans a preview for a tool's layer that keeps the fingers itself (a brush paints with
/// one finger and hands two to the view): the fingers' middle in the screen's points.
abstract interface class QuickZoomControl {
  /// Two fingers are down (again) with their middle at [global].
  void pinchStart(Offset global);

  /// They moved to [global] and spread by [scaleBy].
  void pinchUpdate(Offset global, double scaleBy);
}

/// The zoom a preview is shown at, for a tool's layer over the picture (1: fitted).
class QuickZoomScope extends InheritedWidget {
  /// The [scale] the picture under [child] is shown at.
  const QuickZoomScope({super.key, required this.scale, this.control, required super.child});

  /// How far the view is zoomed in (1: fitted).
  final double scale;

  /// The view, for a layer that pans and zooms it itself.
  final QuickZoomControl? control;

  /// The zoom of the preview around [context] (1 outside one).
  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<QuickZoomScope>()?.scale ?? 1;

  /// The view around [context], if any.
  static QuickZoomControl? controlOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<QuickZoomScope>()?.control;

  @override
  bool updateShouldNotify(QuickZoomScope oldWidget) => oldWidget.scale != scale || !identical(oldWidget.control, control);
}

/// A drag this short starts a tool's or a zoomed band's gesture (the page's scroll needs more).
const DeviceGestureSettings _eager = DeviceGestureSettings(touchSlop: 4);

/// A band whose content zooms and pans: [builder] draws it at the band's size and gets the zoom,
/// up to [maxScale]. [resetKey] puts the view back to fit when it changes (another picture).
class QuickZoomView extends StatefulWidget {
  /// The band.
  const QuickZoomView({super.key, required this.builder, this.maxScale = 16, this.resetKey});

  /// The content at the band's size, shown at the zoom given.
  final Widget Function(BuildContext context, double scale) builder;

  /// The most it zooms in.
  final double maxScale;

  /// A value whose change puts the view back to fit.
  final Object? resetKey;

  @override
  State<QuickZoomView> createState() => _QuickZoomViewState();
}

class _QuickZoomViewState extends State<QuickZoomView> with SingleTickerProviderStateMixin implements QuickZoomControl {
  double _scale = 1;
  Offset _offset = Offset.zero;
  Size _size = Size.zero;

  /// The point of the content under the fingers when the gesture started, and the zoom then.
  Offset _anchor = Offset.zero;
  double _startScale = 1;

  late final AnimationController _back = AnimationController(vsync: this, duration: const Duration(milliseconds: 220))..addListener(_stepBack);
  double _fromScale = 1;
  Offset _fromOffset = Offset.zero;

  bool get _zoomed => _scale > 1.001;

  @override
  void didUpdateWidget(QuickZoomView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetKey != widget.resetKey) {
      _back.stop();
      _scale = 1;
      _offset = Offset.zero;
    } else if (_scale > widget.maxScale) {
      _set(widget.maxScale, _offset);
    }
  }

  @override
  void dispose() {
    _back.dispose();
    super.dispose();
  }

  /// [scale] and [offset] kept where the content still covers the band.
  double get _limit => math.max(1.0, widget.maxScale);

  void _set(double scale, Offset offset) {
    final s = scale.clamp(1.0, _limit);
    final minX = _size.width * (1 - s), minY = _size.height * (1 - s);
    _scale = s;
    _offset = Offset(offset.dx.clamp(minX, 0.0), offset.dy.clamp(minY, 0.0));
  }

  void _start(ScaleStartDetails d) {
    _back.stop();
    _startScale = _scale;
    _anchor = (d.localFocalPoint - _offset) / _scale;
  }

  void _update(ScaleUpdateDetails d) {
    final s = (_startScale * d.scale).clamp(1.0, _limit);
    setState(() => _set(s, d.localFocalPoint - _anchor * s));
  }

  double _pinch = 1;

  @override
  void pinchStart(Offset global) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    _back.stop();
    _startScale = _scale;
    _pinch = 1;
    _anchor = (box.globalToLocal(global) - _offset) / _scale;
  }

  @override
  void pinchUpdate(Offset global, double scaleBy) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    _pinch *= scaleBy;
    final s = (_startScale * _pinch).clamp(1.0, _limit);
    setState(() => _set(s, box.globalToLocal(global) - _anchor * s));
  }

  void _toFit() {
    _fromScale = _scale;
    _fromOffset = _offset;
    _back.forward(from: 0);
  }

  void _stepBack() {
    final t = Curves.easeOutCubic.transform(_back.value);
    setState(() {
      _scale = _fromScale + (1 - _fromScale) * t;
      _offset = Offset.lerp(_fromOffset, Offset.zero, t)!;
    });
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return LayoutBuilder(builder: (context, box) {
      _size = box.biggest;
      final zoomed = _zoomed;
      final content = MediaQuery(
        data: media.copyWith(gestureSettings: _eager),
        child: QuickZoomScope(
          scale: _scale,
          control: this,
          child: Transform(
            transform: Matrix4.identity()
              ..translateByDouble(_offset.dx, _offset.dy, 0, 1)
              ..scaleByDouble(_scale, _scale, 1, 1),
            child: SizedBox.fromSize(size: _size, child: widget.builder(context, _scale)),
          ),
        ),
      );
      // At fit the page's scroll keeps one-finger drags; zoomed in, the band takes them.
      return MediaQuery(
        data: media.copyWith(gestureSettings: zoomed ? _eager : media.gestureSettings),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onScaleStart: _start,
          onScaleUpdate: _update,
          onDoubleTap: zoomed ? _toFit : null,
          child: ClipRect(child: content),
        ),
      );
    });
  }
}

/// How far a preview of [picture] pixels in a band [bandHeight] high zooms in: until one of its
/// pixels is about 16 points, so there is always more to look at.
double quickZoomLimit(Size picture, double bandHeight) => math.max(4, 16 * picture.height / math.max(1, bandHeight));

/// The filter for a picture [pixelsAcross] wide drawn [pointsAcross] wide at [scale]: smooth until
/// each of its pixels covers two of the screen's, then sharp squares, so its pixels can be seen.
FilterQuality quickZoomFilter(BuildContext context, int pixelsAcross, double pointsAcross, double scale) {
  final shown = pointsAcross * scale * MediaQuery.devicePixelRatioOf(context) / math.max(1, pixelsAcross);
  return shown > 2 ? FilterQuality.none : FilterQuality.medium;
}
