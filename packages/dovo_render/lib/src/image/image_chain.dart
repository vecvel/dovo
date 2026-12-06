// A whole job on pictures for the image engine: what it starts from, the operations in order and
// how the result is saved. [ImageChain.encode] writes it in the core's recipe format, version 1
// (packages/dovo_engine/core/image/src/recipe/mod.rs), in one buffer: no call into the
// engine per operation. Coordinates are pixels of the picture at that point in the chain.

import 'dart:convert';
import 'dart:typed_data';

/// A colour, each component 0 to 1, in the picture's own space.
///
/// See ARCH §12.8.
final class ImageColour {
  /// Red, green, blue and alpha (opaque when left out).
  const ImageColour(this.r, this.g, this.b, [this.a = 1]);

  /// Opaque black.
  static const black = ImageColour(0, 0, 0);

  /// Opaque white.
  static const white = ImageColour(1, 1, 1);

  /// Nothing.
  static const transparent = ImageColour(0, 0, 0, 0);

  /// Red.
  final double r;

  /// Green.
  final double g;

  /// Blue.
  final double b;

  /// Alpha: 0 transparent, 1 opaque.
  final double a;

  @override
  bool operator ==(Object other) => other is ImageColour && other.r == r && other.g == g && other.b == b && other.a == a;

  @override
  int get hashCode => Object.hash(r, g, b, a);
}

/// Separable blend modes, in the core's order.
///
/// See ARCH §12.8.
enum ImageBlend {
  /// The colour painted.
  normal,
  /// The colours multiplied: darker.
  multiply,
  /// Inverted, multiplied and inverted: lighter.
  screen,
  /// Multiply or screen by the backdrop.
  overlay,
  /// The darker of the two.
  darken,
  /// The lighter of the two.
  lighten,
  /// The backdrop brightened by the colour.
  colorDodge,
  /// The backdrop darkened by the colour.
  colorBurn,
  /// Multiply or screen by the colour.
  hardLight,
  /// A softer hard light.
  softLight,
  /// The difference of the two.
  difference,
  /// A softer difference.
  exclusion,
  /// The colour's hue with the backdrop's saturation and luminosity.
  hue,
  /// The colour's saturation.
  saturation,
  /// The colour's hue and saturation.
  color,
  /// The colour's luminosity.
  luminosity,
}

/// Compositing operators, in the core's order.
///
/// See ARCH §12.8.
enum ImageOperator {
  /// Nothing left.
  clear,
  /// The source only.
  copy,
  /// The backdrop only.
  destination,
  /// The source over the backdrop.
  sourceOver,
  /// The backdrop over the source.
  destinationOver,
  /// The source where the backdrop is.
  sourceIn,
  /// The backdrop where the source is.
  destinationIn,
  /// The source where the backdrop isn't.
  sourceOut,
  /// The backdrop where the source isn't.
  destinationOut,
  /// The source over the backdrop, only where the backdrop is.
  sourceAtop,
  /// The backdrop over the source, only where the source is.
  destinationAtop,
  /// Each where the other is not.
  xor,
  /// The two added.
  lighter,
}

/// How something is painted over the picture.
///
/// See ARCH §12.8.
final class ImagePaint {
  /// Normal colours, source over, opaque by default.
  const ImagePaint({this.blend = ImageBlend.normal, this.operator = ImageOperator.sourceOver, this.opacity = 1});

  /// How the colours mix.
  final ImageBlend blend;

  /// How the coverage combines.
  final ImageOperator operator;

  /// 0 to 1.
  final double opacity;
}

/// Which areas of a path with crossing or nested outlines are inside.
///
/// See ARCH §12.8.
enum ImageFillRule {
  /// Inside where the outlines wind around a point other than zero times.
  nonZero,

  /// Inside where a point is within an odd number of outlines.
  evenOdd,
}

/// How pixels between samples are read when a picture is turned or warped.
///
/// See ARCH §12.8.
enum ImageSampling {
  /// The nearest pixel.
  nearest,

  /// The four nearest, weighed.
  bilinear,

  /// The sixteen nearest, weighed: smoothest.
  bicubic,
}

/// What fills the area a turn or warp brings in from outside the picture.
///
/// See ARCH §12.8.
final class ImageEdge {
  /// The nearest pixel of the picture, repeated.
  const ImageEdge.nearest()
      : colour = ImageColour.transparent,
        _kind = 0;

  /// A colour.
  const ImageEdge.colour(this.colour) : _kind = 1;

  /// The colour, for [ImageEdge.colour].
  final ImageColour colour;
  final int _kind;
}

/// How a picture is resampled to a new size.
///
/// See ARCH §12.8.
enum ImageResizeFilter {
  /// The nearest pixel: hard edges, pixel art.
  nearest,

  /// Linear: soft.
  bilinear,

  /// Catmull-Rom cubic: sharp.
  catmullRom,

  /// Mitchell-Netravali cubic: balanced.
  mitchell,

  /// Lanczos, three lobes: sharpest, for photos.
  lanczos3,

  /// Box averages: fast, for large reductions.
  area,
}

/// Standard colour spaces a picture converts into.
///
/// See ARCH §12.8.
enum ImageColourSpace {
  /// sRGB: the web's and most screens'.
  srgb,

  /// Display P3: the wide gamut of phone cameras and screens.
  displayP3,

  /// Rec. 2020 primaries.
  rec2020,

  /// sRGB primaries, linear light.
  linearSrgb,

  /// Gray with sRGB's curve.
  graySrgb,

  /// Gray, linear light.
  linearGray,
}

/// How colours outside the target space are brought in.
///
/// See ARCH §12.8.
enum ImageIntent {
  /// Everything compressed together: smooth, for photos.
  perceptual,

  /// Colours inside kept, the rest clipped; white points matched.
  relativeColorimetric,

  /// Vivid: for graphics.
  saturation,

  /// Colours inside kept exactly, white points not matched (proofs).
  absoluteColorimetric,
}

/// An outline: moves, lines, curves, arcs and whole shapes (y down).
///
/// See ARCH §12.8.
final class ImagePath {
  final List<(int, List<double>)> _commands = [];

  /// The commands so far.
  int get length => _commands.length;

  /// The commands in order: a verb (0 move, 1 line, 2 quadratic, 3 cubic, 4 close, 5 arc, 6 rect,
  /// 7 rounded rect, 8 ellipse, 9 border) and its numbers, as the methods below take them.
  Iterable<(int, List<double>)> get commands => _commands;

  /// Starts an outline at (x, y).
  ImagePath moveTo(double x, double y) => _add(0, [x, y]);

  /// A straight line to (x, y).
  ImagePath lineTo(double x, double y) => _add(1, [x, y]);

  /// A quadratic curve through control point (cx, cy) to (x, y).
  ImagePath quadTo(double cx, double cy, double x, double y) => _add(2, [cx, cy, x, y]);

  /// A cubic curve through two control points to (x, y).
  ImagePath cubicTo(double c1x, double c1y, double c2x, double c2y, double x, double y) => _add(3, [c1x, c1y, c2x, c2y, x, y]);

  /// Closes the outline back to its start.
  ImagePath close() => _add(4, const []);

  /// An elliptical arc around (cx, cy) from angle [from] to [to] (radians, clockwise on screen).
  ImagePath arc(double cx, double cy, double rx, double ry, double from, double to) => _add(5, [cx, cy, rx, ry, from, to]);
  /// A rectangle.
  ImagePath rect(double x, double y, double width, double height) => _add(6, [x, y, width, height]);

  /// A rectangle with rounded corners.
  ImagePath roundedRect(double x, double y, double width, double height, double radius) => _add(7, [x, y, width, height, radius]);

  /// An ellipse around (cx, cy).
  ImagePath ellipse(double cx, double cy, double rx, double ry) => _add(8, [cx, cy, rx, ry]);

  /// A frame [width] thick inside the rounded rectangle.
  ImagePath border(double x, double y, double w, double h, double radius, double width) => _add(9, [x, y, w, h, radius, width]);

  ImagePath _add(int verb, List<double> values) {
    _commands.add((verb, values));
    return this;
  }

  void _write(_Writer w) {
    w.u32(_commands.length);
    for (final (verb, values) in _commands) {
      w.u8(verb);
      values.forEach(w.f64);
    }
  }
}

/// One operation of a chain.
///
/// See ARCH §12.8.
sealed class ImageOp {
  /// An operation.
  const ImageOp();

  void _write(_Writer w);
}

/// The rectangle at ([x], [y]) of [width] x [height].
///
/// See ARCH §12.8.
final class ImageCrop extends ImageOp {
  /// Crops to the rectangle.
  const ImageCrop(this.x, this.y, this.width, this.height);

  /// Left edge.
  final int x;

  /// Top edge.
  final int y;

  /// Width.
  final int width;

  /// Height.
  final int height;

  @override
  void _write(_Writer w) => w.record(0x10, (b) => [x, y, width, height].forEach(b.u32));
}

/// The picture at [width] x [height].
///
/// See ARCH §12.8.
final class ImageResize extends ImageOp {
  /// Resizes with [filter], in linear light when [linearLight] (truer for bright detail, slower).
  const ImageResize(this.width, this.height, {this.filter = ImageResizeFilter.lanczos3, this.linearLight = false});

  /// The new width.
  final int width;

  /// The new height.
  final int height;

  /// How it is resampled.
  final ImageResizeFilter filter;

  /// Whether it resamples in linear light.
  final bool linearLight;

  @override
  void _write(_Writer w) => w.record(0x11, (b) {
        b
          ..u32(width)
          ..u32(height)
          ..u8(filter.index)
          ..flag(linearLight);
      });
}

/// Turns or mirrors as an EXIF orientation (1-8) does; [ImageOrient.upright] applies the input's
/// own, so the picture is shown as the camera meant.
///
/// See ARCH §12.8.
final class ImageOrient extends ImageOp {
  /// The turn or mirror EXIF [orientation] says.
  const ImageOrient(this.orientation) : assert(orientation >= 1 && orientation <= 8);

  /// The input's own orientation.
  const ImageOrient.upright() : orientation = 0;

  /// Mirrored left to right.
  static const flipHorizontal = ImageOrient(2);

  /// Half a turn.
  static const rotate180 = ImageOrient(3);

  /// Mirrored top to bottom.
  static const flipVertical = ImageOrient(4);

  /// A quarter turn clockwise.
  static const rotate90 = ImageOrient(6);

  /// A quarter turn anticlockwise.
  static const rotate270 = ImageOrient(8);

  /// 1-8 as EXIF; 0 the input's own.
  final int orientation;

  @override
  void _write(_Writer w) => w.record(0x12, (b) => b.u8(orientation));
}

/// A turn by any angle (clockwise); [expand] grows the picture to hold the whole turned picture.
///
/// See ARCH §12.8.
final class ImageRotate extends ImageOp {
  /// Turns by [degrees].
  const ImageRotate(this.degrees, {this.expand = true, this.sampling = ImageSampling.bicubic, this.edge = const ImageEdge.colour(ImageColour.transparent)});

  /// Clockwise.
  final double degrees;

  /// Whether the picture grows to hold the corners (otherwise it keeps its size).
  final bool expand;

  /// How pixels are read.
  final ImageSampling sampling;

  /// What fills the corners.
  final ImageEdge edge;

  @override
  void _write(_Writer w) => w.record(0x13, (b) {
        b
          ..f64(degrees)
          ..flag(expand)
          ..u8(sampling.index)
          ..edge(edge);
      });
}

/// The quadrilateral [corners] (top left, top right, bottom right, bottom left) made a rectangle
/// of [width] x [height] (null: from the corners).
///
/// See ARCH §12.8.
final class ImagePerspective extends ImageOp {
  /// Straightens the quadrilateral.
  const ImagePerspective(this.corners, {this.width, this.height, this.sampling = ImageSampling.bicubic});

  /// x, y of each corner: eight numbers (the engine refuses fewer).
  final List<double> corners;

  /// The result's width (null: from the corners).
  final int? width;

  /// The result's height (null: from the corners).
  final int? height;

  /// How pixels are read.
  final ImageSampling sampling;

  @override
  void _write(_Writer w) => w.record(0x14, (b) {
        corners.forEach(b.f64);
        b
          ..u32(width ?? 0)
          ..u32(height ?? 0)
          ..u8(sampling.index);
      });
}

/// A [width] x [height] picture whose pixel (x, y) is read from the input at [map] times (x, y, 1)
/// (a 3x3 homography, row by row).
///
/// See ARCH §12.8.
final class ImageWarp extends ImageOp {
  /// Warps through [map].
  const ImageWarp(this.width, this.height, this.map, {this.sampling = ImageSampling.bicubic, this.edge = const ImageEdge.colour(ImageColour.transparent)});

  /// The result's width.
  final int width;

  /// The result's height.
  final int height;

  /// From the result's pixels to the input's: nine numbers (the engine refuses fewer).
  final List<double> map;

  /// How pixels are read.
  final ImageSampling sampling;

  /// What fills pixels read from outside the input.
  final ImageEdge edge;

  @override
  void _write(_Writer w) => w.record(0x15, (b) {
        b
          ..u32(width)
          ..u32(height);
        map.forEach(b.f64);
        b
          ..u8(sampling.index)
          ..edge(edge);
      });
}

/// Converts into a standard space (from the picture's profile, or sRGB without one).
///
/// See ARCH §12.8.
final class ImageConvert extends ImageOp {
  /// Converts into [space].
  const ImageConvert(this.space, {this.intent = ImageIntent.perceptual});

  /// The target.
  final ImageColourSpace space;

  /// How colours outside it come in.
  final ImageIntent intent;

  @override
  void _write(_Writer w) => w.record(0x16, (b) => b
    ..u8(space.index)
    ..u8(intent.index));
}

/// Converts into the space an ICC profile describes (a printer's, a display's).
///
/// See ARCH §12.8.
final class ImageProfile extends ImageOp {
  /// Converts into the space [icc] describes.
  const ImageProfile(this.icc, {this.intent = ImageIntent.perceptual});

  /// The ICC profile's bytes.
  final Uint8List icc;

  /// How colours outside it come in.
  final ImageIntent intent;

  @override
  void _write(_Writer w) => w.record(0x17, (b) => b
    ..u8(intent.index)
    ..bytes(icc));
}

/// A look from a `.cube` file's text.
///
/// See ARCH §12.8.
final class ImageLut extends ImageOp {
  /// Applies the look.
  const ImageLut(this.cube);

  /// The `.cube` file's text.
  final String cube;

  @override
  void _write(_Writer w) => w.record(0x18, (b) => b.bytes(utf8.encode(cube)));
}

/// A filled (or, with [strokeWidth] > 0, outlined) shape.
///
/// See ARCH §12.8.
final class ImageShape extends ImageOp {
  /// Paints [path] in [colour].
  const ImageShape(this.path, this.colour, {this.rule = ImageFillRule.nonZero, this.strokeWidth = 0, this.paint = const ImagePaint()});

  /// The outline.
  final ImagePath path;

  /// Its colour.
  final ImageColour colour;

  /// Which areas are inside.
  final ImageFillRule rule;

  /// The outline's width; 0 fills the shape.
  final double strokeWidth;

  /// How it is painted.
  final ImagePaint paint;

  @override
  void _write(_Writer w) => w.record(0x20, (b) {
        b
          ..paint(paint)
          ..colour(colour)
          ..u8(rule.index)
          ..f64(strokeWidth);
        path._write(b);
      });
}

/// The shadow a shape casts, offset and blurred ([sigma] pixels), drawn under what follows.
///
/// See ARCH §12.8.
final class ImageShadow extends ImageOp {
  /// The shadow of [path].
  const ImageShadow(this.path, {this.dx = 0, this.dy = 0, this.sigma = 8, this.colour = const ImageColour(0, 0, 0, 0.5), this.rule = ImageFillRule.nonZero});

  /// The shape casting it.
  final ImagePath path;

  /// Offset right.
  final double dx;

  /// Offset down.
  final double dy;

  /// The blur's radius (a Gaussian's sigma), 0 to 500.
  final double sigma;

  /// Its colour.
  final ImageColour colour;

  /// Which areas of the shape are inside.
  final ImageFillRule rule;

  @override
  void _write(_Writer w) => w.record(0x21, (b) {
        b
          ..f64(dx)
          ..f64(dy)
          ..f32(sigma)
          ..colour(colour)
          ..u8(rule.index);
        path._write(b);
      });
}

/// Another input (its [frame]), worked on by its own [ops], painted at ([x], [y]).
///
/// See ARCH §12.8.
final class ImageLayer extends ImageOp {
  /// Paints input [input] at ([x], [y]).
  const ImageLayer(this.input, {this.frame = 0, this.x = 0, this.y = 0, this.ops = const [], this.paint = const ImagePaint()});

  /// The input.
  final int input;

  /// Its frame.
  final int frame;

  /// Where its left edge goes.
  final int x;

  /// Where its top edge goes.
  final int y;

  /// What is done to it first (layers nest up to four deep).
  final List<ImageOp> ops;

  /// How it is painted.
  final ImagePaint paint;

  @override
  void _write(_Writer w) => w.record(0x22, (b) {
        b
          ..u16(input)
          ..u32(frame)
          ..i32(x)
          ..i32(y)
          ..paint(paint);
        for (final op in ops) {
          op._write(b);
        }
      });
}

/// What of a matte's picture says where to keep.
///
/// See ARCH §12.8.
enum ImageMatteSource {
  /// Its opacity.
  alpha,

  /// Its lightness.
  luminance,
}

/// Keeps the picture where another input (stretched to the picture's size) is opaque or light.
///
/// See ARCH §12.8.
final class ImageMatte extends ImageOp {
  /// Keeps what input [input] says.
  const ImageMatte(this.input, {this.source = ImageMatteSource.alpha, this.invert = false});

  /// The matte's input.
  final int input;

  /// What of it counts.
  final ImageMatteSource source;

  /// Keeps the rest instead.
  final bool invert;

  @override
  void _write(_Writer w) => w.record(0x23, (b) => b
    ..u16(input)
    ..u8(source.index)
    ..flag(invert));
}

/// Keeps the picture's subject (people, animals, things in front), or with [invert] the rest
/// (ImageFeatures.subject). The subject's edge follows the picture's own (hair, fur).
///
/// See ARCH §12.8.
final class ImageSubject extends ImageOp {
  /// Keeps the subject, or the rest.
  const ImageSubject({this.invert = false, this.keepText = false});

  /// Keeps the rest instead.
  final bool invert;

  /// Keeps the text near the subject with it (a caption, a sign held up, print on a poster), which
  /// subject models leave out; all text when there is no subject (ImageFeatures.findText).
  final bool keepText;

  @override
  void _write(_Writer w) => w.record(0x24, (b) => b.u8((invert ? 1 : 0) | (keepText ? 2 : 0)));
}

/// How a text block's lines line up.
///
/// See ARCH §12.8.
enum ImageTextAlign {
  /// At the start (left in left-to-right scripts).
  start,

  /// Centred.
  centre,

  /// At the end.
  end,
}

/// Text set by the platform (ImageFeatures.text): its first line's top left at ([x], [y]), lines
/// broken at [maxWidth] (0: only at line breaks). [font] is a font file's path or a font's name
/// (empty: the system font).
///
/// See ARCH §12.8.
final class ImageText extends ImageOp {
  /// Sets [text].
  const ImageText(this.text,
      {this.x = 0, this.y = 0, this.size = 32, this.maxWidth = 0, this.align = ImageTextAlign.start, this.colour = ImageColour.white, this.font = '', this.paint = const ImagePaint()});

  /// The text (UTF-8 is kept as written; line breaks break lines).
  final String text;

  /// A font file's path or a font's name (empty: the system font).
  final String font;

  /// The block's left edge.
  final double x;

  /// The first line's top.
  final double y;

  /// The font size in pixels.
  final double size;

  /// Where lines break (0: only at line breaks).
  final double maxWidth;

  /// How lines line up.
  final ImageTextAlign align;

  /// Its colour.
  final ImageColour colour;

  /// How it is painted.
  final ImagePaint paint;

  @override
  void _write(_Writer w) => w.record(0x25, (b) {
        [x, y, size, maxWidth].forEach(b.f64);
        b
          ..u8(align.index)
          ..colour(colour)
          ..paint(paint);
        final f = utf8.encode(font);
        b
          ..u16(f.length)
          ..bytes(f);
        final t = utf8.encode(text);
        b
          ..u32(t.length)
          ..bytes(t);
      });
}

/// The formats the engine saves.
///
/// See ARCH §12.8.
enum ImageFileFormat {
  /// JPEG (baseline or progressive).
  jpeg,

  /// PNG (also animated).
  png,

  /// GIF (also animated).
  gif,

  /// Windows bitmap.
  bmp,

  /// TIFF.
  tiff,

  /// Windows icon, one picture per size.
  ico,

  /// HEIC, through the platform (ImageFeatures.writeHeic).
  heic,
}

/// What a saved file keeps of the input's metadata.
///
/// See ARCH §12.8.
enum ImageMetadataKeep {
  /// Everything the input has.
  all,

  /// Everything but where it was taken.
  noLocation,

  /// Only the colour profile (and the orientation it needs).
  colourOnly,
}

/// What of the input is saved: one picture, an animation, or one file per frame.
///
/// See ARCH §12.8.
enum ImageFrames {
  /// One picture (an animation's first frame).
  still,

  /// An animation (GIF or PNG).
  animation,

  /// One file per frame.
  each,
}

/// How much of a JPEG's colour detail is kept.
///
/// See ARCH §12.8.
enum ImageSubsampling {
  /// A quarter: the smallest files.
  s420,

  /// Half, across.
  s422,

  /// All of it.
  s444,
}

/// How hard a PNG is compressed.
///
/// See ARCH §12.8.
enum ImagePngEffort {
  /// Quickly.
  fast,

  /// Balanced.
  normal,

  /// The smallest file.
  best,
}

/// How a TIFF's samples are compressed.
///
/// See ARCH §12.8.
enum ImageTiffCompression {
  /// Not compressed.
  none,

  /// LZW.
  lzw,

  /// Deflate.
  deflate,
}

/// A bitmap's bits per pixel.
///
/// See ARCH §12.8.
enum ImageBmpDepth {
  /// The smallest that keeps the picture.
  auto,

  /// A palette (8 bits or fewer).
  palette,

  /// 24-bit colour.
  rgb24,

  /// 32-bit colour with alpha.
  rgba32,
}

/// How a palette's missing colours are approximated.
///
/// See ARCH §12.8.
enum ImageDither {
  /// The nearest colour.
  none,

  /// A regular pattern.
  ordered,

  /// Error diffusion: smoothest.
  floydSteinberg,
}

/// How a chain's result is saved.
///
/// See ARCH §12.8.
final class ImageOutput {
  /// Saved as [format]; the other settings apply where the format has them.
  const ImageOutput(
    this.format, {
    this.quality = 90,
    this.keep = ImageMetadataKeep.noLocation,
    this.frames = ImageFrames.still,
    this.subsampling = ImageSubsampling.s420,
    this.progressive = false,
    this.effort = ImagePngEffort.normal,
    this.compression = ImageTiffCompression.deflate,
    this.predictor = true,
    this.bmpDepth = ImageBmpDepth.auto,
    this.colours = 0,
    this.dither = ImageDither.floydSteinberg,
    this.loops,
    this.iconSizes = const [],
  })  : assert(quality >= 1 && quality <= 100),
        assert(colours == 0 || (colours >= 2 && colours <= 256));

  /// The file's format.
  final ImageFileFormat format;

  /// 1 (smallest) to 100 (best): JPEG and HEIC.
  final int quality;
  /// What of the metadata is kept.
  final ImageMetadataKeep keep;

  /// What of the input is saved.
  final ImageFrames frames;

  /// A JPEG's colour detail.
  final ImageSubsampling subsampling;

  /// A progressive JPEG (coarse to fine while loading).
  final bool progressive;

  /// How hard a PNG is compressed.
  final ImagePngEffort effort;

  /// A TIFF's compression.
  final ImageTiffCompression compression;

  /// A TIFF's horizontal predictor (smaller for photos).
  final bool predictor;

  /// A bitmap's depth.
  final ImageBmpDepth bmpDepth;

  /// A palette of at most this many colours (PNG, BMP, TIFF; GIF always has one); 0: none.
  final int colours;
  /// How a palette approximates.
  final ImageDither dither;

  /// Times an animation plays after the first (0: forever); null: as the input says, or once.
  final int? loops;

  /// An icon's sizes (1 to 256); empty: the picture's own size.
  final List<int> iconSizes;
}

/// A frame of an animation the chain makes: an input's frame shown for [delay].
///
/// See ARCH §12.8.
final class ImageFrameRef {
  /// Input [input]'s frame [frame], for [delay].
  const ImageFrameRef(this.input, this.frame, this.delay);

  /// The input.
  final int input;

  /// Its frame.
  final int frame;

  /// How long it shows.
  final Duration delay;
}

/// What a chain starts from, its operations in order and how it is saved.
///
/// See ARCH §12.8.
final class ImageChain {
  /// Starts from input [input]'s frame [frame] (the inputs are handed in with the chain).
  ImageChain.input({int input = 0, int frame = 0, List<ImageOp> ops = const [], this.output, this.frames = const []})
      : _base = _InputBase(input, frame),
        ops = List.unmodifiable(ops);

  /// Starts from a plain [width] x [height] canvas.
  ImageChain.canvas(int width, int height,
      {ImageColour colour = ImageColour.transparent, bool alpha = true, List<ImageOp> ops = const [], this.output, this.frames = const []})
      : _base = _CanvasBase(width, height, colour, alpha),
        ops = List.unmodifiable(ops);

  ImageChain._(this._base, this.ops, this.output, this.frames);

  final Object _base;

  /// The canvas the chain starts from (its size, colour and whether it keeps alpha); null when it
  /// starts from an input.
  ({int width, int height, ImageColour colour, bool alpha})? get canvas => switch (_base) {
        _CanvasBase(:final width, :final height, :final colour, :final alpha) => (width: width, height: height, colour: colour, alpha: alpha),
        _ => null,
      };

  /// The operations, in order.
  final List<ImageOp> ops;

  /// How it is saved (null: previews only).
  final ImageOutput? output;

  /// An animation's frames (empty: the input's own frames).
  final List<ImageFrameRef> frames;

  /// The chain with [op] added at the end.
  ImageChain then(ImageOp op) => ImageChain._(_base, List.unmodifiable([...ops, op]), output, frames);

  /// The chain saved as [output] says.
  ImageChain savedAs(ImageOutput output) => ImageChain._(_base, ops, output, frames);

  /// The chain in the core's recipe format, version 1.
  Uint8List encode() {
    final w = _Writer()
      ..bytes(const [0x44, 0x56, 0x49, 0x52]) // "DVIR"
      ..u16(1)
      ..u16(0);
    switch (_base) {
      case _InputBase(:final input, :final frame):
        w.record(0x01, (b) => b
          ..u8(0)
          ..u16(input)
          ..u32(frame));
      case _CanvasBase(:final width, :final height, :final colour, :final alpha):
        w.record(0x01, (b) => b
          ..u8(1)
          ..u32(width)
          ..u32(height)
          ..colour(colour)
          ..flag(alpha));
    }
    final o = output;
    if (o != null) {
      w.record(0x02, (b) {
        b
          ..u8(o.format.index + 1)
          ..u8(o.quality)
          ..u8(o.keep.index)
          ..u8(o.frames.index)
          ..u8(o.subsampling.index)
          ..flag(o.progressive)
          ..u8(o.effort.index)
          ..u8(o.compression.index)
          ..flag(o.predictor)
          ..u8(o.bmpDepth.index)
          ..u16(o.colours)
          ..u8(o.dither.index)
          ..i32(o.loops ?? -1)
          ..u8(o.iconSizes.length);
        o.iconSizes.forEach(b.u16);
      });
    }
    if (frames.isNotEmpty) {
      w.record(0x03, (b) {
        b.u32(frames.length);
        for (final f in frames) {
          b
            ..u16(f.input)
            ..u32(f.frame)
            ..u32(f.delay.inMilliseconds);
        }
      });
    }
    for (final op in ops) {
      op._write(w);
    }
    return w.take();
  }
}

final class _InputBase {
  const _InputBase(this.input, this.frame);
  final int input, frame;
}

final class _CanvasBase {
  const _CanvasBase(this.width, this.height, this.colour, this.alpha);
  final int width, height;
  final ImageColour colour;
  final bool alpha;
}

/// Little-endian bytes in one growing buffer.
final class _Writer {
  Uint8List _buf = Uint8List(256);
  late ByteData _data = ByteData.sublistView(_buf);
  int _at = 0;

  void _room(int n) {
    if (_at + n <= _buf.length) return;
    var size = _buf.length * 2;
    while (size < _at + n) {
      size *= 2;
    }
    _buf = Uint8List(size)..setRange(0, _at, _buf);
    _data = ByteData.sublistView(_buf);
  }

  void u8(int v) {
    _room(1);
    _buf[_at++] = v;
  }

  void flag(bool v) => u8(v ? 1 : 0);

  void u16(int v) {
    _room(2);
    _data.setUint16(_at, v, Endian.little);
    _at += 2;
  }

  void u32(int v) {
    _room(4);
    _data.setUint32(_at, v, Endian.little);
    _at += 4;
  }

  void i32(int v) {
    _room(4);
    _data.setInt32(_at, v, Endian.little);
    _at += 4;
  }

  void f32(double v) {
    _room(4);
    _data.setFloat32(_at, v, Endian.little);
    _at += 4;
  }

  void f64(double v) {
    _room(8);
    _data.setFloat64(_at, v, Endian.little);
    _at += 8;
  }

  void bytes(List<int> b) {
    _room(b.length);
    _buf.setRange(_at, _at + b.length, b);
    _at += b.length;
  }

  void colour(ImageColour c) => [c.r, c.g, c.b, c.a].forEach(f32);

  void paint(ImagePaint p) {
    u8(p.blend.index);
    u8(p.operator.index);
    f32(p.opacity);
  }

  void edge(ImageEdge e) {
    u8(e._kind);
    colour(e.colour);
  }

  /// A record: [tag], its length, then what [body] writes.
  void record(int tag, void Function(_Writer b) body) {
    u8(tag);
    final lengthAt = _at;
    u32(0);
    final start = _at;
    body(this);
    _data.setUint32(lengthAt, _at - start, Endian.little);
  }

  Uint8List take() => Uint8List.sublistView(_buf, 0, _at);
}
