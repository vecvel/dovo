// Remove background's touch-ups on the preview: an erase and a restore brush, and magic cutout.
//
// While a touch-up is chosen the preview shows the photo as it will be cut: what is kept over the
// background chosen (a checkerboard for clear), and what is removed tinted, or hidden to show the
// background. One finger paints; the stroke is drawn here, in Flutter, while the finger is down,
// with no engine call, and a loupe beside the finger (never under it) shows it close up. When the
// finger lifts the stroke becomes one step of the edits (undone and redone on its own) and the
// engine renders the cut-out once. Two fingers pan and zoom the preview instead of painting.
//
// Magic cutout keeps the things the system found in front of the photo that the user taps: the
// first tap keeps only that thing, a tap on another adds it, a tap on a kept one drops it. Things
// not kept are washed lighter so they can be found again.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../image_engine.dart';
import '../kit/quick_tool_gesture.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_link.dart' show quickPictureRect;
import '../kit/quick_tool_widgets.dart' show QuickCheckerPainter, decodeQuickPixels;
import '../kit/quick_tool_zoom.dart';
import 'cutout_mask.dart';
import 'cutout_store.dart';

/// A touch-up.
enum CutoutTool {
  /// Paints parts away.
  erase('Erase'),

  /// Paints the photo's own pixels back.
  restore('Restore'),

  /// Keeps the things tapped.
  magic('Magic cutout');

  const CutoutTool(this.label);

  /// The chip label.
  final String label;

  /// Whether it is a brush.
  bool get brush => this != magic;
}

/// How the parts removed show while touching up.
enum CutoutView {
  /// The photo tinted.
  tinted('Tinted'),

  /// Not at all: the background (a checkerboard for clear).
  hidden('Checkerboard');

  const CutoutView(this.label);

  /// The chip label.
  final String label;
}

/// The tint over the parts removed.
const Color cutoutTint = Color(0x8CB20710);

/// A stroke drawn before its mask is ready: what the finger did, in shares of the photo.
typedef _Stroke = ({List<Offset> points, double radius, double softness, bool restores});

/// Keys of the touch-ups (tests).
abstract final class CutoutKeys {
  /// The layer over the preview.
  static const layer = ValueKey('cutout-layer');

  /// The loupe.
  static const loupe = ValueKey('cutout-loupe');
}

/// The touch-up layer over Remove background's preview for [photo] ([aspect] wide over high).
class CutoutLayer extends ConsumerStatefulWidget {
  /// The layer.
  const CutoutLayer({
    super.key,
    required this.photo,
    required this.aspect,
    required this.tool,
    required this.edits,
    required this.base,
    required this.onEdits,
    this.behind,
    this.view = CutoutView.tinted,
    this.brushSize = 36,
    this.brushSoftness = 0.5,
  });

  /// The photo touched up.
  final QuickToolInput photo;

  /// Its width over height.
  final double aspect;

  /// The touch-up chosen.
  final CutoutTool tool;

  /// The photo's edits, and what its mask starts from.
  final CutoutEdits edits;
  final CutoutBase base;

  /// Takes the edits after a stroke or a tap.
  final ValueChanged<CutoutEdits> onEdits;

  /// The colour behind the subject (ARGB; null: clear).
  final int? behind;

  /// How the parts removed show.
  final CutoutView view;

  /// The brush's width on screen, in points, and how soft its edge is (0 to 1).
  final double brushSize;
  final double brushSoftness;

  @override
  ConsumerState<CutoutLayer> createState() => _CutoutLayerState();
}

class _CutoutLayerState extends ConsumerState<CutoutLayer> {
  CutoutPhoto? _photo;
  ui.Image? _image;
  ui.Image? _mask;
  ui.Image? _wash;
  bool _failed = false;
  int _maskRun = 0;

  /// The strokes committed whose mask isn't drawn yet, and the one being painted.
  final List<_Stroke> _pending = [];
  List<Offset>? _points;
  DateTime _strokeAt = DateTime.now();

  /// Where the finger is (the layer's points, and the screen's), while painting.
  Offset? _finger;
  Offset? _fingerGlobal;
  int _pointers = 0;
  bool _pinching = false;
  Rect _picture = Rect.zero;
  Size _size = Size.zero;

  final OverlayPortalController _loupe = OverlayPortalController();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(CutoutLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.photo != widget.photo || oldWidget.base.keepText != widget.base.keepText) {
      _photo = null;
      _swap(image: null, mask: null, wash: null);
      unawaited(_load());
      return;
    }
    if (oldWidget.edits != widget.edits || oldWidget.base != widget.base) unawaited(_refresh());
    if (oldWidget.tool != widget.tool || oldWidget.edits.kept != widget.edits.kept) unawaited(_refreshWash());
  }

  @override
  void dispose() {
    _image?.dispose();
    _mask?.dispose();
    _wash?.dispose();
    super.dispose();
  }

  void _swap({required ui.Image? image, required ui.Image? mask, required ui.Image? wash}) {
    if (!identical(image, _image)) _image?.dispose();
    if (!identical(mask, _mask)) _mask?.dispose();
    if (!identical(wash, _wash)) _wash?.dispose();
    _image = image;
    _mask = mask;
    _wash = wash;
  }

  Future<void> _load() async {
    final engine = ref.read(imageEngineProvider);
    if (engine == null) return;
    final photo = widget.photo;
    try {
      final p = await CutoutStore.shared.photo(engine, photo, keepText: widget.base.keepText);
      final image = await decodeQuickPixels(p.pixels);
      if (!mounted || widget.photo != photo) {
        image.dispose();
        return;
      }
      setState(() {
        _photo = p;
        _failed = false;
        _swap(image: image, mask: _mask, wash: _wash);
      });
      await _refresh();
      await _refreshWash();
    } on Object {
      if (!mounted) return;
      setState(() => _failed = true);
      DovoToast.show(context, 'Touch-ups aren’t available for this photo.', kind: DovoToastKind.error);
    }
  }

  /// Draws the mask of the edits now shown.
  Future<void> _refresh() async {
    final engine = ref.read(imageEngineProvider);
    final p = _photo;
    if (engine == null || p == null) return;
    final run = ++_maskRun;
    final strokes = widget.edits.strokes;
    try {
      final mask = await CutoutStore.shared.mask(engine, widget.photo, p, widget.base, strokes);
      final image = await _alphaImage(mask, p.width, p.height, 255);
      if (!mounted || run != _maskRun) {
        image.dispose();
        return;
      }
      setState(() {
        _pending.clear();
        _swap(image: _image, mask: image, wash: _wash);
      });
    } on Object {
      // The engine's preview says what went wrong.
    }
  }

  /// In magic cutout, the things not kept, washed lighter.
  Future<void> _refreshWash() async {
    final p = _photo;
    final kept = widget.edits.kept;
    if (p == null || widget.tool != CutoutTool.magic || kept == null || p.things.count < 2) {
      if (_wash != null) setState(() => _swap(image: _image, mask: _mask, wash: null));
      return;
    }
    final rest = p.things.matteOf({for (var k = 1; k <= p.things.count; k++) if (!kept.contains(k)) k});
    final image = await _alphaImage(rest, p.width, p.height, 90);
    if (!mounted || widget.edits.kept != kept) {
      image.dispose();
      return;
    }
    setState(() => _swap(image: _image, mask: _mask, wash: image));
  }

  static Future<ui.Image> _alphaImage(Uint8List alpha, int w, int h, int most) {
    final rgba = cutoutWhite(alpha, most: most);
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
    return done.future;
  }

  Offset _share(Offset local) =>
      Offset(((local.dx - _picture.left) / _picture.width).clamp(0.0, 1.0), ((local.dy - _picture.top) / _picture.height).clamp(0.0, 1.0));

  /// The brush's radius as a share of the photo's longer side, at the zoom now.
  double get _radius => widget.brushSize / 2 / QuickZoomScope.of(context) / math.max(1, math.max(_picture.width, _picture.height));

  void _start(Offset local, Offset global) {
    _pointers = 1;
    _pinching = false;
    _points = [_share(local)];
    _strokeAt = DateTime.now();
    setState(() {
      _finger = local;
      _fingerGlobal = global;
    });
    _loupe.show();
  }

  void _update(QuickBandStep step) {
    final changed = step.pointers != _pointers;
    _pointers = step.pointers;
    if (step.pointers >= 2) {
      // Two fingers move the view: a stroke only just begun was the first of them.
      if (_points != null) {
        if (DateTime.now().difference(_strokeAt) > const Duration(milliseconds: 250)) _commit();
        _points = null;
        _loupe.hide();
        setState(() => _finger = null);
      }
      final control = QuickZoomScope.controlOf(context);
      if (!_pinching || changed) {
        control?.pinchStart(step.globalFocal);
        _pinching = true;
      } else {
        control?.pinchUpdate(step.globalFocal, step.scaleBy);
      }
      return;
    }
    final points = _points;
    if (points == null) return;
    points.add(_share(step.focal));
    setState(() {
      _finger = step.focal;
      _fingerGlobal = step.globalFocal;
    });
  }

  void _finish() {
    if (_points != null) _commit();
    _points = null;
    _pinching = false;
    _pointers = 0;
    _loupe.hide();
    if (mounted) setState(() => _finger = null);
  }

  /// The stroke painted becomes a step of the edits.
  void _commit() {
    final points = _points;
    if (points == null || points.isEmpty) return;
    final radius = _radius;
    // Points closer than a quarter of the brush add nothing a straight piece doesn't.
    final long = math.max(_picture.width, _picture.height);
    final step = radius * long / 4;
    final kept = <Offset>[points.first];
    for (final p in points.skip(1)) {
      final d = Offset((p.dx - kept.last.dx) * _picture.width, (p.dy - kept.last.dy) * _picture.height);
      if (d.distance >= step) kept.add(p);
    }
    if (kept.length > 1 && kept.last != points.last) kept.add(points.last);
    final restores = widget.tool == CutoutTool.restore;
    final stroke = CutoutStroke(points: List.unmodifiable(kept), radius: radius, softness: widget.brushSoftness, restores: restores);
    _pending.add((points: stroke.points, radius: radius, softness: stroke.softness, restores: restores));
    _points = null;
    widget.onEdits(widget.edits.add(stroke));
  }

  void _tap(Offset local) {
    final p = _photo;
    if (p == null || widget.tool != CutoutTool.magic || !_picture.contains(local)) return;
    final thing = p.things.pick(_share(local));
    if (thing == null) {
      DovoToast.show(context, p.things.count == 0 ? 'Nothing was found in front of this photo.' : 'Nothing to keep there. Tap a person, an animal or a thing.');
      return;
    }
    widget.onEdits(widget.edits.add(CutoutPick(cutoutPickAfterTap(widget.edits.kept, thing))));
  }

  _CutoutScene? get _scene {
    final image = _image;
    if (image == null) return null;
    final points = _points;
    return _CutoutScene(
      image: image,
      mask: _mask,
      wash: _wash,
      behind: widget.behind,
      view: widget.view,
      strokes: [
        ..._pending,
        if (points != null) (points: points, radius: _radius, softness: widget.brushSoftness, restores: widget.tool == CutoutTool.restore),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scene = _scene;
    final ready = _photo != null && _mask != null;
    return LayoutBuilder(builder: (context, box) {
      _size = box.biggest;
      _picture = quickPictureRect(_size, widget.aspect);
      final finger = _finger;
      return OverlayPortal(
        controller: _loupe,
        overlayChildBuilder: _loupeOf,
        child: Semantics(
          label: switch (widget.tool) {
            CutoutTool.erase => 'Erase brush. Paint over the photo to remove parts; two fingers move and zoom.',
            CutoutTool.restore => 'Restore brush. Paint over the photo to bring parts back; two fingers move and zoom.',
            CutoutTool.magic => 'Magic cutout. Tap a person, an animal or a thing to keep it.',
          },
          child: RawGestureDetector(
            key: CutoutKeys.layer,
            behavior: HitTestBehavior.opaque,
            gestures: {
              if (widget.tool.brush)
                // The detector owns its recognisers: it makes this one and disposes of it.
                QuickBandGestureRecognizer: GestureRecognizerFactoryWithHandlers<QuickBandGestureRecognizer>(
                  () => QuickBandGestureRecognizer(claims: (p) => widget.tool.brush && _photo != null && _picture.contains(p), eager: true, debugOwner: this),
                  (r) => r
                    ..onStart = _start
                    ..onUpdate = _update
                    ..onEnd = (_) => _finish(),
                ),
              if (widget.tool == CutoutTool.magic)
                TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  () => TapGestureRecognizer(debugOwner: this),
                  (r) => r.onTapUp = (d) => _tap(d.localPosition),
                ),
            },
            child: Stack(fit: StackFit.expand, children: [
              if (scene != null && ready)
                CustomPaint(painter: _CutoutPainter(scene, _picture, finger: finger, ring: widget.brushSize / 2 / QuickZoomScope.of(context))),
              if (!ready && !_failed) const Center(child: DovoSpinner(size: 24, semanticLabel: 'Finding what is in front')),
            ]),
          ),
        ),
      );
    });
  }

  /// The loupe beside the finger: the picture around it twice as close as the preview shows it,
  /// above the finger or, with no room there, below; never under it.
  Widget _loupeOf(BuildContext context) {
    final scene = _scene;
    final finger = _finger, global = _fingerGlobal;
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    if (scene == null || finger == null || global == null || overlay is! RenderBox || !overlay.hasSize) return const SizedBox.shrink();
    const d = 112.0;
    final at = overlay.globalToLocal(global);
    final centre = DovoEyedropperPainter.swatchCenter(at, overlay.size, diameter: d);
    final zoom = QuickZoomScope.of(this.context);
    return Positioned(
      left: centre.dx - d / 2,
      top: centre.dy - d / 2,
      width: d,
      height: d,
      child: IgnorePointer(
        child: CustomPaint(
          key: CutoutKeys.loupe,
          painter: _LoupePainter(scene, _picture, finger, scale: 2 * zoom, ring: widget.brushSize / 2 / zoom),
        ),
      ),
    );
  }
}

/// What the layer draws: the photo, its mask, the things washed lighter, the background and the
/// strokes not yet in the mask.
@immutable
final class _CutoutScene {
  const _CutoutScene({required this.image, required this.mask, required this.wash, required this.behind, required this.view, required this.strokes});

  final ui.Image image;
  final ui.Image? mask, wash;
  final int? behind;
  final CutoutView view;
  final List<_Stroke> strokes;

  void paint(Canvas canvas, Rect rect) {
    final src = Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
    final smooth = Paint()..filterQuality = FilterQuality.medium;
    canvas
      ..save()
      ..clipRect(rect);
    _background(canvas, rect);
    // What is kept.
    canvas
      ..saveLayer(rect, Paint())
      ..drawImageRect(image, src, rect, smooth);
    if (mask case final m?) canvas.drawImageRect(m, src, rect, Paint()..blendMode = BlendMode.dstIn);
    canvas.restore();
    // What is removed, tinted.
    if (view == CutoutView.tinted) {
      canvas
        ..saveLayer(rect, Paint())
        ..drawImageRect(image, src, rect, smooth);
      if (mask case final m?) canvas.drawImageRect(m, src, rect, Paint()..blendMode = BlendMode.dstOut);
      canvas
        ..drawRect(rect, Paint()
          ..color = cutoutTint
          ..blendMode = BlendMode.srcATop)
        ..restore();
    }
    if (wash case final w?) canvas.drawImageRect(w, src, rect, Paint());
    // The strokes not yet in the mask: the look they give, through their shape.
    final long = math.max(rect.width, rect.height);
    for (final s in strokes) {
      final r = s.radius * long;
      final shape = Paint()
        ..color = const Color(0xFFFFFFFF)
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = math.max(1, 2 * r - r * s.softness);
      if (s.softness > 0) shape.maskFilter = MaskFilter.blur(BlurStyle.normal, math.max(0.5, r * s.softness / 3));
      final pts = [for (final p in s.points) Offset(rect.left + p.dx * rect.width, rect.top + p.dy * rect.height)];
      canvas.saveLayer(rect, Paint());
      if (pts.length == 1) {
        canvas.drawCircle(pts.first, shape.strokeWidth / 2, shape..style = PaintingStyle.fill);
      } else {
        final path = Path()..moveTo(pts.first.dx, pts.first.dy);
        for (final p in pts.skip(1)) {
          path.lineTo(p.dx, p.dy);
        }
        canvas.drawPath(path, shape);
      }
      canvas.saveLayer(rect, Paint()..blendMode = BlendMode.srcIn);
      _background(canvas, rect);
      if (s.restores) {
        canvas.drawImageRect(image, src, rect, smooth);
      } else if (view == CutoutView.tinted) {
        canvas
          ..drawImageRect(image, src, rect, smooth)
          ..drawRect(rect, Paint()..color = cutoutTint);
      }
      canvas
        ..restore()
        ..restore();
    }
    canvas.restore();
  }

  void _background(Canvas canvas, Rect rect) {
    final behind = this.behind;
    if (behind != null) {
      canvas.drawRect(rect, Paint()..color = Color(behind));
      return;
    }
    canvas
      ..save()
      ..translate(rect.left, rect.top);
    const QuickCheckerPainter().paint(canvas, rect.size);
    canvas.restore();
  }
}

void _ring(Canvas canvas, Offset at, double r) {
  canvas
    ..drawCircle(
        at,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = const Color(0x99000000))
    ..drawCircle(
        at,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const Color(0xFFFFFFFF));
}

class _CutoutPainter extends CustomPainter {
  _CutoutPainter(this.scene, this.picture, {this.finger, required this.ring});

  final _CutoutScene scene;
  final Rect picture;
  final Offset? finger;
  final double ring;

  @override
  void paint(Canvas canvas, Size size) {
    scene.paint(canvas, picture);
    if (finger case final f?) _ring(canvas, f, ring);
  }

  @override
  bool shouldRepaint(_CutoutPainter old) => true;
}

class _LoupePainter extends CustomPainter {
  _LoupePainter(this.scene, this.picture, this.finger, {required this.scale, required this.ring});

  final _CutoutScene scene;
  final Rect picture;
  final Offset finger;
  final double scale, ring;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;
    canvas.drawCircle(
        c,
        r + 3,
        Paint()
          ..color = const Color(0x66000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    canvas
      ..save()
      ..clipPath(Path()..addOval(Rect.fromCircle(center: c, radius: r)))
      ..drawRect(Offset.zero & size, Paint()..color = DovoColors.surface)
      ..translate(c.dx, c.dy)
      ..scale(scale)
      ..translate(-finger.dx, -finger.dy);
    scene.paint(canvas, picture);
    _ring(canvas, finger, ring);
    canvas.restore();
    canvas.drawCircle(
        c,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = DovoColors.textPrimary);
  }

  @override
  bool shouldRepaint(_LoupePainter old) => true;
}
