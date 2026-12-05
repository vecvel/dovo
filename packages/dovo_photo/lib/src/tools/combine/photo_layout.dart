// Photos laid out on one picture (Combine photos, Contact sheet, Compare two photos): each photo in
// a cell it fills (cropped to it) or fits (all of it shown), with rounded corners, painted as
// layers on a canvas by the image engine. A layout is worked out once in full-size pixels as
// fractions, then made into a chain at any scale: the run's full size, or the preview's screen size
// reading the screen-size copies the preview scheduler makes (QuickPreviewRequest.onCopies), so
// the preview never reads a full-size photo.
//
// Photos are turned upright and brought into sRGB in their layer, so photos with different colour
// profiles meet in one space on the canvas.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

import '../kit/quick_tool_framing.dart';
import '../kit/quick_tool_output.dart';

/// How a photo sits in its cell.
enum QuickCellFit {
  /// Covers the cell, cropped to it.
  fill('Fill'),

  /// All of it, inside the cell.
  fit('Fit');

  const QuickCellFit(this.label);

  /// The chip label.
  final String label;
}

/// A rectangle in full-size pixels, not yet rounded.
typedef QuickBox = ({double x, double y, double w, double h});

/// One photo of a layout: chain input [input], described by [info], in [cell].
@immutable
final class QuickPlacement {
  /// The photo at chain input [input] in [cell], filling or fitting it; a fill shows the part
  /// [framing] says.
  const QuickPlacement({required this.input, required this.info, required this.cell, this.fit = QuickCellFit.fill, this.framing = QuickFraming.centred});

  /// Its input in the chain.
  final int input;

  /// What it says about itself (its upright size).
  final ImageFileInfo info;

  /// Its cell.
  final QuickBox cell;

  /// Fill or fit.
  final QuickCellFit fit;

  /// The part of the photo a fill shows.
  final QuickFraming framing;

  /// This placement as chain input [input].
  QuickPlacement asInput(int input) => QuickPlacement(input: input, info: info, cell: cell, fit: fit, framing: framing);
}

/// Photos on a canvas: its size, colour and the photos in their cells, all in full-size pixels.
@immutable
final class QuickLayout {
  /// A [width] x [height] canvas of [background] holding [placements], their corners rounded by
  /// [radius] pixels.
  const QuickLayout({required this.width, required this.height, required this.background, required this.placements, this.radius = 0});

  /// The canvas's width.
  final double width;

  /// The canvas's height.
  final double height;

  /// What shows between and around the photos.
  final ImageColour background;

  /// The photos.
  final List<QuickPlacement> placements;

  /// The photos' corner radius.
  final double radius;

  /// The canvas at [scale], in whole pixels.
  (int, int) sizeAt(double scale) => (math.max(1, (width * scale).round()), math.max(1, (height * scale).round()));

  /// The scale that makes the canvas at most [pixels] large (never more than full size).
  double scaleFor(int pixels) => math.min(1.0, math.sqrt(pixels / (width * height)));

  /// The chain painting the layout at [scale], then [extra] (captions, a divider; in pixels at that
  /// scale). With [copies] the inputs are the preview's copies, described by [inputs] in input
  /// order: already upright and in sRGB.
  ImageChain chainAt(double scale, {bool copies = false, List<ImageFileInfo>? inputs, List<ImageOp> extra = const []}) {
    final (w, h) = sizeAt(scale);
    final ops = <ImageOp>[];
    for (final p in placements) {
      final drawn = quickCellDrawing(p, scale, copies: copies, source: inputs == null || p.input >= inputs.length ? null : inputs[p.input]);
      if (drawn == null) continue;
      ops.add(ImageLayer(p.input, x: drawn.x, y: drawn.y, ops: drawn.ops));
      final r = radius * scale;
      if (r >= 0.5) {
        // The cell's corners painted back in the background (clear on a clear canvas).
        ops.add(ImageShape(
          ImagePath()
            ..rect(drawn.x.toDouble(), drawn.y.toDouble(), drawn.w.toDouble(), drawn.h.toDouble())
            ..roundedRect(drawn.x.toDouble(), drawn.y.toDouble(), drawn.w.toDouble(), drawn.h.toDouble(), math.min(r, math.min(drawn.w, drawn.h) / 2)),
          background,
          rule: ImageFillRule.evenOdd,
          paint: const ImagePaint(operator: ImageOperator.copy),
        ));
      }
    }
    return ImageChain.canvas(w, h, colour: background, alpha: background.a < 1, ops: [...ops, ...extra]);
  }

  /// The most pixels one photo is drawn at, at [scale] (before a fill's crop, zoomed as far as its
  /// framing says): the size of the preview's copies.
  int largestPhotoAt(double scale) {
    var most = 0;
    for (final p in placements) {
      // A zoomed-in fill shows a part of its photo larger: its copy is larger too, in steps of
      // two so a pinch doesn't make a new copy at every step (the preview caps it at its size).
      final zoom = p.fit == QuickCellFit.fill && p.framing.zoom > 1 ? math.pow(2, (math.log(p.framing.zoom) / math.ln2).ceil()).toDouble() : 1.0;
      final s = quickCellScale(p, scale) * zoom;
      most = math.max(most, (p.info.displayWidth * s * p.info.displayHeight * s).ceil());
    }
    return most;
  }
}

/// How much [p]'s photo is scaled to fill or fit its cell at [scale].
double quickCellScale(QuickPlacement p, double scale) {
  final (dw, dh) = (p.info.displayWidth.toDouble(), p.info.displayHeight.toDouble());
  if (dw <= 0 || dh <= 0) return 0;
  final (sx, sy) = (p.cell.w * scale / dw, p.cell.h * scale / dh);
  return p.fit == QuickCellFit.fill ? math.max(sx, sy) : math.min(sx, sy);
}

/// Where [p]'s photo is drawn at [scale] (its top left and size in whole pixels) and the steps
/// that make it from its input, described by [source] when that is a copy of another size; null
/// when it has no size. A fill cuts its part first, so a zoomed photo is never made larger whole.
({int x, int y, int w, int h, List<ImageOp> ops})? quickCellDrawing(QuickPlacement p, double scale, {bool copies = false, ImageFileInfo? source}) {
  final s = quickCellScale(p, scale);
  if (s <= 0) return null;
  final cx = (p.cell.x * scale).round();
  final cy = (p.cell.y * scale).round();
  final cw = math.max(1, ((p.cell.x + p.cell.w) * scale).round() - cx);
  final ch = math.max(1, ((p.cell.y + p.cell.h) * scale).round() - cy);
  final info = p.info;
  final rw = math.max(1, (info.displayWidth * s).round());
  final rh = math.max(1, (info.displayHeight * s).round());
  final base = <ImageOp>[
    if (!copies) const ImageOrient.upright(),
    if (!copies && quickNeedsSrgb(info)) const ImageConvert(ImageColourSpace.srgb),
  ];
  if (p.fit == QuickCellFit.fill) {
    final input = source ?? info;
    final (iw, ih) = (input.displayWidth, input.displayHeight);
    final part = p.framing.windowOf(iw, ih, p.cell.w / p.cell.h);
    final px = part.left.round().clamp(0, iw - 1), py = part.top.round().clamp(0, ih - 1);
    final pw = part.width.round().clamp(1, iw - px), ph = part.height.round().clamp(1, ih - py);
    return (
      x: cx,
      y: cy,
      w: cw,
      h: ch,
      ops: [...base, if (pw != iw || ph != ih) ImageCrop(px, py, pw, ph), ImageResize(cw, ch)],
    );
  }
  final (w, h) = (math.min(rw, cw), math.min(rh, ch));
  return (x: cx + (cw - w) ~/ 2, y: cy + (ch - h) ~/ 2, w: w, h: h, ops: [...base, ImageResize(w, h)]);
}

/// Whether a photo described by [info] has a colour profile other than sRGB.
bool quickNeedsSrgb(ImageFileInfo info) => info.hasProfile && !(info.profile?.toLowerCase().contains('srgb') ?? false);

/// What a picture the tools make on a canvas says about itself: no profile, no details; the
/// output panel's format steps and settings take it.
ImageFileInfo quickCanvasInfo(int width, int height) => ImageFileInfo(format: 'png', width: width, height: height);

/// The median of [values] (0 for none).
double quickMedian(Iterable<double> values) {
  final sorted = values.toList()..sort();
  if (sorted.isEmpty) return 0;
  final mid = sorted.length ~/ 2;
  return sorted.length.isOdd ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

/// A new file's name without its extension: [source]'s name and [suffix] ("beach combined").
String quickNameWith(String source, String suffix) {
  final name = quickToolOutputName(source, suffix: suffix, extension: 'x');
  return name.substring(0, name.length - 2);
}
