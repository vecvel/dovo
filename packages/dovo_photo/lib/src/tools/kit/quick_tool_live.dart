// The live layer of a photo tool's preview: while a finger moves something (a photo in its slot, a
// slider, a colour), the tool's own chain is drawn by Flutter over the preview's screen-size copies
// of the photos, at the screen's rate and with no engine call. When the finger lifts the engine
// renders once and the preview cross-fades to it. The chain is the one the preview (and, at full
// size, the export) runs, so the live picture has the same geometry: the same shapes, the same part
// of each photo in the same place.
//
// [QuickLiveScene.of] reads a chain that starts from a canvas into steps Flutter draws: filled and
// outlined shapes (with the chain's compositing operators), shadows, layers of a photo (their crops
// and resizes become one source and destination rectangle; shrinking a photo and growing it back
// becomes a blur), text, and the whole picture made small and grown back (a blur). A chain with an
// operation it can't draw (a look table, a matte, a turn) has no live scene; that tool's preview
// simply renders when the finger lifts.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dovo_render/image.dart';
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

/// The part [src] of input [input] drawn into [dst], blurred by [blur] (destination pixels).
final class QuickLiveImage extends QuickLiveStep {
  /// The layer.
  const QuickLiveImage(this.input, this.src, this.dst, {this.mode = BlendMode.srcOver, this.opacity = 1, this.blur = 0});

  /// The input.
  final int input;

  /// The part of the input, in its pixels.
  final Rect src;

  /// Where it goes, in the picture's pixels.
  final Rect dst;

  /// How it combines with what is under it.
  final BlendMode mode;

  /// Its opacity.
  final double opacity;

  /// How blurred it is.
  final double blur;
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

/// Everything drawn so far, blurred by [sigma].
final class QuickLiveBlur extends QuickLiveStep {
  /// The blur.
  const QuickLiveBlur(this.sigma);

  /// How much.
  final double sigma;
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

  /// The scene of [chain] over inputs of [inputs] sizes (upright copies); null when the chain
  /// doesn't start from a canvas or does something a live scene can't draw.
  static QuickLiveScene? of(ImageChain chain, List<Size> inputs) {
    final canvas = chain.canvas;
    if (canvas == null || canvas.width <= 0 || canvas.height <= 0) return null;
    final steps = <QuickLiveStep>[];
    (int, int)? shrunk;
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
        case ImageResize(:final width, :final height):
          // The whole picture made small and grown back: a blur.
          if (shrunk == null && width < canvas.width && height < canvas.height) {
            shrunk = (width, height);
          } else if (shrunk != null && width == canvas.width && height == canvas.height) {
            steps.add(QuickLiveBlur(0.5 * canvas.width / math.max(1, shrunk.$1)));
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

  /// A layer as one rectangle of its input drawn into one of the picture.
  static QuickLiveImage? _layer(ImageLayer l, Size input) {
    final mode = _mode(l.paint);
    if (mode == null || input.isEmpty) return null;
    var src = Offset.zero & input;
    var size = input;
    // The smallest the photo was made on the way, as a share of the part it shows.
    var least = 1.0;
    for (final op in l.ops) {
      switch (op) {
        case ImageOrient(orientation: 0) || ImageConvert() || ImageProfile():
          break;
        case ImageCrop(:final x, :final y, :final width, :final height):
          final (kx, ky) = (src.width / size.width, src.height / size.height);
          src = Rect.fromLTWH(src.left + x * kx, src.top + y * ky, width * kx, height * ky);
          size = Size(width.toDouble(), height.toDouble());
        case ImageResize(:final width, :final height):
          size = Size(width.toDouble(), height.toDouble());
          least = math.min(least, size.width / src.width);
        default:
          return null;
      }
    }
    final scale = size.width / src.width;
    // A photo made smaller and grown back: a pixel of its smallest size covers scale / least of the
    // result's, so it is blurred about that much. A photo only grown (zoomed in) is just resampled,
    // as the engine does: a blur would also fade its edges and let what is under them show.
    final blur = least < 1 && least < scale * 0.5 ? 0.5 * scale / least : 0.0;
    return QuickLiveImage(
      l.input,
      src,
      Rect.fromLTWH(l.x.toDouble(), l.y.toDouble(), size.width, size.height),
      mode: mode,
      opacity: l.paint.opacity,
      blur: blur,
    );
  }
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
  const QuickLivePainter(this.scene, this.images);

  /// What to draw.
  final QuickLiveScene scene;

  /// The inputs.
  final List<ui.Image> images;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Rect.fromLTWH(0, 0, scene.width.toDouble(), scene.height.toDouble());
    ui.Picture? done;
    var blur = 0.0;
    var from = 0;
    // Each blur of the whole picture closes a part; the next part starts from it, blurred.
    for (var i = 0; i <= scene.steps.length; i++) {
      final end = i == scene.steps.length;
      if (!end && scene.steps[i] is! QuickLiveBlur) continue;
      final recorder = ui.PictureRecorder();
      final c = Canvas(recorder, bounds)..saveLayer(bounds, Paint());
      if (done == null) {
        c.drawRect(bounds, Paint()..color = scene.background);
      } else {
        c
          ..saveLayer(bounds, Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur, tileMode: TileMode.clamp))
          ..drawPicture(done)
          ..restore();
        done.dispose();
      }
      for (final step in scene.steps.sublist(from, i)) {
        _draw(c, step);
      }
      c.restore();
      done = recorder.endRecording();
      if (!end) blur = (scene.steps[i] as QuickLiveBlur).sigma;
      from = i + 1;
    }
    canvas
      ..save()
      ..scale(size.width / scene.width, size.height / scene.height)
      ..drawPicture(done!)
      ..restore();
    done.dispose();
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
        if (step.blur <= 0) {
          c.drawImageRect(images[step.input], step.src, step.dst, paint);
          return;
        }
        _blurred(c, images[step.input], step.src, step.dst, step.blur, paint);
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
      case QuickLiveBlur():
        break;
    }
  }

  /// [src] of [image] drawn into [dst] blurred by [sigma], its edges carried on past [dst] so the
  /// blur never fades into what is outside it (as the engine's resizes clamp at the picture's edge).
  static void _blurred(Canvas c, ui.Image image, Rect src, Rect dst, double sigma, Paint paint) {
    final (kx, ky) = (dst.width / src.width, dst.height / src.height);
    final place = Float64List.fromList([kx, 0, 0, 0, 0, ky, 0, 0, 0, 0, 1, 0, dst.left - src.left * kx, dst.top - src.top * ky, 0, 1]);
    c
      ..save()
      ..clipRect(dst)
      ..drawRect(
        dst.inflate(3 * sigma),
        paint
          ..shader = ImageShader(image, TileMode.clamp, TileMode.clamp, place, filterQuality: FilterQuality.medium)
          ..imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma, tileMode: TileMode.clamp),
      )
      ..restore();
  }

  void _shape(Canvas c, QuickLiveShape s) => c.drawPath(
        s.path,
        Paint()
          ..color = s.colour
          ..blendMode = s.mode
          ..style = s.stroke > 0 ? PaintingStyle.stroke : PaintingStyle.fill
          ..strokeWidth = s.stroke,
      );

  @override
  bool shouldRepaint(QuickLivePainter old) => !identical(old.scene, scene) || !_same(old.images, images);

  static bool _same(List<ui.Image> a, List<ui.Image> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }
}
