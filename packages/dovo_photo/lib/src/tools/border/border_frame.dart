// Border and frame (ENGINE_TODO §3D photo tools): one or many photos given a border of any width
// and colour, rounded corners, room around them to a shape (1:1, 4:5, 9:16, 16:9) over the photo
// blurred, a colour or nothing, and a soft shadow.
//
// Sizes are shares of the photo, so every photo of a batch looks alike and the preview (drawn on a
// screen-size copy, as the photo goes in as a layer) matches the export. The picture is built on
// a clear canvas, front to back: the shadow, cleared under the frame; the photo through a rounded
// stencil; the border under it; the background under everything. No step needs the photo to have
// an alpha channel of its own, so a JPEG's corners round as cleanly as a PNG's.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_result.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';

/// Border and frame, for the catalog.
const borderFrameTool = QuickToolDefinition(
  id: QuickToolId.border,
  title: 'Border and frame',
  description: 'Borders, corners and room around',
  icon: DovoIcons.border,
  keywords: ['border', 'frame', 'padding', 'margin', 'square', 'no crop', 'rounded', 'corners', 'shadow', 'background', 'blur', 'story'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<BorderSettings>(tool: tool, spec: const BorderFrameSpec(), inputs: inputs);

/// The shape the picture is padded to.
enum BorderShape {
  /// The photo's own (with its border).
  original('Original', null),

  /// Square.
  square('1:1', 1),

  /// Portrait post.
  portrait('4:5', 4 / 5),

  /// Story.
  story('9:16', 9 / 16),

  /// Wide.
  wide('16:9', 16 / 9);

  const BorderShape(this.label, this.ratio);

  /// The chip label.
  final String label;

  /// Width over height (null: the photo's).
  final double? ratio;
}

/// What fills the room around the photo.
enum BorderBackground {
  /// The photo, blurred and a little darker.
  blur('Blurred photo'),

  /// A colour.
  colour('Colour'),

  /// Nothing (clear where the format keeps it).
  clear('Clear');

  const BorderBackground(this.label);

  /// The chip label.
  final String label;
}

/// Border and frame's options. Widths are shares of the photo's shorter side.
@immutable
final class BorderSettings {
  /// The options.
  const BorderSettings({
    this.width = 5,
    this.colour = const Color(0xFFFFFFFF),
    this.corners = 0,
    this.shape = BorderShape.original,
    this.background = BorderBackground.blur,
    this.backgroundColour = const Color(0xFFFFFFFF),
    this.shadow = false,
  });

  /// The border, 0 to 20 percent of the photo's shorter side.
  final int width;

  /// The border's colour.
  final Color colour;

  /// The corners' radius, 0 to 25 percent of the framed photo's shorter side.
  final int corners;

  /// The shape padded to.
  final BorderShape shape;

  /// What fills the room around.
  final BorderBackground background;

  /// The background's colour, for [BorderBackground.colour].
  final Color backgroundColour;

  /// Whether the framed photo casts a shadow.
  final bool shadow;

  /// Whether anything shows around the framed photo (then the background matters).
  bool get hasRoom => shape != BorderShape.original || shadow || corners > 0;

  /// A copy with the fields given.
  BorderSettings copyWith({
    int? width,
    Color? colour,
    int? corners,
    BorderShape? shape,
    BorderBackground? background,
    Color? backgroundColour,
    bool? shadow,
  }) =>
      BorderSettings(
        width: width ?? this.width,
        colour: colour ?? this.colour,
        corners: corners ?? this.corners,
        shape: shape ?? this.shape,
        background: background ?? this.background,
        backgroundColour: backgroundColour ?? this.backgroundColour,
        shadow: shadow ?? this.shadow,
      );

  @override
  bool operator ==(Object other) =>
      other is BorderSettings &&
      other.width == width &&
      other.colour == colour &&
      other.corners == corners &&
      other.shape == shape &&
      other.background == background &&
      other.backgroundColour == backgroundColour &&
      other.shadow == shadow;

  @override
  int get hashCode => Object.hash(width, colour, corners, shape, background, backgroundColour, shadow);
}

/// Keys of Border and frame's own parts (tests).
abstract final class BorderFrameKeys {
  /// The sliders.
  static const width = ValueKey('border-width');
  static const corners = ValueKey('border-corners');

  /// The colour rows.
  static const colour = ValueKey('border-colour-row');
  static const backgroundColour = ValueKey('border-background-colour-row');

  /// A shape chip.
  static ValueKey<String> shapeChip(BorderShape s) => ValueKey('border-shape-${s.name}');

  /// A background chip.
  static ValueKey<String> backgroundChip(BorderBackground b) => ValueKey('border-background-${b.name}');

  /// The shadow switch.
  static const shadow = ValueKey('border-shadow');
}

/// A rectangle in pixels.
typedef BorderRect = ({double x, double y, double w, double h});

/// Where everything goes for a photo of [w] × [h] (upright) under [s].
@immutable
final class BorderLayout {
  /// The layout.
  const BorderLayout({required this.width, required this.height, required this.frame, required this.photo, required this.outer, required this.inner});

  /// The picture's size.
  final int width, height;

  /// The framed photo: the photo and its border.
  final BorderRect frame;

  /// The photo (whole pixels).
  final BorderRect photo;

  /// The frame's corner radius, and the photo's.
  final double outer, inner;
}

/// The layout for a photo of [w] × [h] (upright) under [s].
BorderLayout borderLayoutFor(int w, int h, BorderSettings s) {
  final b = (s.width * math.min(w, h) / 100).round();
  final fw = w + 2 * b, fh = h + 2 * b;
  final outer = s.corners * math.min(fw, fh) / 100;
  // Room for the shadow to fall into.
  final m = s.shadow ? (0.08 * math.max(fw, fh)).round() : 0;
  var (cw, ch) = (fw + 2 * m, fh + 2 * m);
  if (s.shape.ratio case final r?) {
    if (cw / ch > r) {
      ch = math.max(ch, (cw / r).round());
    } else {
      cw = math.max(cw, (ch * r).round());
    }
  }
  final fx = ((cw - fw) / 2).floorToDouble(), fy = ((ch - fh) / 2).floorToDouble();
  return BorderLayout(
    width: cw,
    height: ch,
    frame: (x: fx, y: fy, w: fw.toDouble(), h: fh.toDouble()),
    photo: (x: fx + b, y: fy + b, w: w.toDouble(), h: h.toDouble()),
    outer: outer,
    inner: math.max(0, outer - b),
  );
}

ImagePath _rounded(BorderRect r, double radius) =>
    radius > 0 ? (ImagePath()..roundedRect(r.x, r.y, r.w, r.h, radius)) : (ImagePath()..rect(r.x, r.y, r.w, r.h));

/// The shadow's colour, opaque (its strength is the shadow's own).
const ImageColour _shadow = ImageColour.black;

/// The engine's colour of [c].
ImageColour borderColourOf(Color c) => ImageColour(c.r, c.g, c.b, c.a);

/// The photo blurred over a [cw] × [ch] picture: the middle of it in that shape made tiny, then
/// smoothly stretched back, a little darker.
List<ImageOp> borderBlurOps(int w, int h, int cw, int ch) {
  final r = cw / ch;
  final (sw, sh) = w / h > r ? ((h * r).round().clamp(1, w), h) : (w, (w / r).round().clamp(1, h));
  final tiny = math.max(cw, ch) / 24;
  return [
    const ImageOrient.upright(),
    const ImageConvert(ImageColourSpace.srgb),
    ImageCrop((w - sw) ~/ 2, (h - sh) ~/ 2, sw, sh),
    ImageResize(math.max(1, (cw / tiny).round()), math.max(1, (ch / tiny).round()), filter: ImageResizeFilter.area),
    ImageResize(cw, ch, filter: ImageResizeFilter.mitchell),
    ImageShape(ImagePath()..rect(0, 0, cw.toDouble(), ch.toDouble()), const ImageColour(0, 0, 0, 0.18)),
  ];
}

/// The chain framing a photo described by [info] under [s], saved as [output] says.
ImageChain borderChain(ImageFileInfo info, BorderSettings s, QuickOutputSettings output) {
  final (w, h) = (info.displayWidth, info.displayHeight);
  final l = borderLayoutFor(w, h, s);
  final frame = _rounded(l.frame, l.outer);
  final whole = ImagePath()..rect(0, 0, l.width.toDouble(), l.height.toDouble());
  final big = math.max(l.frame.w, l.frame.h);
  const under = ImagePaint(operator: ImageOperator.destinationOver);
  final rounded = l.inner > 0;
  final ops = <ImageOp>[
    if (s.shadow) ...[
      ImageShadow(frame, dy: 0.018 * big, sigma: 0.028 * big, colour: const ImageColour(0, 0, 0, 0.45)),
      // The shadow is only seen around the frame.
      ImageShape(_rounded(l.frame, l.outer), ImageColour.white, paint: const ImagePaint(operator: ImageOperator.destinationOut)),
    ],
    // A rounded photo is drawn through a stencil of its shape.
    if (rounded) ImageShape(_rounded(l.photo, l.inner), ImageColour.white),
    ImageLayer(
      0,
      x: l.photo.x.round(),
      y: l.photo.y.round(),
      ops: const [ImageOrient.upright(), ImageConvert(ImageColourSpace.srgb)],
      paint: ImagePaint(operator: rounded ? ImageOperator.sourceAtop : ImageOperator.sourceOver),
    ),
    // Where the shadow lies under the photo's rounded-off corners the stencil let the photo through
    // at the shadow's strength: those corners become shadow again.
    if (rounded && s.shadow)
      ImageShape(
        ImagePath()
          ..rect(l.photo.x, l.photo.y, l.photo.w, l.photo.h)
          ..roundedRect(l.photo.x, l.photo.y, l.photo.w, l.photo.h, l.inner),
        _shadow,
        rule: ImageFillRule.evenOdd,
        paint: const ImagePaint(operator: ImageOperator.sourceAtop),
      ),
    if (l.frame.w > w) ImageShape(frame, borderColourOf(s.colour), paint: under),
    ...switch (s.background) {
      BorderBackground.colour => [ImageShape(whole, borderColourOf(s.backgroundColour), paint: under)],
      BorderBackground.blur => [ImageLayer(0, ops: borderBlurOps(w, h, l.width, l.height), paint: under)],
      BorderBackground.clear => const <ImageOp>[],
    },
    ...output.formatOps(info),
  ];
  // One picture: the photo goes in as a layer, which holds its first frame.
  return ImageChain.canvas(l.width, l.height, ops: ops).savedAs(output.imageOutput(info, still: true));
}

/// Border and frame's logic.
final class BorderFrameSpec extends QuickToolSpec<BorderSettings> {
  /// The spec.
  const BorderFrameSpec();

  @override
  BorderSettings initialSettings(QuickToolContext context) => const BorderSettings();

  /// The photo's own format, where the engine writes it.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) =>
      QuickOutputSettings(format: QuickOutputFormat.ofSource(context.info?.format ?? '') ?? QuickOutputFormat.jpeg);

  @override
  String actionLabel(int photos) => photos == 1 ? 'Frame photo' : 'Frame ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Framing';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, BorderSettings settings, ValueChanged<BorderSettings> update) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          QuickSliderRow(
            key: BorderFrameKeys.width,
            label: 'Border',
            value: settings.width.toDouble(),
            min: 0,
            max: 20,
            divisions: 20,
            valueText: settings.width == 0 ? 'None' : '${settings.width}%',
            onChanged: (v) => update(settings.copyWith(width: v.round())),
          ),
          if (settings.width > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: DovoSpacing.sm),
              child: DovoColorRow(
                key: BorderFrameKeys.colour,
                label: 'Border colour',
                color: settings.colour,
                onChanged: (c) => update(settings.copyWith(colour: c)),
              ),
            ),
          QuickSliderRow(
            key: BorderFrameKeys.corners,
            label: 'Rounded corners',
            value: settings.corners.toDouble(),
            min: 0,
            max: 25,
            divisions: 25,
            valueText: settings.corners == 0 ? 'None' : '${settings.corners}%',
            onChanged: (v) => update(settings.copyWith(corners: v.round())),
          ),
          DovoExportOptionRow(
            label: 'Shape',
            caption: settings.shape == BorderShape.original ? 'The photo’s own shape.' : 'Room is added around the photo; nothing is cut off.',
            child: DovoExportChoices(choices: [
              for (final s in BorderShape.values)
                DovoExportChoice(key: BorderFrameKeys.shapeChip(s), label: s.label, selected: s == settings.shape, onTap: () => update(settings.copyWith(shape: s))),
            ]),
          ),
          DovoSwitchRow(
            key: BorderFrameKeys.shadow,
            title: 'Shadow',
            value: settings.shadow,
            onChanged: (v) => update(settings.copyWith(shadow: v)),
          ),
          const SizedBox(height: DovoSpacing.sm),
          if (settings.hasRoom) ...[
            DovoExportOptionRow(
              label: 'Background',
              caption: settings.background == BorderBackground.clear ? 'Clear needs PNG, HEIC or TIFF; a JPEG gets white.' : null,
              child: DovoExportChoices(choices: [
                for (final b in BorderBackground.values)
                  DovoExportChoice(
                    key: BorderFrameKeys.backgroundChip(b),
                    label: b.label,
                    selected: b == settings.background,
                    onTap: () => update(settings.copyWith(background: b)),
                  ),
              ]),
            ),
            if (settings.background == BorderBackground.colour)
              Padding(
                padding: const EdgeInsets.only(bottom: DovoSpacing.sm),
                child: DovoColorRow(
                  key: BorderFrameKeys.backgroundColour,
                  label: 'Background colour',
                  color: settings.backgroundColour,
                  onChanged: (c) => update(settings.copyWith(backgroundColour: c)),
                ),
              ),
          ],
        ],
      );

  @override
  QuickPreviewRequest? preview(QuickToolContext context, BorderSettings settings, QuickOutputSettings output) {
    if (context.info == null) return null;
    return QuickPreviewRequest.onCopies(inputs: [context.photo], build: (infos) => borderChain(infos.single, settings, output));
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, BorderSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: borderOutputName(context.photos[i].name),
            chain: (info) => borderChain(info, settings, output),
          ),
      ];
}

/// The new file's name without its extension ("beach framed").
String borderOutputName(String source) {
  final name = quickToolOutputName(source, suffix: 'framed', extension: 'x');
  return name.substring(0, name.length - 2);
}
