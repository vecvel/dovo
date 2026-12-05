// OWNER: HOM-11
//
// One page of the fullscreen photo viewer (ARCH v1.2 V2-106, V2-28; BUILD_PLAN HOM-11): the photo
// fitted to the screen with pinch-to-zoom (also a trackpad pinch), double-tap to zoom in at the
// tapped point and double-tap again to fit, and panning while zoomed. It draws the thumbnail
// cache's large class (`l`, the native thumbnailer: PhotoKit / ImageIO / MediaStore, so HEIC and
// RAW display wherever the platform reads them) and, once zoomed, a full-resolution layer decoded
// from the file itself (read-only, capped at [photoViewerFullResolutionCap] px so a 48 MP photo
// never decodes at full size) for formats the engine decodes; a decode failure leaves the large
// thumbnail in place. The page reports whether it is zoomed so the viewer stops page swipes while
// the user pans a zoomed photo. [PhotoZoomView.quarterTurns] turns the photo on screen only (the
// viewer's Rotate button); the file is never changed.

import 'dart:io' show File;
import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';

import 'photo_library_port.dart';
import 'photo_viewer_entry.dart';

/// Longest side, in pixels, of the full-resolution layer.
const int photoViewerFullResolutionCap = 4096;

/// The largest zoom.
const double photoViewerMaxScale = double.infinity; // no upper limit (owner 2026-11-22)

/// The zoom a double tap goes to.
const double photoViewerDoubleTapScale = 2.5;

/// One zoomable photo.
class PhotoZoomView extends StatefulWidget {
  /// A page for [entry]. [onZoomChanged] reports when the photo leaves or returns to fit; [onTap]
  /// is a single tap (the viewer toggles its chrome).
  const PhotoZoomView({
    super.key,
    required this.entry,
    required this.thumbnail,
    this.onZoomChanged,
    this.onPinchChanged,
    this.onTap,
    this.onLongPress,
    this.fullResolution = true,
    this.quarterTurns = 0,
  });

  /// Clockwise quarter turns the photo is shown with (view only).
  final int quarterTurns;

  /// The photo.
  final PhotoViewerEntry entry;

  /// The library's thumbnails (the large class until the full-resolution layer loads).
  final PhotoThumbnailBuilder thumbnail;

  /// Called with true when zoomed in, false when back at fit.
  final ValueChanged<bool>? onZoomChanged;

  /// Called with true when two fingers start a pinch and false when it ends, so the viewer can
  /// hold its page swipe and swipe-to-dismiss for the length of the pinch.
  final ValueChanged<bool>? onPinchChanged;

  /// A single tap.
  final VoidCallback? onTap;

  /// A long press on the photo (used to play Live Photos on iOS).
  final VoidCallback? onLongPress;

  /// Whether the full-resolution layer may load once zoomed.
  final bool fullResolution;

  @override
  State<PhotoZoomView> createState() => PhotoZoomViewState();
}

/// The state of a [PhotoZoomView] (public so the viewer and tests can read and reset the zoom).
class PhotoZoomViewState extends State<PhotoZoomView> with SingleTickerProviderStateMixin {
  final TransformationController _transform = TransformationController();
  late final AnimationController _animation;
  Animation<Matrix4>? _tween;
  Offset? _doubleTapAt;
  bool _zoomed = false;
  bool _wantFull = false;

  // Two-finger pinch read straight from the pointers (owner 2026-11-25: every pinch must work).
  // The gesture arena can hand a first finger that drifts to the page swipe or the dismiss drag
  // before the second finger lands; raw pointer events never lose, so the pinch always takes.
  final Map<int, Offset> _touches = {};
  Matrix4? _pinchStart;
  double _pinchStartDistance = 1;
  Offset _pinchStartFocal = Offset.zero;
  bool _pinching = false;

  static bool get _touchPinch =>
      defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android;

  /// The current zoom (1 at fit).
  double get scale => _transform.value.getMaxScaleOnAxis();

  /// Whether the photo is zoomed in.
  bool get isZoomed => _zoomed;

  /// The transformation (tests).
  TransformationController get transformation => _transform;

  @override
  void initState() {
    super.initState();
    _animation = AnimationController(vsync: this, duration: DovoMotion.normal)
      ..addListener(() {
        final t = _tween;
        if (t != null) _transform.value = t.value;
      });
    _transform.addListener(_onTransform);
  }

  @override
  void dispose() {
    _transform.removeListener(_onTransform);
    _transform.dispose();
    _animation.dispose();
    super.dispose();
  }

  void _onTransform() {
    final zoomed = scale > 1.01;
    if (zoomed == _zoomed) return;
    setState(() {
      _zoomed = zoomed;
      if (zoomed) _wantFull = true;
    });
    widget.onZoomChanged?.call(zoomed);
  }

  void _animateTo(Matrix4 target) {
    _animation.stop();
    if (!mounted) return;
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (disable) {
      _transform.value = target;
      return;
    }
    _tween = Matrix4Tween(begin: _transform.value.clone(), end: target)
        .animate(CurvedAnimation(parent: _animation, curve: DovoMotion.curve));
    _animation.forward(from: 0);
  }

  /// Back to fit.
  void reset() => _animateTo(Matrix4.identity());

  void _onPointerDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch) return;
    _touches[event.pointer] = event.localPosition;
    if (_touches.length == 2 && !_pinching) _startPinch();
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_touches.containsKey(event.pointer)) return;
    _touches[event.pointer] = event.localPosition;
    if (_pinching && _touches.length >= 2) _updatePinch();
  }

  void _onPointerEnd(PointerEvent event) {
    if (_touches.remove(event.pointer) == null) return;
    if (_pinching && _touches.length < 2) _endPinch();
  }

  (Offset, Offset) get _pair {
    final points = _touches.values.take(2).toList();
    return (points[0], points[1]);
  }

  void _startPinch() {
    _animation.stop();
    final (a, b) = _pair;
    _pinchStart = _transform.value.clone();
    _pinchStartDistance = math.max((a - b).distance, 1);
    _pinchStartFocal = (a + b) / 2;
    setState(() => _pinching = true);
    widget.onPinchChanged?.call(true);
  }

  void _updatePinch() {
    final start = _pinchStart;
    final box = context.findRenderObject() as RenderBox?;
    if (start == null || box == null) return;
    final (a, b) = _pair;
    final focal = (a + b) / 2;
    final startScale = start.getMaxScaleOnAxis();
    final startTranslation = start.getTranslation();
    // A little give past the limits (it springs back on release), like the system photo viewer.
    final s = (startScale * (a - b).distance / _pinchStartDistance).clamp(0.8, photoViewerMaxScale * 1.15);
    // The point of the photo that was under the fingers stays under them.
    final sceneX = (_pinchStartFocal.dx - startTranslation.x) / startScale;
    final sceneY = (_pinchStartFocal.dy - startTranslation.y) / startScale;
    final size = box.size;
    double tx = focal.dx - sceneX * s;
    double ty = focal.dy - sceneY * s;
    if (s >= 1) {
      tx = tx.clamp(size.width - size.width * s, 0.0);
      ty = ty.clamp(size.height - size.height * s, 0.0);
    } else {
      tx = (size.width - size.width * s) / 2;
      ty = (size.height - size.height * s) / 2;
    }
    _transform.value = Matrix4.identity()
      ..translateByDouble(tx, ty, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  void _endPinch() {
    setState(() => _pinching = false);
    _pinchStart = null;
    widget.onPinchChanged?.call(false);
    final s = scale;
    if (s < 1.01) {
      reset();
    } else if (s > photoViewerMaxScale) {
      // Settle back to the largest zoom around the centre of the view.
      final box = context.findRenderObject() as RenderBox?;
      final t = _transform.value.getTranslation();
      final centre = box == null ? Offset.zero : box.size.center(Offset.zero);
      final sceneX = (centre.dx - t.x) / s, sceneY = (centre.dy - t.y) / s;
      const m = photoViewerMaxScale;
      final size = box?.size ?? Size.zero;
      final tx = (centre.dx - sceneX * m).clamp(size.width - size.width * m, 0.0);
      final ty = (centre.dy - sceneY * m).clamp(size.height - size.height * m, 0.0);
      _animateTo(Matrix4.identity()
        ..translateByDouble(tx, ty, 0, 1)
        ..scaleByDouble(m, m, 1, 1));
    }
  }

  /// Zooms to [targetScale] keeping [focal] (in the view's coordinates) under the finger.
  void zoomTo(double targetScale, Offset focal) {
    final s = targetScale.clamp(1.0, photoViewerMaxScale);
    final x = -focal.dx * (s - 1);
    final y = -focal.dy * (s - 1);
    _animateTo(Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(s, s, 1, 1));
  }

  /// A double tap: zoom in at the last double-tap point, or back to fit.
  void toggleZoom([Offset? at]) {
    if (_zoomed) {
      reset();
      return;
    }
    final box = context.findRenderObject() as RenderBox?;
    final centre = box == null ? Offset.zero : box.size.center(Offset.zero);
    zoomTo(photoViewerDoubleTapScale, at ?? _doubleTapAt ?? centre);
  }

  @override
  void didUpdateWidget(PhotoZoomView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id) {
      _transform.value = Matrix4.identity();
      _wantFull = false;
    } else if (oldWidget.quarterTurns != widget.quarterTurns) {
      // A turned photo starts again from fit.
      _animation.stop();
      _transform.value = Matrix4.identity();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.entry.item;
    final platform = Theme.of(context).platform;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    final full = widget.fullResolution && _wantFull && widget.entry.canDecodeFullResolution(platform);
    final base = widget.thumbnail(
      item,
      key: ValueKey('photo-viewer-image-${item.id.value}'),
      placeholder: const DovoIcon(DovoIcons.photo, color: DovoColors.textMuted, size: 40),
    );
    return LayoutBuilder(builder: (context, constraints) {
      Widget? fullLayer;
      if (full) {
        final longest = math.max(item.width, item.height);
        final screen = (math.max(constraints.maxWidth, constraints.maxHeight) * dpr * photoViewerDoubleTapScale).ceil();
        final cap = math.min(photoViewerFullResolutionCap, math.max(screen, 1));
        final resize = longest <= 0 || longest > cap;
        final ImageProvider provider = FileImage(File(widget.entry.filePath!));
        final ImageProvider image = resize
            ? ResizeImage(provider,
                width: item.width >= item.height ? cap : null,
                height: item.width >= item.height ? null : cap,
                policy: ResizeImagePolicy.fit)
            : provider;
        fullLayer = Image(
          key: const ValueKey('photo-viewer-full'),
          image: image,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          excludeFromSemantics: true,
          // A file the engine can't decode keeps the large thumbnail underneath.
          errorBuilder: (context, error, stack) => const SizedBox.shrink(),
          frameBuilder: (context, child, frame, sync) => frame == null && !sync ? const SizedBox.shrink() : child,
        );
      }
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
        onDoubleTap: toggleZoom,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _touchPinch ? _onPointerDown : null,
          onPointerMove: _touchPinch ? _onPointerMove : null,
          onPointerUp: _touchPinch ? _onPointerEnd : null,
          onPointerCancel: _touchPinch ? _onPointerEnd : null,
          // At fit on a touch screen the viewer has nothing to pan or scale, but its scale
          // recogniser would still join the arena and, sitting deeper than the page swipe, win a
          // quick flick whose first move passes the pan slop: the swipe was lost. It takes no
          // pointers until the photo is zoomed in.
          child: IgnorePointer(
            ignoring: _touchPinch && !_zoomed,
            child: InteractiveViewer(
              transformationController: _transform,
              minScale: 0.8,
              maxScale: photoViewerMaxScale * 1.15,
              // Touch pinches are read from the pointers above; trackpads and mice keep the built-in zoom.
              scaleEnabled: !_touchPinch,
              panEnabled: _zoomed && !_pinching,
              clipBehavior: Clip.none,
              child: SizedBox(
                width: constraints.maxWidth,
                height: constraints.maxHeight,
                child: RotatedBox(
                  key: const ValueKey('photo-viewer-rotation'),
                  quarterTurns: widget.quarterTurns,
                  child: Stack(fit: StackFit.expand, children: [
                    base,
                    if (fullLayer != null) fullLayer,
                  ]),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}
