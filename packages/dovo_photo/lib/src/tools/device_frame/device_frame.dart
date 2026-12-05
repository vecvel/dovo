// Device frame (ENGINE_TODO §3D photo tools): one or many screenshots or photos put inside a
// phone, a laptop, a browser window or a desktop window, over a gradient, a colour or nothing,
// with a soft shadow. The frames are our own plain vector drawings (rounded bodies, bezels, a
// camera dot, window bars), built from the engine's shapes and composed through the chain, so the
// preview (drawn on a screen-size copy, as the photo goes in as a layer) matches the export.
//
// The screen takes the photo's own shape where the device allows it (a tall screenshot gets a
// tall phone, a wide one a landscape phone or a laptop), or a shape chosen for that device, which
// the photo then fills from its middle. Auto picks the device from each photo's shape. The screen
// keeps the photo's pixels, up to a picture of about 24 MP.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/widgets.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_framing.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_result.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';

/// Device frame, for the catalog.
const deviceFrameTool = QuickToolDefinition(
  id: QuickToolId.deviceFrame,
  title: 'Device frame',
  description: 'Screenshots in a phone or window',
  icon: DovoIcons.deviceFrame,
  keywords: ['device', 'frame', 'mockup', 'screenshot', 'phone', 'laptop', 'browser', 'window', 'desktop', 'present', 'app store'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<DeviceFrameSettings>(tool: tool, spec: const DeviceFrameSpec(), inputs: inputs);

/// The device a photo goes in.
enum DeviceKind {
  /// Picked from each photo's shape.
  auto('Auto'),

  /// A phone, upright or on its side.
  phone('Phone'),

  /// A laptop.
  laptop('Laptop'),

  /// A browser window.
  browser('Browser'),

  /// A desktop window.
  window('Window');

  const DeviceKind(this.label);

  /// The chip label.
  final String label;
}

/// A screen shape offered for a device: width over height of the screen as the device stands
/// (a phone's turn with the photo).
@immutable
final class DeviceAspect {
  /// The shape [label], [ratio] wide over high.
  const DeviceAspect(this.label, this.ratio);

  /// The chip label.
  final String label;

  /// Width over height.
  final double ratio;

  @override
  bool operator ==(Object other) => other is DeviceAspect && other.ratio == ratio && other.label == label;

  @override
  int get hashCode => Object.hash(label, ratio);
}

/// The screen shapes each device offers besides the photo's own.
const Map<DeviceKind, List<DeviceAspect>> deviceAspects = {
  DeviceKind.phone: [DeviceAspect('19.5:9', 9 / 19.5), DeviceAspect('16:9', 9 / 16)],
  DeviceKind.laptop: [DeviceAspect('16:10', 16 / 10), DeviceAspect('16:9', 16 / 9), DeviceAspect('3:2', 3 / 2)],
  DeviceKind.browser: [DeviceAspect('16:10', 16 / 10), DeviceAspect('4:3', 4 / 3), DeviceAspect('1:1', 1)],
  DeviceKind.window: [DeviceAspect('16:10', 16 / 10), DeviceAspect('4:3', 4 / 3), DeviceAspect('1:1', 1)],
};

/// What lies behind the device.
enum DeviceBackground {
  /// A gradient, top to bottom.
  gradient('Gradient'),

  /// A colour.
  colour('Colour'),

  /// Nothing (clear where the format keeps it).
  clear('Clear');

  const DeviceBackground(this.label);

  /// The chip label.
  final String label;
}

/// A gradient behind the device.
@immutable
final class DeviceGradient {
  /// [top] to [bottom], named [label].
  const DeviceGradient(this.label, this.top, this.bottom);

  /// The chip label.
  final String label;

  /// The top colour.
  final Color top;

  /// The bottom colour.
  final Color bottom;
}

/// The gradients offered.
const List<DeviceGradient> deviceGradients = [
  DeviceGradient('Ember', Color(0xFFB20710), Color(0xFF2A0204)),
  DeviceGradient('Ocean', Color(0xFF2B5876), Color(0xFF0E1A2B)),
  DeviceGradient('Dawn', Color(0xFFF6D365), Color(0xFFFDA085)),
  DeviceGradient('Mint', Color(0xFFA8E6CF), Color(0xFF3D8C7A)),
  DeviceGradient('Mist', Color(0xFFF2F2F4), Color(0xFFC9CBD2)),
  DeviceGradient('Night', Color(0xFF434343), Color(0xFF0B0B0C)),
];

/// The frame's colours.
enum DeviceTone {
  /// A dark body and bars.
  dark('Dark'),

  /// A light body and bars.
  light('Light');

  const DeviceTone(this.label);

  /// The chip label.
  final String label;
}

/// Device frame's options.
@immutable
final class DeviceFrameSettings {
  /// The options.
  const DeviceFrameSettings({
    this.device = DeviceKind.auto,
    this.aspect,
    this.background = DeviceBackground.gradient,
    this.gradient = 0,
    this.colour = const Color(0xFFF2F2F4),
    this.tone = DeviceTone.dark,
    this.shadow = true,
    this.framings = const {},
  });

  /// The device.
  final DeviceKind device;

  /// The screen's shape (null: the photo's own, as far as the device allows).
  final DeviceAspect? aspect;

  /// What lies behind.
  final DeviceBackground background;

  /// The gradient, an index into [deviceGradients].
  final int gradient;

  /// The background colour, for [DeviceBackground.colour].
  final Color colour;

  /// The frame's colours.
  final DeviceTone tone;

  /// Whether the device casts a shadow.
  final bool shadow;

  /// The part of each photo its screen shows, where moved from the middle.
  final Map<QuickToolInput, QuickFraming> framings;

  /// The part of [photo] its screen shows.
  QuickFraming framingOf(QuickToolInput photo) => framings[photo] ?? QuickFraming.centred;

  /// A copy with the fields given; [aspect] is set with [setAspect] (null is a value).
  DeviceFrameSettings copyWith({
    DeviceKind? device,
    bool setAspect = false,
    DeviceAspect? aspect,
    DeviceBackground? background,
    int? gradient,
    Color? colour,
    DeviceTone? tone,
    bool? shadow,
    Map<QuickToolInput, QuickFraming>? framings,
  }) =>
      DeviceFrameSettings(
        device: device ?? this.device,
        aspect: setAspect ? aspect : this.aspect,
        background: background ?? this.background,
        gradient: gradient ?? this.gradient,
        colour: colour ?? this.colour,
        tone: tone ?? this.tone,
        shadow: shadow ?? this.shadow,
        framings: framings ?? this.framings,
      );

  @override
  bool operator ==(Object other) =>
      other is DeviceFrameSettings &&
      other.device == device &&
      other.aspect == aspect &&
      other.background == background &&
      other.gradient == gradient &&
      other.colour == colour &&
      other.tone == tone &&
      other.shadow == shadow &&
      mapEquals(other.framings, framings);

  @override
  int get hashCode => Object.hash(
      device, aspect, background, gradient, colour, tone, shadow, Object.hashAllUnordered(framings.entries.map((e) => Object.hash(e.key, e.value))));
}

/// Keys of Device frame's own parts (tests).
abstract final class DeviceFrameKeys {
  /// A device chip.
  static ValueKey<String> deviceChip(DeviceKind d) => ValueKey('device-frame-device-${d.name}');

  /// The screen shape row, the photo's own shape chip and a shape chip.
  static const aspect = ValueKey('device-frame-aspect');
  static const ownAspect = ValueKey('device-frame-aspect-own');
  static ValueKey<String> aspectChip(DeviceAspect a) => ValueKey('device-frame-aspect-${a.label}');

  /// A tone chip.
  static ValueKey<String> toneChip(DeviceTone t) => ValueKey('device-frame-tone-${t.name}');

  /// A background chip.
  static ValueKey<String> backgroundChip(DeviceBackground b) => ValueKey('device-frame-background-${b.name}');

  /// A gradient chip.
  static ValueKey<String> gradientChip(int i) => ValueKey('device-frame-gradient-$i');

  /// The background colour row.
  static const colour = ValueKey('device-frame-colour-row');

  /// The shadow switch.
  static const shadow = ValueKey('device-frame-shadow');

  /// The screen on the preview, where the photo is moved.
  static const screen = ValueKey('device-frame-screen');
}

/// The device for a photo of [w] × [h] under [kind]: Auto puts tall and very wide photos in a
/// phone and the rest in a laptop.
DeviceKind deviceKindFor(int w, int h, DeviceKind kind) {
  if (kind != DeviceKind.auto) return kind;
  final r = w / h;
  return r <= 0.8 || r >= 1.95 ? DeviceKind.phone : DeviceKind.laptop;
}

/// The screen's width over height for a photo of [w] × [h] in [kind] ([aspect] null: the photo's
/// own, brought into the range the device has). A phone stands the way the photo does.
double deviceScreenRatio(int w, int h, DeviceKind kind, DeviceAspect? aspect) {
  final r = w / h;
  if (kind == DeviceKind.phone) {
    final upright = r <= 1;
    final tall = aspect?.ratio ?? (upright ? r : 1 / r).clamp(0.42, 0.62);
    return upright ? tall : 1 / tall;
  }
  if (aspect case final a?) return a.ratio;
  return switch (kind) {
    DeviceKind.laptop => r.clamp(1.25, 1.8),
    _ => r.clamp(0.6, 2.4),
  };
}

/// The largest picture Device frame makes, in pixels.
const int deviceMaxPixels = 24000000;

/// The colours of a frame.
final class _Tone {
  const _Tone({required this.body, required this.edge, required this.bar, required this.field, required this.mark});

  /// The body's (rim, window) colour, its highlight, the window bar, the address field and marks.
  final ImageColour body, edge, bar, field, mark;

  static const dark = _Tone(
    body: ImageColour(0.165, 0.165, 0.18),
    edge: ImageColour(0.29, 0.29, 0.31),
    bar: ImageColour(0.17, 0.17, 0.19),
    field: ImageColour(0.24, 0.24, 0.26),
    mark: ImageColour(0.36, 0.36, 0.39),
  );

  static const light = _Tone(
    body: ImageColour(0.86, 0.86, 0.88),
    edge: ImageColour(0.96, 0.96, 0.97),
    bar: ImageColour(0.93, 0.93, 0.94),
    field: ImageColour(1, 1, 1),
    mark: ImageColour(0.77, 0.77, 0.79),
  );
}

/// The black around a screen.
const ImageColour _bezel = ImageColour(0.035, 0.035, 0.04);

/// A rectangle in pixels.
typedef DeviceRect = ({double x, double y, double w, double h});

/// A piece of a device's outline, in the device's own pixels.
sealed class _Part {
  const _Part();

  /// Adds it to [p], moved by ([dx], [dy]).
  void addTo(ImagePath p, double dx, double dy);
}

/// A rectangle, rounded by [r].
final class _Box extends _Part {
  const _Box(this.x, this.y, this.w, this.h, [this.r = 0]);

  final double x, y, w, h, r;

  DeviceRect get rect => (x: x, y: y, w: w, h: h);

  @override
  void addTo(ImagePath p, double dx, double dy) => r > 0 ? p.roundedRect(x + dx, y + dy, w, h, r) : p.rect(x + dx, y + dy, w, h);
}

/// A round dot.
final class _Dot extends _Part {
  const _Dot(this.cx, this.cy, this.r);

  final double cx, cy, r;

  @override
  void addTo(ImagePath p, double dx, double dy) => p.ellipse(cx + dx, cy + dy, r, r);
}

/// A straight line (stroked).
final class _Line extends _Part {
  const _Line(this.x0, this.y0, this.x1, this.y1);

  final double x0, y0, x1, y1;

  @override
  void addTo(ImagePath p, double dx, double dy) => p
    ..moveTo(x0 + dx, y0 + dy)
    ..lineTo(x1 + dx, y1 + dy);
}

/// A filled (or, with [stroke] > 0, outlined) shape of the device.
typedef _Shape = ({List<_Part> parts, ImageColour colour, double stroke});

_Shape _fill(ImageColour colour, List<_Part> parts) => (parts: parts, colour: colour, stroke: 0);

ImagePath _path(List<_Part> parts, double dx, double dy) {
  final p = ImagePath();
  for (final part in parts) {
    part.addTo(p, dx, dy);
  }
  return p;
}

/// A device drawn around a screen: its shapes in the device's own pixels (under the screen and
/// over it), where the screen's top left is, its corner radius and what surrounds it, the outline
/// casting the shadow, and the bounds of everything drawn.
final class _Drawing {
  _Drawing({required this.screenAt, required this.screenRadius, required this.outline, required this.bounds, this.around = _bezel});

  final (double, double) screenAt;
  final double screenRadius;
  final ImageColour around;
  final List<_Part> outline;
  final DeviceRect bounds;
  final List<_Shape> under = [], over = [];
}

DeviceRect _union(Iterable<DeviceRect> rects) {
  var (x0, y0, x1, y1) = (double.infinity, double.infinity, -double.infinity, -double.infinity);
  for (final r in rects) {
    x0 = math.min(x0, r.x);
    y0 = math.min(y0, r.y);
    x1 = math.max(x1, r.x + r.w);
    y1 = math.max(y1, r.y + r.h);
  }
  return (x: x0, y: y0, w: x1 - x0, h: y1 - y0);
}

/// A phone around a [sw] × [sh] screen: a rounded body with a thin rim and its highlight, a black
/// bezel, a camera dot, and buttons on the long sides.
_Drawing _phone(double sw, double sh, _Tone tone) {
  final upright = sw <= sh;
  final short = math.min(sw, sh), long = math.max(sw, sh);
  final t = 0.045 * short; // bezel
  final rim = 0.014 * short;
  final inset = t + rim;
  final bw = sw + 2 * inset, bh = sh + 2 * inset;
  final r = 0.15 * (short + 2 * inset);
  final body = _Box(0, 0, bw, bh, r);
  // Buttons stand out of the long sides, under the body.
  final bt = 0.012 * short, out = 0.008 * short;
  final buttons = [
    for (final (right, at, len) in [(true, 0.22, 0.1), (false, 0.18, 0.06), (false, 0.27, 0.1)])
      upright ? _Box(right ? bw - bt + out : -out, at * long, bt, len * long, bt / 2) : _Box(at * long, right ? -out : bh - bt + out, len * long, bt, bt / 2),
  ];
  final d = _Drawing(
    screenAt: (inset, inset),
    screenRadius: math.max(0, r - inset),
    outline: [body],
    bounds: _union([body.rect, for (final b in buttons) b.rect]),
  );
  final hl = 0.003 * short;
  // The camera: a dot in the screen's top as the phone stands.
  final (cx, cy) = upright ? (bw / 2, inset + 0.03 * short) : (inset + 0.03 * short, bh / 2);
  d.under
    ..add(_fill(tone.body, buttons))
    ..add(_fill(tone.body, [body]))
    ..add(_fill(_bezel, [_Box(rim, rim, bw - 2 * rim, bh - 2 * rim, r - rim)]));
  d.over
    ..add((parts: [_Box(hl / 2, hl / 2, bw - hl, bh - hl, r - hl / 2)], colour: tone.edge, stroke: hl))
    ..add(_fill(_bezel, [_Dot(cx, cy, 0.016 * short)]));
  return d;
}

/// A laptop around a [sw] × [sh] screen: a lid with a thin rim, a black bezel with a camera dot,
/// and the base below, wider, with its highlight and the groove to open it by.
_Drawing _laptop(double sw, double sh, _Tone tone) {
  final side = 0.03 * sw, top = 0.04 * sw, bottom = 0.05 * sw, rim = 0.006 * sw;
  final lw = sw + 2 * (side + rim), lh = sh + top + bottom + 2 * rim;
  final lr = 0.025 * sw;
  final lid = _Box(0, 0, lw, lh, lr);
  final bw = lw * 1.16, bh = 0.034 * sw;
  final bx = (lw - bw) / 2;
  final base = _Box(bx, lh, bw, bh, bh / 2);
  final d = _Drawing(screenAt: (side + rim, top + rim), screenRadius: 0.006 * sw, outline: [lid, base], bounds: _union([lid.rect, base.rect]));
  d.under
    ..add(_fill(tone.body, [lid]))
    ..add(_fill(_bezel, [_Box(rim, rim, lw - 2 * rim, lh - 2 * rim, lr - rim)]))
    ..add(_fill(tone.body, [base]));
  d.over
    ..add(_fill(const ImageColour(0.16, 0.16, 0.18), [_Dot(lw / 2, rim + top / 2, 0.0045 * sw)]))
    ..add(_fill(tone.edge, [_Box(bx + bh / 2, lh, bw - bh, bh * 0.28)]))
    ..add(_fill(tone.mark, [_Box(lw / 2 - 0.07 * sw, lh, 0.14 * sw, bh * 0.38, bh * 0.19)]));
  return d;
}

/// A browser or desktop window around a [sw] × [sh] page: a rounded body with a bar on top, three
/// dots and an address field for a browser; minimise, maximise and close marks for a window.
_Drawing _window(double sw, double sh, _Tone tone, {required bool browser}) {
  final u = math.max(sw, sh * 1.2);
  final bar = (browser ? 0.06 : 0.045) * u, b = 0.004 * u;
  final ww = sw + 2 * b, wh = sh + bar + b;
  final r = 0.016 * u;
  final body = _Box(0, 0, ww, wh, r);
  final d = _Drawing(screenAt: (b, bar), screenRadius: math.max(0, r - b), outline: [body], bounds: body.rect, around: tone.bar);
  d.under.add(_fill(tone.bar, [body]));
  final mid = bar / 2;
  if (browser) {
    final dot = 0.0062 * u;
    final fw = math.min(0.5 * ww, ww - 0.24 * u), fh = 0.56 * bar;
    d.over
      ..add(_fill(tone.mark, [for (var i = 0; i < 3; i++) _Dot(0.025 * u + i * 0.02 * u, mid, dot)]))
      ..add(_fill(tone.field, [_Box((ww - fw) / 2, mid - fh / 2, fw, fh, fh / 2)]));
  } else {
    final g = 0.011 * u, line = 0.0022 * u, cell = 0.034 * u;
    final x3 = ww - 0.03 * u, x2 = x3 - cell, x1 = x2 - cell;
    d.over
      ..add(_fill(tone.mark, [_Box(x1 - g / 2, mid - line / 2, g, line)]))
      ..add((parts: [_Box(x2 - g / 2, mid - g / 2, g, g)], colour: tone.mark, stroke: line))
      ..add((
        parts: [_Line(x3 - g / 2, mid - g / 2, x3 + g / 2, mid + g / 2), _Line(x3 + g / 2, mid - g / 2, x3 - g / 2, mid + g / 2)],
        colour: tone.mark,
        stroke: line
      ));
  }
  return d;
}

/// Where a photo goes in its device: the drawing (moved by [ox], [oy]), the picture's size, the
/// screen's top left and size in whole pixels, and the screen's shape.
typedef _Layout = ({_Drawing d, double ox, double oy, int width, int height, int sx, int sy, int sw, int sh, double ratio});

/// The layout for a [w] × [h] photo under [s].
_Layout _layout(int w, int h, DeviceFrameSettings s) {
  final kind = deviceKindFor(w, h, s.device);
  final ratio = deviceScreenRatio(w, h, kind, s.aspect);
  // The largest part of the photo of the screen's shape: all of it when the shapes agree.
  final (cw, ch) = w / h > ratio ? ((h * ratio).round().clamp(1, w), h) : (w, (w / ratio).round().clamp(1, h));
  final tone = s.tone == DeviceTone.dark ? _Tone.dark : _Tone.light;
  _Drawing draw(double sw, double sh) => switch (kind) {
        DeviceKind.phone => _phone(sw, sh, tone),
        DeviceKind.laptop => _laptop(sw, sh, tone),
        DeviceKind.browser => _window(sw, sh, tone, browser: true),
        _ => _window(sw, sh, tone, browser: false),
      };
  // The screen keeps the photo's pixels unless the whole picture would pass deviceMaxPixels.
  var d = draw(cw.toDouble(), ch.toDouble());
  double marginOf(_Drawing d) => (0.12 * math.max(d.bounds.w, d.bounds.h)).roundToDouble();
  final area = (d.bounds.w + 2 * marginOf(d)) * (d.bounds.h + 2 * marginOf(d));
  final k = math.min(1.0, math.sqrt(deviceMaxPixels / area));
  final (sw, sh) = (math.max(1, (cw * k).round()), math.max(1, (ch * k).round()));
  if (k < 1) d = draw(sw.toDouble(), sh.toDouble());
  final m = marginOf(d);
  final width = (d.bounds.w + 2 * m).round(), height = (d.bounds.h + 2 * m).round();
  // The device moved so its bounds sit inside the margin; the screen on whole pixels.
  final ox = (m - d.bounds.x).roundToDouble(), oy = (m - d.bounds.y).roundToDouble();
  final sx = (ox + d.screenAt.$1).round(), sy = (oy + d.screenAt.$2).round();
  return (d: d, ox: ox, oy: oy, width: width, height: height, sx: sx, sy: sy, sw: sw, sh: sh, ratio: ratio);
}

/// Where the screen is on the picture made from a [w] × [h] photo under [s] (fractions of the
/// picture), the picture's width over height, and the screen's width over height.
({Rect screen, double aspect, double ratio}) deviceFrameScreen(int w, int h, DeviceFrameSettings s) {
  final l = _layout(w, h, s);
  return (
    screen: Rect.fromLTWH(l.sx / l.width, l.sy / l.height, l.sw / l.width, l.sh / l.height),
    aspect: l.width / l.height,
    ratio: l.ratio,
  );
}

/// The chain putting a photo described by [info] in a device under [s], the part [framing] says
/// on its screen, saved as [output] says.
ImageChain deviceFrameChain(ImageFileInfo info, DeviceFrameSettings s, QuickOutputSettings output, {QuickFraming framing = QuickFraming.centred}) {
  final (w, h) = (info.displayWidth, info.displayHeight);
  final (:d, :ox, :oy, :width, :height, :sx, :sy, :sw, :sh, :ratio) = _layout(w, h, s);
  // The part of the photo on the screen, in whole pixels.
  final part = framing.windowOf(w, h, ratio);
  final px = part.left.round().clamp(0, w - 1), py = part.top.round().clamp(0, h - 1);
  final pw = part.width.round().clamp(1, w - px), ph = part.height.round().clamp(1, h - py);
  final big = math.max(d.bounds.w, d.bounds.h);
  ImageShape shape(_Shape s) => ImageShape(_path(s.parts, ox, oy), s.colour, strokeWidth: s.stroke);
  const under = ImagePaint(operator: ImageOperator.destinationOver);
  final ops = <ImageOp>[
    if (s.shadow) ImageShadow(_path(d.outline, ox, oy), dy: 0.025 * big, sigma: 0.035 * big, colour: const ImageColour(0, 0, 0, 0.38)),
    for (final part in d.under) shape(part),
    ImageLayer(0, x: sx, y: sy, ops: [
      const ImageOrient.upright(),
      const ImageConvert(ImageColourSpace.srgb),
      if (pw != w || ph != h) ImageCrop(px, py, pw, ph),
      if (sw != pw || sh != ph) ImageResize(sw, sh),
    ]),
    // The screen's corners: what surrounds the screen, drawn over the photo's square corners.
    if (d.screenRadius > 0)
      ImageShape(
        ImagePath()
          ..rect(sx.toDouble(), sy.toDouble(), sw.toDouble(), sh.toDouble())
          ..roundedRect(sx.toDouble(), sy.toDouble(), sw.toDouble(), sh.toDouble(), d.screenRadius),
        d.around,
        rule: ImageFillRule.evenOdd,
      ),
    for (final part in d.over) shape(part),
    ...switch (s.background) {
      DeviceBackground.colour => [ImageShape(ImagePath()..rect(0, 0, width.toDouble(), height.toDouble()), _colourOf(s.colour), paint: under)],
      DeviceBackground.gradient => _gradient(deviceGradients[s.gradient.clamp(0, deviceGradients.length - 1)], width, height),
      DeviceBackground.clear => const <ImageOp>[],
    },
    ...output.formatOps(info),
  ];
  // One picture: the photo goes in as a layer, which holds its first frame.
  return ImageChain.canvas(width, height, ops: ops).savedAs(output.imageOutput(info, still: true));
}

ImageColour _colourOf(Color c) => ImageColour(c.r, c.g, c.b, c.a);

/// A top-to-bottom gradient under everything, in bands too thin to show, each a pixel over the
/// next so no seam lets the picture through.
List<ImageOp> _gradient(DeviceGradient g, int width, int height) {
  const bands = 128;
  final (a, b) = (_colourOf(g.top), _colourOf(g.bottom));
  const under = ImagePaint(operator: ImageOperator.destinationOver);
  return [
    for (var i = 0; i < bands; i++)
      ImageShape(
        ImagePath()
          ..rect(
            0,
            (height * i / bands).floorToDouble(),
            width.toDouble(),
            math.min((height * (i + 1) / bands).ceilToDouble() + 1, height.toDouble()) - (height * i / bands).floorToDouble(),
          ),
        ImageColour(a.r + (b.r - a.r) * i / (bands - 1), a.g + (b.g - a.g) * i / (bands - 1), a.b + (b.b - a.b) * i / (bands - 1)),
        paint: under,
      ),
  ];
}

/// Device frame's logic.
final class DeviceFrameSpec extends QuickToolSpec<DeviceFrameSettings> {
  /// The spec.
  const DeviceFrameSpec();

  @override
  DeviceFrameSettings initialSettings(QuickToolContext context) => const DeviceFrameSettings();

  /// PNG for screenshots and pictures with clear parts, JPEG for photos.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => QuickOutputSettings(
        format: switch (QuickOutputFormat.ofSource(context.info?.format ?? '')) {
          QuickOutputFormat.jpeg || QuickOutputFormat.heic => QuickOutputFormat.jpeg,
          _ => QuickOutputFormat.png,
        },
      );

  @override
  String actionLabel(int photos) => photos == 1 ? 'Frame screenshot' : 'Frame ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Framing';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, DeviceFrameSettings settings, ValueChanged<DeviceFrameSettings> update) {
    final info = tool.info;
    final shown = info == null ? null : deviceKindFor(info.displayWidth, info.displayHeight, settings.device);
    final aspects = deviceAspects[settings.device] ?? const <DeviceAspect>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Device',
          caption: settings.device == DeviceKind.auto && shown != null ? 'A ${shown.label.toLowerCase()} for this one, from its shape.' : null,
          child: DovoExportChoices(choices: [
            for (final d in DeviceKind.values)
              DovoExportChoice(
                key: DeviceFrameKeys.deviceChip(d),
                label: d.label,
                selected: d == settings.device,
                // Each device has its own screen shapes: a new device starts from the photo's.
                onTap: () => update(settings.copyWith(device: d, setAspect: true)),
              ),
          ]),
        ),
        if (aspects.isNotEmpty)
          DovoExportOptionRow(
            key: DeviceFrameKeys.aspect,
            label: 'Screen',
            caption: settings.aspect == null
                ? 'Shaped like the photo, as far as the device goes. Pinch the screen above to zoom in on the photo.'
                : 'Drag the photo on the screen above to move it, pinch to zoom, double-tap to centre.',
            child: DovoExportChoices(choices: [
              DovoExportChoice(
                key: DeviceFrameKeys.ownAspect,
                label: 'Like the photo',
                selected: settings.aspect == null,
                onTap: () => update(settings.copyWith(setAspect: true)),
              ),
              for (final a in aspects)
                DovoExportChoice(
                  key: DeviceFrameKeys.aspectChip(a),
                  label: a.label,
                  selected: a == settings.aspect,
                  onTap: () => update(settings.copyWith(setAspect: true, aspect: a)),
                ),
            ]),
          ),
        DovoExportOptionRow(
          label: 'Frame',
          child: DovoExportChoices(choices: [
            for (final t in DeviceTone.values)
              DovoExportChoice(key: DeviceFrameKeys.toneChip(t), label: t.label, selected: t == settings.tone, onTap: () => update(settings.copyWith(tone: t))),
          ]),
        ),
        DovoExportOptionRow(
          label: 'Background',
          caption: settings.background == DeviceBackground.clear ? 'Clear needs PNG, HEIC or TIFF; a JPEG gets white.' : null,
          child: DovoExportChoices(choices: [
            for (final b in DeviceBackground.values)
              DovoExportChoice(
                key: DeviceFrameKeys.backgroundChip(b),
                label: b.label,
                selected: b == settings.background,
                onTap: () => update(settings.copyWith(background: b)),
              ),
          ]),
        ),
        if (settings.background == DeviceBackground.gradient)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: DovoExportChoices(choices: [
              for (var i = 0; i < deviceGradients.length; i++)
                DovoExportChoice(
                  key: DeviceFrameKeys.gradientChip(i),
                  label: deviceGradients[i].label,
                  selected: i == settings.gradient,
                  onTap: () => update(settings.copyWith(gradient: i)),
                ),
            ]),
          ),
        QuickSettingsGroup(children: [
          if (settings.background == DeviceBackground.colour)
            QuickColorTile(
              key: DeviceFrameKeys.colour,
              label: 'Background colour',
              color: settings.colour,
              onChanged: (c) => update(settings.copyWith(colour: c)),
            ),
          DovoSwitchRow(
            key: DeviceFrameKeys.shadow,
            title: 'Shadow',
            value: settings.shadow,
            onChanged: (v) => update(settings.copyWith(shadow: v)),
          ),
        ]),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, DeviceFrameSettings settings, QuickOutputSettings output) {
    if (context.info == null) return null;
    return QuickPreviewRequest.onCopies(
      inputs: [context.photo],
      build: (infos) => deviceFrameChain(infos.single, settings, output, framing: settings.framingOf(context.photo)),
    );
  }

  @override
  Widget? previewView(
      BuildContext context, QuickToolContext tool, DeviceFrameSettings settings, ValueChanged<DeviceFrameSettings> update, QuickPreviewView card) {
    final info = tool.info;
    if (info == null) return null;
    final (w, h) = (info.displayWidth, info.displayHeight);
    final (:screen, :aspect, :ratio) = deviceFrameScreen(w, h, settings);
    final photo = tool.photo;
    return card.withOverlay(QuickFramingStage(
      aspect: aspect,
      label: 'Device preview. Drag the photo on the screen to move it, pinch to zoom, double-tap to centre.',
      slots: [
        QuickFrameSlot<QuickFraming>(
          key: DeviceFrameKeys.screen,
          rect: screen,
          value: settings.framingOf(photo),
          move: (f, g) => f.moved(w, h, ratio, dx: g.dx, dy: g.dy, zoomBy: g.zoomBy, focal: g.focal),
          centred: QuickFraming.centred,
          onChanged: (f) => update(settings.copyWith(framings: {...settings.framings, photo: f})),
        ),
      ],
    ));
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, DeviceFrameSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: deviceFrameOutputName(context.photos[i].name),
            chain: (info) => deviceFrameChain(info, settings, output, framing: settings.framingOf(context.photos[i])),
          ),
      ];
}

/// The new file's name without its extension ("screen framed").
String deviceFrameOutputName(String source) {
  final name = quickToolOutputName(source, suffix: 'framed', extension: 'x');
  return name.substring(0, name.length - 2);
}
