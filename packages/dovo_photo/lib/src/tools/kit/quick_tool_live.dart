// The live layer of a photo tool's preview: while a finger moves something (a photo in its slot, a
// slider, a colour), the tool's own chain is drawn by Flutter over the preview's screen-size copies
// of the photos, at the screen's rate and with no engine call. When the finger lifts the engine
// renders once and the preview cross-fades to it. The chain is the one the preview (and, at full
// size, the export) runs, so the live picture has the same geometry: the same shapes, the same part
// of each photo in the same place.
//
// [QuickLiveScene.of] reads a chain that starts from a canvas into steps Flutter draws: filled and
// outlined shapes (with the chain's compositing operators), shadows, layers of a photo (their crops
// and resize become one source and destination rectangle), text, and blurs: a photo, or the whole
// picture, made small and grown back. A blur is the engine's own: each of its resizes runs on the
// GPU with the engine's filter, weights and edge rule (shaders/quick_resample.frag), so a blurred
// backdrop looks the same live as rendered. A chain with an operation it can't draw (a look table,
// a matte, a turn, a resize in linear light) has no live scene; that tool's preview simply renders
// when the finger lifts.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dovo_render/image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// One step of a live scene.
sealed class QuickLiveStep {
  const QuickLiveStep();
}

/// A filled or (with [stroke] > 0) outlined [path] in [colour].
final class QuickLiveShape extends QuickLiveStep {
  /// The shape.
  const QuickLiveShape(this.path, this.colour, {this.stroke = 0, this.mode = BlendMode.srcOver});

  /// Its outline, in the picture's pixels.
  final Path path;

  /// Its colour.
  final Color colour;

  /// The outline's width (0: filled).
  final double stroke;

  /// How it combines with what is under it.
  final BlendMode mode;
}

/// The soft shadow [path] casts, moved by [offset] and blurred by [sigma].
final class QuickLiveShadow extends QuickLiveStep {
  /// The shadow.
  const QuickLiveShadow(this.path, this.offset, this.sigma, this.colour);

  /// The shape casting it.
  final Path path;

  /// Where the shadow falls.
  final Offset offset;

  /// Its blur.
  final double sigma;

  /// Its colour.
  final Color colour;
}

/// One resize of the engine's, run on the GPU: the part [window] of a picture made [width] x
/// [height] with [filter].
@immutable
final class QuickLiveResize {
  /// The resize.
  const QuickLiveResize(this.window, this.width, this.height, this.filter);

  /// The part resized, in the picture's pixels.
  final Rect window;

  /// The new size.
  final int width, height;

  /// How it is resampled.
  final ImageResizeFilter filter;

  @override
  bool operator ==(Object other) =>
      other is QuickLiveResize && other.window == window && other.width == width && other.height == height && other.filter == filter;

  @override
  int get hashCode => Object.hash(window, width, height, filter);
}

/// The part [src] of input [input] drawn into [dst]; with [resizes], the input is first resized by
/// each in turn as the engine does (a photo made small and grown back: a blur), and [src] is the
/// part of the last one's result, drawn pixel for pixel.
final class QuickLiveImage extends QuickLiveStep {
  /// The layer.
  const QuickLiveImage(this.input, this.src, this.dst, {this.mode = BlendMode.srcOver, this.opacity = 1, this.resizes = const []});

  /// The input.
  final int input;

  /// The part drawn: of the input, or of the last resize's result.
  final Rect src;

  /// Where it goes, in the picture's pixels.
  final Rect dst;

  /// How it combines with what is under it.
  final BlendMode mode;

  /// Its opacity.
  final double opacity;

  /// The resizes made before it is drawn.
  final List<QuickLiveResize> resizes;
}

/// [text] set at [at], [size] pixels high, lines broken at [maxWidth] (0: never).
final class QuickLiveText extends QuickLiveStep {
  /// The text.
  const QuickLiveText(this.text, this.at, this.size, this.maxWidth, this.align, this.colour);

  /// What it says.
  final String text;

  /// Its first line's top left.
  final Offset at;

  /// Its size.
  final double size;

  /// Where lines break.
  final double maxWidth;

  /// How lines line up.
  final TextAlign align;

  /// Its colour.
  final Color colour;
}

/// Everything drawn so far made [width] x [height] with [down] and grown back with [up]: the
/// engine's blur of the whole picture.
final class QuickLiveShrink extends QuickLiveStep {
  /// The blur.
  const QuickLiveShrink(this.width, this.height, this.down, this.up);

  /// The size it is made.
  final int width, height;

  /// How it is made small.
  final ImageResizeFilter down;

  /// How it is grown back.
  final ImageResizeFilter up;
}

/// A chain's picture as steps Flutter draws: [width] x [height] pixels on [background].
@immutable
final class QuickLiveScene {
  const QuickLiveScene._(this.width, this.height, this.background, this.steps);

  /// The picture's size.
  final int width, height;

  /// The canvas's colour.
  final Color background;

  /// What is drawn, in order.
  final List<QuickLiveStep> steps;

  /// Width over height.
  double get aspect => width / height;

  /// Whether it resizes on the GPU, which needs [loadQuickLiveResizer] done first.
  bool get resizes => steps.any((s) => s is QuickLiveShrink || (s is QuickLiveImage && s.resizes.isNotEmpty));

  /// The scene of [chain] over inputs of [inputs] sizes (upright copies); null when the chain
  /// doesn't start from a canvas or does something a live scene can't draw.
  static QuickLiveScene? of(ImageChain chain, List<Size> inputs) {
    final canvas = chain.canvas;
    if (canvas == null || canvas.width <= 0 || canvas.height <= 0) return null;
    final steps = <QuickLiveStep>[];
    ImageResize? shrunk;
    for (final op in chain.ops) {
      switch (op) {
        case ImageOrient(orientation: 0) || ImageConvert() || ImageProfile():
          break;
        case ImageShape():
          final shape = _shape(op);
          if (shape == null) return null;
          steps.add(shape);
        case ImageShadow():
          steps.add(QuickLiveShadow(_path(op.path, op.rule), Offset(op.dx, op.dy), op.sigma, _colour(op.colour)));
        case ImageLayer():
          if (op.input < 0 || op.input >= inputs.length) return null;
          final layer = _layer(op, inputs[op.input]);
          if (layer == null) return null;
          steps.add(layer);
        case ImageText():
          if (_mode(op.paint) == null) return null;
          steps.add(QuickLiveText(
            op.text,
            Offset(op.x, op.y),
            op.size,
            op.maxWidth,
            switch (op.align) {
              ImageTextAlign.start => TextAlign.left,
              ImageTextAlign.centre => TextAlign.center,
              ImageTextAlign.end => TextAlign.right,
            },
            _colour(op.colour),
          ));
        case ImageResize(:final width, :final height, :final filter, linearLight: false):
          // The whole picture made small and grown back: a blur.
          if (shrunk == null && width < canvas.width && height < canvas.height) {
            shrunk = op;
          } else if (shrunk != null && width == canvas.width && height == canvas.height) {
            steps.add(QuickLiveShrink(shrunk.width, shrunk.height, shrunk.filter, filter));
            shrunk = null;
          } else {
            return null;
          }
        default:
          return null;
      }
    }
    if (shrunk != null) return null;
    return QuickLiveScene._(canvas.width, canvas.height, _colour(canvas.colour), List.unmodifiable(steps));
  }

  static QuickLiveShape? _shape(ImageShape s) {
    final mode = _mode(s.paint);
    if (mode == null) return null;
    final c = _colour(s.colour);
    return QuickLiveShape(_path(s.path, s.rule), c.withValues(alpha: c.a * s.paint.opacity), stroke: s.strokeWidth, mode: mode);
  }

  /// A layer as one rectangle of its input drawn into one of the picture: sampled by the GPU when
  /// it is resized once (moved, zoomed), resized as the engine does when more than once (a blur).
  static QuickLiveImage? _layer(ImageLayer l, Size input) {
    final mode = _mode(l.paint);
    if (mode == null || input.isEmpty) return null;
    // The part shown, in the input's pixels; the same in the latest resize's result.
    var src = Offset.zero & input;
    var part = src;
    var size = input;
    final resizes = <QuickLiveResize>[];
    var linear = false;
    for (final op in l.ops) {
      switch (op) {
        case ImageOrient(orientation: 0) || ImageConvert() || ImageProfile():
          break;
        case ImageCrop(:final x, :final y, :final width, :final height):
          final (kx, ky) = (src.width / size.width, src.height / size.height);
          src = Rect.fromLTWH(src.left + x * kx, src.top + y * ky, width * kx, height * ky);
          part = Rect.fromLTWH(part.left + x, part.top + y, width.toDouble(), height.toDouble());
          size = Size(width.toDouble(), height.toDouble());
        case ImageResize(:final width, :final height, :final filter):
          resizes.add(QuickLiveResize(part, width, height, filter));
          linear |= op.linearLight;
          part = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
          size = part.size;
        default:
          return null;
      }
    }
    final dst = Rect.fromLTWH(l.x.toDouble(), l.y.toDouble(), size.width, size.height);
    if (resizes.length < 2) return QuickLiveImage(l.input, src, dst, mode: mode, opacity: l.paint.opacity);
    if (linear) return null;
    return QuickLiveImage(l.input, part, dst, mode: mode, opacity: l.paint.opacity, resizes: List.unmodifiable(resizes));
  }
}

/// The GPU program the live layer resizes with, once [loadQuickLiveResizer] has loaded it.
ui.FragmentProgram? _resizer;

/// Loads the GPU program the live layer's resizes run (a scene that [QuickLiveScene.resizes] is
/// drawn once it is done) from [asset] (this package's own tests name it without the package).
Future<void> loadQuickLiveResizer({String asset = 'packages/dovo_photo/shaders/quick_resample.frag'}) async =>
    _resizer ??= await ui.FragmentProgram.fromAsset(asset);

/// Whether [loadQuickLiveResizer] is done.
bool get quickLiveResizerLoaded => _resizer != null;

/// [r] of [image], made by the GPU as the engine makes it.
ui.Image _resize(ui.Image image, QuickLiveResize r) {
  final shader = _resizer!.fragmentShader()
    ..setFloat(0, image.width.toDouble())
    ..setFloat(1, image.height.toDouble())
    ..setFloat(2, r.window.left)
    ..setFloat(3, r.window.top)
    ..setFloat(4, r.window.right)
    ..setFloat(5, r.window.bottom)
    ..setFloat(6, r.width.toDouble())
    ..setFloat(7, r.height.toDouble())
    ..setFloat(8, r.filter.index.toDouble())
    ..setImageSampler(0, image);
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(Rect.fromLTWH(0, 0, r.width.toDouble(), r.height.toDouble()), Paint()..shader = shader);
  final picture = recorder.endRecording();
  final out = picture.toImageSync(r.width, r.height);
  picture.dispose();
  shader.dispose();
  return out;
}

Color _colour(ImageColour c) => Color.from(alpha: c.a.clamp(0.0, 1.0), red: c.r.clamp(0.0, 1.0), green: c.g.clamp(0.0, 1.0), blue: c.b.clamp(0.0, 1.0));

/// The Flutter blend of [p]: its operator, or its colour blend over the picture; null when both
/// are set (a live scene doesn't draw that).
BlendMode? _mode(ImagePaint p) {
  final op = switch (p.operator) {
    ImageOperator.clear => BlendMode.clear,
    ImageOperator.copy => BlendMode.src,
    ImageOperator.destination => BlendMode.dst,
    ImageOperator.sourceOver => BlendMode.srcOver,
    ImageOperator.destinationOver => BlendMode.dstOver,
    ImageOperator.sourceIn => BlendMode.srcIn,
    ImageOperator.destinationIn => BlendMode.dstIn,
    ImageOperator.sourceOut => BlendMode.srcOut,
    ImageOperator.destinationOut => BlendMode.dstOut,
    ImageOperator.sourceAtop => BlendMode.srcATop,
    ImageOperator.destinationAtop => BlendMode.dstATop,
    ImageOperator.xor => BlendMode.xor,
    ImageOperator.lighter => BlendMode.plus,
  };
  if (p.blend == ImageBlend.normal) return op;
  if (p.operator != ImageOperator.sourceOver) return null;
  return switch (p.blend) {
    ImageBlend.normal => BlendMode.srcOver,
    ImageBlend.multiply => BlendMode.multiply,
    ImageBlend.screen => BlendMode.screen,
    ImageBlend.overlay => BlendMode.overlay,
    ImageBlend.darken => BlendMode.darken,
    ImageBlend.lighten => BlendMode.lighten,
    ImageBlend.colorDodge => BlendMode.colorDodge,
    ImageBlend.colorBurn => BlendMode.colorBurn,
    ImageBlend.hardLight => BlendMode.hardLight,
    ImageBlend.softLight => BlendMode.softLight,
    ImageBlend.difference => BlendMode.difference,
    ImageBlend.exclusion => BlendMode.exclusion,
    ImageBlend.hue => BlendMode.hue,
    ImageBlend.saturation => BlendMode.saturation,
    ImageBlend.color => BlendMode.color,
    ImageBlend.luminosity => BlendMode.luminosity,
  };
}

/// [p] as a Flutter path filled by [rule].
Path _path(ImagePath p, ImageFillRule rule) {
  final path = Path()..fillType = rule == ImageFillRule.evenOdd ? PathFillType.evenOdd : PathFillType.nonZero;
  RRect rounded(double x, double y, double w, double h, double r) {
    final k = math.max(0.0, math.min(r, math.min(w, h) / 2));
    return RRect.fromRectXY(Rect.fromLTWH(x, y, w, h), k, k);
  }

  for (final (verb, v) in p.commands) {
    switch (verb) {
      case 0:
        path.moveTo(v[0], v[1]);
      case 1:
        path.lineTo(v[0], v[1]);
      case 2:
        path.quadraticBezierTo(v[0], v[1], v[2], v[3]);
      case 3:
        path.cubicTo(v[0], v[1], v[2], v[3], v[4], v[5]);
      case 4:
        path.close();
      case 5:
        path.arcTo(Rect.fromCenter(center: Offset(v[0], v[1]), width: 2 * v[2], height: 2 * v[3]), v[4], v[5] - v[4], false);
      case 6:
        path.addRect(Rect.fromLTWH(v[0], v[1], v[2], v[3]));
      case 7:
        path.addRRect(rounded(v[0], v[1], v[2], v[3], v[4]));
      case 8:
        path.addOval(Rect.fromCenter(center: Offset(v[0], v[1]), width: 2 * v[2], height: 2 * v[3]));
      case 9:
        final (x, y, w, h, r, t) = (v[0], v[1], v[2], v[3], v[4], v[5]);
        path.addPath(
          Path.combine(PathOperation.difference, Path()..addRRect(rounded(x, y, w, h, r)), Path()..addRRect(rounded(x + t, y + t, w - 2 * t, h - 2 * t, r - t))),
          Offset.zero,
        );
    }
  }
  return path;
}

/// Draws [scene] fitted to its box, each input from [images] (the same order as the chain's).
class QuickLivePainter extends CustomPainter {
  /// The painter.
  const QuickLivePainter(this.scene, this.images, {this.filterQuality = FilterQuality.medium});

  /// What to draw.
  final QuickLiveScene scene;

  /// The inputs.
  final List<ui.Image> images;

  /// How the picture is sampled into its box: the rendered preview's.
  final FilterQuality filterQuality;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Rect.fromLTWH(0, 0, scene.width.toDouble(), scene.height.toDouble());
    var recorder = ui.PictureRecorder();
    // Each part in a layer of its own, so a clearing operator never reaches past the picture.
    var c = Canvas(recorder, bounds)
      ..saveLayer(bounds, Paint())
      ..drawRect(bounds, Paint()..color = scene.background);
    for (final step in scene.steps) {
      if (step is! QuickLiveShrink) {
        _draw(c, step);
        continue;
      }
      // The whole picture so far, made small and grown back as the engine does; the next part
      // starts from it.
      c.restore();
      final picture = recorder.endRecording();
      final whole = picture.toImageSync(scene.width, scene.height);
      picture.dispose();
      final small = _resize(whole, QuickLiveResize(bounds, step.width, step.height, step.down));
      whole.dispose();
      final back = _resize(small, QuickLiveResize(Rect.fromLTWH(0, 0, step.width.toDouble(), step.height.toDouble()), scene.width, scene.height, step.up));
      small.dispose();
      recorder = ui.PictureRecorder();
      c = Canvas(recorder, bounds)
        ..saveLayer(bounds, Paint())
        ..drawImage(back, Offset.zero, Paint());
      back.dispose();
    }
    c.restore();
    // Made at the picture's size and drawn into the box as the rendered preview is, so the two
    // differ only where their pixels do.
    final done = recorder.endRecording();
    final picture = done.toImageSync(scene.width, scene.height);
    done.dispose();
    canvas.drawImageRect(picture, bounds, Offset.zero & size, Paint()..filterQuality = filterQuality);
    picture.dispose();
  }

  void _draw(Canvas c, QuickLiveStep step) {
    switch (step) {
      case QuickLiveShape():
        _shape(c, step);
      case QuickLiveShadow(:final path, :final offset, :final sigma, :final colour):
        c.drawPath(
          path.shift(offset),
          Paint()
            ..color = colour
            ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma),
        );
      case QuickLiveImage():
        if (step.input >= images.length) return;
        final paint = Paint()
          ..filterQuality = FilterQuality.medium
          ..color = Color.from(alpha: step.opacity.clamp(0.0, 1.0), red: 0, green: 0, blue: 0)
          ..blendMode = step.mode;
        c.drawImageRect(step.resizes.isEmpty ? images[step.input] : _resized(images[step.input], step.resizes), step.src, step.dst, paint);
      case QuickLiveText():
        final painter = TextPainter(
          text: TextSpan(text: step.text, style: TextStyle(fontSize: step.size, color: step.colour, height: 1.2)),
          textAlign: step.align,
          textDirection: TextDirection.ltr,
        );
        if (step.maxWidth > 0) {
          painter.layout(minWidth: step.maxWidth, maxWidth: step.maxWidth);
        } else {
          painter.layout();
        }
        painter
          ..paint(c, step.at)
          ..dispose();
      case QuickLiveShrink():
        break;
    }
  }

  /// [image] resized by each of [resizes] in turn. A layer's resizes don't change while a finger
  /// moves it, so the last result of each input is kept.
  static ui.Image _resized(ui.Image image, List<QuickLiveResize> resizes) {
    final kept = _kept[image];
    if (kept != null && listEquals(kept.resizes, resizes)) return kept.image;
    var out = image;
    for (final r in resizes) {
      final next = _resize(out, r);
      if (!identical(out, image)) out.dispose();
      out = next;
    }
    kept?.image.dispose();
    _kept[image] = (resizes: resizes, image: out);
    return out;
  }

  static final _kept = Expando<({List<QuickLiveResize> resizes, ui.Image image})>();

  void _shape(Canvas c, QuickLiveShape s) => c.drawPath(
        s.path,
        Paint()
          ..color = s.colour
          ..blendMode = s.mode
          ..style = s.stroke > 0 ? PaintingStyle.stroke : PaintingStyle.fill
          ..strokeWidth = s.stroke,
      );

  @override
  bool shouldRepaint(QuickLivePainter old) => !identical(old.scene, scene) || !_same(old.images, images) || old.filterQuality != filterQuality;

  static bool _same(List<ui.Image> a, List<ui.Image> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }
}
