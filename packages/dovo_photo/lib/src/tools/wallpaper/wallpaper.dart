// Wallpaper maker (ENGINE_TODO §3D photo tools): a photo made into a picture of exactly a
// screen's size, this device's or one picked from common phone and tablet sizes. The photo fills
// the screen (its edges cut) or fits inside it on its own photo blurred or a colour; it is moved
// by dragging the preview and zoomed by pinching it (or the slider), and the whole picture can be
// dimmed and blurred so a clock and icons read on it. It saves to Photos first, where a wallpaper
// is chosen from.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_save.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';
import '../remove_background/background_mattes.dart' show wholePicture;

/// Wallpaper maker, for the catalog.
const wallpaperTool = QuickToolDefinition(
  id: QuickToolId.wallpaper,
  title: 'Wallpaper maker',
  description: 'A photo sized for a screen',
  icon: DovoIcons.wallpaper,
  keywords: ['wallpaper', 'background', 'lock screen', 'home screen', 'screen', 'phone', 'tablet', 'fit', 'fill'],
  inputs: QuickToolInputs.single,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<WallpaperSettings>(tool: tool, spec: const WallpaperSpec(), inputs: inputs);

/// A kind of screen.
enum WallpaperDevice {
  /// The device the app runs on.
  thisDevice('This device'),

  /// A phone of a common size.
  phone('Phone'),

  /// A tablet of a common size.
  tablet('Tablet');

  const WallpaperDevice(this.label);

  /// The chip label.
  final String label;
}

/// A screen's size in pixels, upright.
typedef WallpaperSize = (int width, int height);

/// Common phone screens, upright.
const List<WallpaperSize> wallpaperPhoneSizes = [
  (1080, 2340),
  (1080, 2400),
  (1170, 2532),
  (1179, 2556),
  (1206, 2622),
  (1290, 2796),
  (1320, 2868),
  (1440, 3200),
];

/// Common tablet screens, upright.
const List<WallpaperSize> wallpaperTabletSizes = [
  (1200, 1920),
  (1600, 2560),
  (1640, 2360),
  (1668, 2420),
  (2048, 2732),
  (2064, 2752),
];

/// How the photo meets the screen.
enum WallpaperFit {
  /// It covers the screen; its edges are cut.
  fill('Fill'),

  /// All of it shows, with a background around it.
  fit('Fit');

  const WallpaperFit(this.label);

  /// The chip label.
  final String label;
}

/// What shows around a photo that doesn't cover the screen.
enum WallpaperBackdrop {
  /// The photo itself, filling the screen, blurred.
  blurred('Blurred photo'),

  /// A colour.
  colour('Colour');

  const WallpaperBackdrop(this.label);

  /// The chip label.
  final String label;
}

/// The most the photo is zoomed in.
const double wallpaperMaxZoom = 5;

/// The most the picture is dimmed.
const double wallpaperMaxDim = 0.6;

/// This device's screen, upright, in pixels (a phone's size where none is known).
WallpaperSize _thisDevice() {
  final views = WidgetsBinding.instance.platformDispatcher.views;
  final size = views.isEmpty ? Size.zero : views.first.physicalSize;
  if (size.isEmpty) return wallpaperPhoneSizes[4];
  final (a, b) = (size.width.round(), size.height.round());
  return (math.min(a, b), math.max(a, b));
}

/// Wallpaper maker's settings.
@immutable
final class WallpaperSettings {
  /// The settings: a [size] screen; [zoom] 1 to [wallpaperMaxZoom]; [x] and [y] move the photo's
  /// centre from the screen's by those fractions of its width and height; [dim] 0 to
  /// [wallpaperMaxDim]; [blur] 0 to 10.
  const WallpaperSettings({
    required this.size,
    this.device = WallpaperDevice.thisDevice,
    this.fit = WallpaperFit.fill,
    this.backdrop = WallpaperBackdrop.blurred,
    this.colour = 0xFF000000,
    this.zoom = 1,
    this.x = 0,
    this.y = 0,
    this.dim = 0,
    this.blur = 0,
  });

  /// The screen's size, upright.
  final WallpaperSize size;

  /// Which kind of screen it is.
  final WallpaperDevice device;

  /// Fill or fit.
  final WallpaperFit fit;

  /// Around a photo that doesn't cover the screen.
  final WallpaperBackdrop backdrop;

  /// The backdrop's colour (ARGB, opaque).
  final int colour;

  /// How far the photo is zoomed in from filling or fitting.
  final double zoom;

  /// The photo's centre from the screen's, in screen widths and heights.
  final double x, y;

  /// How much darker the picture is.
  final double dim;

  /// How blurred the picture is.
  final double blur;

  /// Whether anything shows around the photo.
  bool get hasBackdrop => fit == WallpaperFit.fit;

  /// A copy with the fields given.
  WallpaperSettings copyWith({
    WallpaperSize? size,
    WallpaperDevice? device,
    WallpaperFit? fit,
    WallpaperBackdrop? backdrop,
    int? colour,
    double? zoom,
    double? x,
    double? y,
    double? dim,
    double? blur,
  }) =>
      WallpaperSettings(
        size: size ?? this.size,
        device: device ?? this.device,
        fit: fit ?? this.fit,
        backdrop: backdrop ?? this.backdrop,
        colour: colour ?? this.colour,
        zoom: zoom ?? this.zoom,
        x: x ?? this.x,
        y: y ?? this.y,
        dim: dim ?? this.dim,
        blur: blur ?? this.blur,
      );

  /// The photo moved by [dx] and [dy] (screen widths and heights) and zoomed by [zoomBy], kept
  /// where it still covers the screen (fill) or stays on it (fit), for a [width] x [height] photo.
  WallpaperSettings placed(int width, int height, {double dx = 0, double dy = 0, double zoomBy = 1}) {
    final z = (zoom * zoomBy).clamp(1.0, wallpaperMaxZoom);
    final p = wallpaperPlacement(width, height, copyWith(zoom: z, x: 0, y: 0));
    final (w, h) = size;
    final limitX = (p.width - w).abs() / (2 * w), limitY = (p.height - h).abs() / (2 * h);
    return copyWith(zoom: z, x: (x + dx).clamp(-limitX, limitX), y: (y + dy).clamp(-limitY, limitY));
  }

  /// The photo back in the middle, not zoomed.
  WallpaperSettings get centred => copyWith(zoom: 1, x: 0, y: 0);

  @override
  bool operator ==(Object other) =>
      other is WallpaperSettings &&
      other.size == size &&
      other.device == device &&
      other.fit == fit &&
      other.backdrop == backdrop &&
      other.colour == colour &&
      other.zoom == zoom &&
      other.x == x &&
      other.y == y &&
      other.dim == dim &&
      other.blur == blur;

  @override
  int get hashCode => Object.hash(size, device, fit, backdrop, colour, zoom, x, y, dim, blur);
}

/// Where a [width] x [height] photo goes on the screen of [s], in screen pixels.
({double left, double top, double width, double height}) wallpaperPlacement(int width, int height, WallpaperSettings s) {
  final (w, h) = s.size;
  final base = s.fit == WallpaperFit.fill ? math.max(w / width, h / height) : math.min(w / width, h / height);
  final scale = base * s.zoom;
  final pw = width * scale, ph = height * scale;
  return (left: (w - pw) / 2 + s.x * w, top: (h - ph) / 2 + s.y * h, width: pw, height: ph);
}

/// Keys of Wallpaper maker's parts (tests).
abstract final class WallpaperKeys {
  /// A kind-of-screen chip.
  static ValueKey<String> device(WallpaperDevice d) => ValueKey('wallpaper-device-${d.name}');

  /// A size chip.
  static ValueKey<String> size(WallpaperSize s) => ValueKey('wallpaper-size-${s.$1}x${s.$2}');

  /// A fit chip.
  static ValueKey<String> fit(WallpaperFit f) => ValueKey('wallpaper-fit-${f.name}');

  /// A backdrop chip.
  static ValueKey<String> backdrop(WallpaperBackdrop b) => ValueKey('wallpaper-backdrop-${b.name}');

  /// The backdrop's colour.
  static const colour = ValueKey('wallpaper-colour');

  /// The sliders.
  static const zoom = ValueKey('wallpaper-zoom');
  static const dim = ValueKey('wallpaper-dim');
  static const blur = ValueKey('wallpaper-blur');

  /// The layer over the preview that moves and zooms the photo.
  static const stage = ValueKey('wallpaper-stage');
}

/// Wallpaper maker's logic.
final class WallpaperSpec extends QuickToolSpec<WallpaperSettings> {
  /// The spec.
  const WallpaperSpec();

  @override
  WallpaperSettings initialSettings(QuickToolContext context) => WallpaperSettings(size: _thisDevice());

  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings(details: QuickDetails.none);

  // A wallpaper carries no camera details.
  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(allowed: {QuickOutputFormat.jpeg, QuickOutputFormat.heic, QuickOutputFormat.png}, details: false);

  @override
  QuickSaveTarget? get preferredTarget => QuickSaveTarget.photos;

  @override
  String actionLabel(int photos) => 'Make wallpaper';

  @override
  String get runningLabel => 'Making';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, WallpaperSettings settings, ValueChanged<WallpaperSettings> update) {
    final info = tool.info;
    void place(WallpaperSettings s) => update(info == null ? s : s.placed(info.displayWidth, info.displayHeight));
    final sizes = switch (settings.device) {
      WallpaperDevice.thisDevice => const <WallpaperSize>[],
      WallpaperDevice.phone => wallpaperPhoneSizes,
      WallpaperDevice.tablet => wallpaperTabletSizes,
    };
    final (w, h) = settings.size;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Screen',
          caption: settings.device == WallpaperDevice.thisDevice ? '$w × $h pixels, the size of this screen.' : null,
          child: DovoExportChoices(
            choices: [
              for (final d in WallpaperDevice.values)
                DovoExportChoice(
                  key: WallpaperKeys.device(d),
                  label: d.label,
                  selected: d == settings.device,
                  onTap: () {
                    if (d == settings.device) return;
                    final size = switch (d) {
                      WallpaperDevice.thisDevice => _thisDevice(),
                      WallpaperDevice.phone => wallpaperPhoneSizes.contains(settings.size) ? settings.size : wallpaperPhoneSizes[4],
                      WallpaperDevice.tablet => wallpaperTabletSizes.contains(settings.size) ? settings.size : wallpaperTabletSizes[2],
                    };
                    place(settings.copyWith(device: d, size: size));
                  },
                ),
            ],
          ),
        ),
        if (sizes.isNotEmpty)
          DovoExportOptionRow(
            label: 'Size',
            child: DovoExportChoices(
              choices: [
                for (final s in sizes)
                  DovoExportChoice(
                    key: WallpaperKeys.size(s),
                    label: '${s.$1} × ${s.$2}',
                    selected: s == settings.size,
                    onTap: () => place(settings.copyWith(size: s)),
                  ),
              ],
            ),
          ),
        DovoExportOptionRow(
          label: 'Photo',
          caption: settings.fit == WallpaperFit.fill ? 'It covers the screen; its edges are cut.' : 'All of it shows.',
          child: DovoExportChoices(
            choices: [
              for (final f in WallpaperFit.values)
                DovoExportChoice(key: WallpaperKeys.fit(f), label: f.label, selected: f == settings.fit, onTap: () => place(settings.copyWith(fit: f))),
            ],
          ),
        ),
        if (settings.hasBackdrop) ...[
          DovoExportOptionRow(
            label: 'Behind',
            child: DovoExportChoices(
              choices: [
                for (final b in WallpaperBackdrop.values)
                  DovoExportChoice(key: WallpaperKeys.backdrop(b), label: b.label, selected: b == settings.backdrop, onTap: () => update(settings.copyWith(backdrop: b))),
              ],
            ),
          ),
          if (settings.backdrop == WallpaperBackdrop.colour)
            Padding(
              padding: const EdgeInsets.only(bottom: DovoSpacing.md),
              child: Row(
                children: [
                  Expanded(child: Text('Colour', style: DovoFlowText.section)),
                  DovoColorField(
                    key: WallpaperKeys.colour,
                    label: 'Background colour',
                    color: Color(settings.colour),
                    onChanged: (c) => update(settings.copyWith(colour: c.toARGB32() | 0xFF000000)),
                  ),
                ],
              ),
            ),
        ],
        QuickSliderRow(
          key: WallpaperKeys.zoom,
          label: 'Zoom',
          value: settings.zoom,
          min: 1,
          max: wallpaperMaxZoom,
          valueText: '${(settings.zoom * 100).round()}%',
          caption: 'Drag the preview to move the photo, pinch it to zoom, double-tap it to centre.',
          onChanged: (v) => place(settings.copyWith(zoom: v)),
        ),
        QuickSliderRow(
          key: WallpaperKeys.dim,
          label: 'Dim',
          value: settings.dim,
          min: 0,
          max: wallpaperMaxDim,
          divisions: 12,
          valueText: settings.dim == 0 ? 'Off' : '${(settings.dim * 100).round()}%',
          onChanged: (v) => update(settings.copyWith(dim: v)),
        ),
        QuickSliderRow(
          key: WallpaperKeys.blur,
          label: 'Blur',
          value: settings.blur,
          min: 0,
          max: 10,
          divisions: 10,
          valueText: settings.blur == 0 ? 'Off' : '${settings.blur.round()}',
          caption: 'Dim and blur help a clock and icons read on a busy photo.',
          onChanged: (v) => update(settings.copyWith(blur: v.roundToDouble())),
        ),
      ],
    );
  }

  @override
  Widget? previewView(
      BuildContext context, QuickToolContext tool, WallpaperSettings settings, ValueChanged<WallpaperSettings> update, QuickPreviewView card) {
    final info = tool.info;
    if (info == null) return null;
    return card.withOverlay(
        _WallpaperStage(key: WallpaperKeys.stage, width: info.displayWidth, height: info.displayHeight, settings: settings, update: update));
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, WallpaperSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    final (w, h) = settings.size;
    // Drawn at screen size from a screen-size copy: the preview never decodes or makes the full
    // picture.
    final scale = math.min(1.0, math.sqrt(quickPreviewMaxPixels / (w * h)));
    return QuickPreviewRequest.onCopies(
      inputs: [context.photo],
      build: (infos) => _wallpaperChain(infos.single, settings, scale: scale),
      saveAs: output.imageOutput(info, still: true),
      size: settings.size,
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, WallpaperSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: wallpaperOutputName(context.photos[i].name, settings.size),
            chain: (info) => _wallpaperChain(info, settings).savedAs(output.imageOutput(info, still: true)),
          ),
      ];
}

/// The wallpaper's name without the extension: "beach wallpaper 1206x2622".
String wallpaperOutputName(String source, WallpaperSize size) {
  final name = quickToolOutputName(source, suffix: 'wallpaper ${size.$1}x${size.$2}', extension: 'x');
  return name.substring(0, name.length - 2);
}

/// The chain making the wallpaper of [s] from the photo described by [info] (input 0), [scale]
/// times its full size (a preview).
ImageChain _wallpaperChain(ImageFileInfo info, WallpaperSettings s, {double scale = 1}) {
  final (fw, fh) = s.size;
  final w = math.max(1, (fw * scale).round()), h = math.max(1, (fh * scale).round());
  final sw = info.displayWidth, sh = info.displayHeight;
  final scaled = s.copyWith(size: (w, h));
  final long = math.max(w, h);
  final photo = _photoLayer(sw, sh, w, h, wallpaperPlacement(sw, sh, scaled));
  final ops = <ImageOp>[
    if (s.hasBackdrop && s.backdrop == WallpaperBackdrop.blurred) _blurredBackdrop(sw, sh, w, h),
    if (photo != null) photo,
    if (s.blur > 0) ..._blur(w, h, math.max(2, (long * s.blur / 400).round())),
    if (s.dim > 0) ImageShape(wholePicture, ImageColour(0, 0, 0, s.dim.clamp(0.0, wallpaperMaxDim))),
  ];
  final c = s.colour;
  final colour = s.hasBackdrop && s.backdrop == WallpaperBackdrop.colour
      ? ImageColour(((c >> 16) & 0xFF) / 255, ((c >> 8) & 0xFF) / 255, (c & 0xFF) / 255)
      : ImageColour.black;
  return ImageChain.canvas(w, h, colour: colour, alpha: false, ops: ops);
}

/// The photo filling the [w] x [h] screen, blurred, made small first so it costs little.
ImageLayer _blurredBackdrop(int sw, int sh, int w, int h) {
  final k = math.max(2, math.max(w, h) ~/ 40);
  final cover = math.max(w / sw, h / sh) / k;
  final cw = math.max(1, (sw * cover).ceil()), ch = math.max(1, (sh * cover).ceil());
  final tw = math.max(1, math.min(cw, (w / k).ceil())), th = math.max(1, math.min(ch, (h / k).ceil()));
  return ImageLayer(0, ops: [
    const ImageOrient.upright(),
    ImageResize(cw, ch, filter: ImageResizeFilter.area),
    ImageCrop((cw - tw) ~/ 2, (ch - th) ~/ 2, tw, th),
    ImageResize(w, h, filter: ImageResizeFilter.mitchell),
  ]);
}

/// The part of the [sw] x [sh] photo that shows on the [w] x [h] screen at [p]: cut from the photo
/// first (never a full-size zoomed copy), sized, then trimmed to the pixel; null when none shows.
ImageLayer? _photoLayer(int sw, int sh, int w, int h, ({double left, double top, double width, double height}) p) {
  final x0 = math.max(0.0, p.left), y0 = math.max(0.0, p.top);
  final x1 = math.min(w.toDouble(), p.left + p.width), y1 = math.min(h.toDouble(), p.top + p.height);
  if (x1 - x0 < 1 || y1 - y0 < 1) return null;
  final scale = p.width / sw;
  // The photo's pixels under the screen, widened to whole pixels (a hair of rounding is not a
  // pixel).
  const hair = 1e-6;
  final sx0 = (x0 - p.left) / scale, sy0 = (y0 - p.top) / scale;
  final fx0 = (sx0 + hair).floor().clamp(0, sw - 1), fy0 = (sy0 + hair).floor().clamp(0, sh - 1);
  final fx1 = ((x1 - p.left) / scale - hair).ceil().clamp(fx0 + 1, sw), fy1 = ((y1 - p.top) / scale - hair).ceil().clamp(fy0 + 1, sh);
  final rw = math.max(1, ((fx1 - fx0) * scale).round()), rh = math.max(1, ((fy1 - fy0) * scale).round());
  final ox = ((sx0 - fx0) * scale).round().clamp(0, rw - 1), oy = ((sy0 - fy0) * scale).round().clamp(0, rh - 1);
  final tw = math.min(rw - ox, (x1 - x0).round()), th = math.min(rh - oy, (y1 - y0).round());
  return ImageLayer(0, x: x0.round(), y: y0.round(), ops: [
    const ImageOrient.upright(),
    if (fx0 > 0 || fy0 > 0 || fx1 < sw || fy1 < sh) ImageCrop(fx0, fy0, fx1 - fx0, fy1 - fy0),
    ImageResize(rw, rh),
    if (ox > 0 || oy > 0 || tw < rw || th < rh) ImageCrop(ox, oy, math.max(1, tw), math.max(1, th)),
  ]);
}

/// A blur of the whole [w] x [h] picture by about [k] pixels: made small, then smoothly back.
List<ImageOp> _blur(int w, int h, int k) => [
      ImageResize(math.max(1, w ~/ k), math.max(1, h ~/ k), filter: ImageResizeFilter.area),
      ImageResize(w, h, filter: ImageResizeFilter.mitchell),
    ];

/// The layer over the preview: dragging moves the photo, pinching zooms it, a double tap centres
/// it. Moves are in screen widths and heights, so they match the picture drawn in the card.
class _WallpaperStage extends StatefulWidget {
  const _WallpaperStage({super.key, required this.width, required this.height, required this.settings, required this.update});

  final int width, height;
  final WallpaperSettings settings;
  final ValueChanged<WallpaperSettings> update;

  @override
  State<_WallpaperStage> createState() => _WallpaperStageState();
}

class _WallpaperStageState extends State<_WallpaperStage> {
  double _lastScale = 1;

  /// The settings while a drag is going (moves can come faster than the screen rebuilds).
  WallpaperSettings? _live;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        // The picture shows contained in the card, inside its inset.
        final (w, h) = widget.settings.size;
        final room = Size(math.max(1, box.maxWidth - 2 * QuickPreviewView.inset), math.max(1, box.maxHeight - 2 * QuickPreviewView.inset));
        final fit = math.min(room.width / w, room.height / h);
        final shown = Size(w * fit, h * fit);
        return Semantics(
          label: 'Wallpaper preview. Drag to move the photo, pinch to zoom, double-tap to centre.',
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: () => widget.update(widget.settings.centred),
            onScaleStart: (_) {
              _lastScale = 1;
              _live = widget.settings;
            },
            onScaleEnd: (_) => _live = null,
            onScaleUpdate: (d) {
              final zoomBy = d.scale / _lastScale;
              _lastScale = d.scale;
              widget.update(_live = (_live ?? widget.settings).placed(
                widget.width,
                widget.height,
                dx: d.focalPointDelta.dx / shown.width,
                dy: d.focalPointDelta.dy / shown.height,
                zoomBy: zoomBy,
              ));
            },
          ),
        );
      });
}
