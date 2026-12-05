// Colours in photo (ENGINE_TODO §3D photo tools): the photo's main colours as swatches with their
// hex and RGB values and how much of the photo each covers; a tap on a swatch copies it, a tap on
// the photo picks the colour there. Saving makes a palette card: the photo above a strip of its
// colours, labelled with their hex values where the device sets text.
//
// The palette comes from the engine's quantiser: a small upright sRGB copy of the photo is saved in
// memory as a PNG of at most N colours without dithering and read back, so every pixel is one of the
// palette's colours and counting them gives each colour's share.

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../image_engine.dart';
import '../combine/photo_layout.dart';
import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_link.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';
import '../kit/quick_tool_zoom.dart';

/// Colours in photo, for the catalog.
const coloursInPhotoTool = QuickToolDefinition(
  id: QuickToolId.colours,
  title: 'Colours in photo',
  description: 'Its palette, hex and RGB',
  icon: DovoIcons.photoColours,
  keywords: ['colour', 'color', 'palette', 'swatch', 'hex', 'rgb', 'picker', 'eyedropper', 'scheme', 'dominant'],
  inputs: QuickToolInputs.single,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<ColoursSettings>(tool: tool, spec: const ColoursInPhotoSpec(), inputs: inputs);

/// A colour of the palette: its 0xRRGGBB value and the share of the photo it covers (0 to 1).
typedef PaletteColour = ({int rgb, double share});

/// How a colour is copied.
enum ColourCode {
  /// "#A1B2C3".
  hex('HEX'),

  /// "161, 178, 195".
  rgb('RGB');

  const ColourCode(this.label);

  /// The chip label.
  final String label;

  /// [rgb] (0xRRGGBB) written this way.
  String of(int rgb) => this == hex ? colourHex(rgb) : colourRgb(rgb);
}

/// "#A1B2C3".
String colourHex(int rgb) => '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// "161, 178, 195".
String colourRgb(int rgb) => '${rgb >> 16 & 0xFF}, ${rgb >> 8 & 0xFF}, ${rgb & 0xFF}';

/// Colours' settings: how many colours, the palette found for them, the colour picked on the
/// photo and how colours are copied.
@immutable
final class ColoursSettings {
  /// The settings; [pickedAt] is where the picked colour is, as fractions of the photo.
  const ColoursSettings({this.count = 6, this.palette = const [], this.paletteOf, this.picked, this.pickedAt, this.code = ColourCode.hex});

  /// The most colours the palette has.
  final int count;

  /// The palette, the most common colour first.
  final List<PaletteColour> palette;

  /// What [palette] was found for (the photo's path and the count); null: nothing yet.
  final String? paletteOf;

  /// The colour picked on the photo (0xRRGGBB).
  final int? picked;

  /// Where it was picked.
  final Offset? pickedAt;

  /// How colours are copied.
  final ColourCode code;

  /// A copy with the fields given.
  ColoursSettings copyWith({int? count, List<PaletteColour>? palette, String? paletteOf, int? picked, Offset? pickedAt, ColourCode? code}) => ColoursSettings(
        count: count ?? this.count,
        palette: palette ?? this.palette,
        paletteOf: paletteOf ?? this.paletteOf,
        picked: picked ?? this.picked,
        pickedAt: pickedAt ?? this.pickedAt,
        code: code ?? this.code,
      );
}

/// Keys of Colours' parts (tests).
abstract final class ColoursKeys {
  /// The colour count.
  static const count = ValueKey('colours-count');

  /// A swatch of the palette, by its place.
  static ValueKey<String> swatch(int index) => ValueKey('colours-swatch-$index');

  /// The picked colour's row.
  static const picked = ValueKey('colours-picked');

  /// A copy-as chip.
  static ValueKey<String> code(ColourCode c) => ValueKey('colours-code-${c.name}');

  /// The photo that picks colours.
  static const picker = ValueKey('colours-picker');
}

/// The key a palette is found for: the photo and the colour count.
String _paletteKey(QuickToolInput photo, int count) => '${photo.path}|$count';

/// The palette of the photo at [path] (described by [info]): at most [count] colours, the most
/// common first, through the engine's quantiser.
Future<List<PaletteColour>> extractPalette(ImageEngine engine, String path, ImageFileInfo info, int count) async {
  final source = await engine.open(path);
  ImagePixels small;
  try {
    small = await engine.preview(
      ImageChain.input(ops: [const ImageOrient.upright(), if (quickNeedsSrgb(info)) const ImageConvert(ImageColourSpace.srgb)]),
      [source],
      maxPixels: 1 << 16,
    );
  } finally {
    engine.close(source);
  }
  final copy = await engine.openBytes(quickBitmapOf(small));
  Uint8List png;
  try {
    png = await engine.encode(
      ImageChain.input().savedAs(ImageOutput(ImageFileFormat.png, colours: count.clamp(2, 256), dither: ImageDither.none, effort: ImagePngEffort.fast)),
      [copy],
    );
  } finally {
    engine.close(copy);
  }
  final quantised = await engine.openBytes(png);
  ImagePixels pixels;
  try {
    pixels = await engine.preview(ImageChain.input(), [quantised], maxPixels: 1 << 17);
  } finally {
    engine.close(quantised);
  }
  return paletteOf(pixels);
}

/// Each colour of [pixels] (a quantised picture) with its share of the opaque pixels, the most
/// common first; none under half a percent but the first.
List<PaletteColour> paletteOf(ImagePixels pixels) {
  final rgba = quickRgba(pixels);
  final counts = <int, int>{};
  var total = 0;
  for (var i = 0; i + 3 < rgba.length; i += 4) {
    if (rgba[i + 3] < 128) continue;
    final rgb = rgba[i] << 16 | rgba[i + 1] << 8 | rgba[i + 2];
    counts[rgb] = (counts[rgb] ?? 0) + 1;
    total++;
  }
  final sorted = counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  // Colours of under half a percent are edges between the others, not colours of the photo.
  return [
    for (var i = 0; i < sorted.length; i++)
      if (i == 0 || sorted[i].value / total >= 0.005) (rgb: sorted[i].key, share: sorted[i].value / total),
  ];
}

/// The palette card: the photo (at most 2400 pixels across) above a strip of [palette], with hex
/// labels when [text].
ImageChain paletteCardChain(ImageFileInfo info, List<PaletteColour> palette, {required bool text}) {
  final scale = math.min(1.0, 2400 / math.max(info.displayWidth, info.displayHeight));
  final w = math.max(1, (info.displayWidth * scale).round());
  final h = math.max(1, (info.displayHeight * scale).round());
  final strip = math.max(24, (math.max(w, h) * 0.16).round());
  final block = w / palette.length;
  // A label ("#6B8645", about 4.2 em wide) keeps a margin inside its block, however many colours.
  final font = math.min(strip * 0.22, block / 5);
  final label = text ? (font * 2).round() : 0;
  final photo = QuickLayout(
    width: w.toDouble(),
    height: (h + strip + label).toDouble(),
    background: ImageColour.white,
    placements: [QuickPlacement(input: 0, info: info, cell: (x: 0, y: 0, w: w.toDouble(), h: h.toDouble()))],
  );
  ImageColour colourOf(int rgb) => ImageColour((rgb >> 16 & 0xFF) / 255, (rgb >> 8 & 0xFF) / 255, (rgb & 0xFF) / 255);
  return photo.chainAt(1, extra: [
    for (var i = 0; i < palette.length; i++) ImageShape(ImagePath()..rect(i * block, h.toDouble(), block + 0.5, strip.toDouble()), colourOf(palette[i].rgb)),
    if (text)
      for (var i = 0; i < palette.length; i++)
        ImageText(colourHex(palette[i].rgb),
            x: i * block, y: h + strip + font * 0.45, size: font, maxWidth: block, align: ImageTextAlign.centre, colour: const ImageColour(0.25, 0.25, 0.25)),
  ]);
}

/// Colours' logic.
final class ColoursInPhotoSpec extends QuickToolSpec<ColoursSettings> {
  /// The spec.
  const ColoursInPhotoSpec();

  @override
  ColoursSettings initialSettings(QuickToolContext context) => const ColoursSettings();

  /// A palette card keeps its colours exactly as PNG.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings(format: QuickOutputFormat.png);

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(details: false);

  @override
  String actionLabel(int photos) => 'Save palette';

  @override
  String get runningLabel => 'Saving';

  @override
  Widget? previewView(BuildContext context, QuickToolContext tool, ColoursSettings settings, ValueChanged<ColoursSettings> update, QuickPreviewView card) =>
      _Picker(card: card, settings: settings, onChanged: update);

  @override
  Widget? options(BuildContext context, QuickToolContext tool, ColoursSettings settings, ValueChanged<ColoursSettings> update) {
    final info = tool.info;
    if (info == null) return null;
    return _Palette(photo: tool.photo, info: info, settings: settings, onChanged: update);
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, ColoursSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    // sRGB, so a picked colour is the value other apps mean by it.
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: ImageChain.input(ops: [const ImageOrient.upright(), if (quickNeedsSrgb(info)) const ImageConvert(ImageColourSpace.srgb)]),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, ColoursSettings settings, QuickOutputSettings output) {
    if (settings.palette.isEmpty || settings.paletteOf != _paletteKey(context.photo, settings.count)) return const [];
    return [
      QuickToolJob.single(
        context.current,
        name: quickNameWith(context.photo.name, 'colours'),
        chain: (info) {
          final chain = paletteCardChain(info, settings.palette, text: context.features.text);
          return chain.savedAs(output.imageOutput(quickCanvasInfo(info.displayWidth, info.displayHeight), still: true));
        },
      ),
    ];
  }
}

/// The layer over the preview that picks the colour under a tap, a ring where it was picked; it
/// zooms with the picture, the ring staying its own size.
class _Picker extends StatelessWidget {
  const _Picker({required this.card, required this.settings, required this.onChanged});

  final QuickPreviewView card;
  final ColoursSettings settings;
  final ValueChanged<ColoursSettings> onChanged;

  @override
  Widget build(BuildContext context) {
    final pixels = card.preview?.pixels;
    if (pixels == null || pixels.width == 0 || pixels.height == 0) return card;
    return card.withOverlay(LayoutBuilder(builder: (context, constraints) {
      // The band draws the picture fitted in its middle, edge to edge.
      final drawn = quickPictureRect(constraints.biggest, pixels.width / pixels.height);
      final at = settings.pickedAt;
      final zoom = QuickZoomScope.of(context);
      return GestureDetector(
        key: ColoursKeys.picker,
        behavior: HitTestBehavior.opaque,
        onTapUp: (d) {
          final px = quickPixelAt(d.localPosition, drawn, pixels.width, pixels.height);
          final colour = px == null ? null : quickColourAt(pixels, px.x, px.y);
          if (colour == null) return;
          final at = Offset((d.localPosition.dx - drawn.left) / drawn.width, (d.localPosition.dy - drawn.top) / drawn.height);
          onChanged(settings.copyWith(picked: colour.toARGB32() & 0xFFFFFF, pickedAt: at));
        },
        child: Stack(clipBehavior: Clip.none, children: [
          if (at != null && settings.picked != null)
            Positioned(
              left: drawn.left + at.dx * drawn.width - 14,
              top: drawn.top + at.dy * drawn.height - 14,
              child: IgnorePointer(child: Transform.scale(scale: 1 / zoom, child: _Ring(colour: Color(0xFF000000 | settings.picked!)))),
            ),
        ]),
      );
    }));
  }
}

/// The ring over a picked spot, filled with its colour.
class _Ring extends StatelessWidget {
  const _Ring({required this.colour});

  final Color colour;

  @override
  Widget build(BuildContext context) => Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: colour,
          shape: BoxShape.circle,
          border: Border.all(color: DovoColors.textPrimary, width: 2),
          boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 4)],
        ),
      );
}

/// The colour count, the picked colour and the palette's swatches; finds the palette when the
/// photo or the count changes.
class _Palette extends ConsumerStatefulWidget {
  const _Palette({required this.photo, required this.info, required this.settings, required this.onChanged});

  final QuickToolInput photo;
  final ImageFileInfo info;
  final ColoursSettings settings;
  final ValueChanged<ColoursSettings> onChanged;

  @override
  ConsumerState<_Palette> createState() => _PaletteState();
}

class _PaletteState extends ConsumerState<_Palette> {
  String? _finding;

  /// The photo and count whose colours couldn't be found (not asked again).
  String? _failed;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(_Palette oldWidget) {
    super.didUpdateWidget(oldWidget);
    _find();
  }

  QuickToolLink? _link;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final link = QuickToolScope.of(context);
    if (identical(link, _link)) return;
    _link?.live.removeListener(_find);
    _link = link?..live.addListener(_find);
  }

  @override
  void dispose() {
    _link?.live.removeListener(_find);
    super.dispose();
  }

  void _find() {
    if (!mounted) return;
    final key = _paletteKey(widget.photo, widget.settings.count);
    if (widget.settings.paletteOf == key || _finding == key || _failed == key) return;
    // A count being dragged is found once, where the finger lifts.
    if (_link?.live.value ?? false) return;
    final engine = ref.read(imageEngineProvider);
    if (engine == null) return;
    _finding = key;
    unawaited(extractPalette(engine, widget.photo.path, widget.info, widget.settings.count).then((palette) {
      if (!mounted || _finding != key) return;
      _finding = null;
      // Only while the photo and count are still the ones asked for.
      if (_paletteKey(widget.photo, widget.settings.count) == key) widget.onChanged(widget.settings.copyWith(palette: palette, paletteOf: key));
    }, onError: (Object _) {
      if (!mounted || _finding != key) return;
      setState(() {
        _finding = null;
        _failed = key;
      });
    }));
  }

  void _copy(int rgb) {
    final text = widget.settings.code.of(rgb);
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    DovoToast.show(context, 'Copied $text');
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final current = s.paletteOf == _paletteKey(widget.photo, s.count);
    final picked = s.picked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        QuickSliderRow(
          key: ColoursKeys.count,
          label: 'Colours',
          value: s.count.toDouble(),
          min: 3,
          max: 12,
          divisions: 9,
          onChanged: (v) => widget.onChanged(s.copyWith(count: v.round())),
        ),
        if (picked != null) ...[
          Text('Picked', style: DovoFlowText.section),
          const SizedBox(height: DovoSpacing.xs),
          _Swatch(
              key: ColoursKeys.picked,
              rgb: picked,
              line: s.code == ColourCode.hex ? colourRgb(picked) : colourHex(picked),
              code: s.code,
              onTap: () => _copy(picked)),
          const SizedBox(height: DovoSpacing.md),
        ],
        Text('Palette', style: DovoFlowText.section),
        const SizedBox(height: DovoSpacing.xs),
        if (current && s.palette.isNotEmpty)
          LayoutBuilder(builder: (context, constraints) {
            const gap = DovoSpacing.sm;
            final columns = math.max(2, ((constraints.maxWidth + gap) / 160).floor());
            final width = (constraints.maxWidth - gap * (columns - 1)) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (var i = 0; i < s.palette.length; i++)
                  SizedBox(
                    width: width,
                    child: _Swatch(
                      key: ColoursKeys.swatch(i),
                      rgb: s.palette[i].rgb,
                      line: '${_percent(s.palette[i].share)} · ${s.code == ColourCode.hex ? colourRgb(s.palette[i].rgb) : colourHex(s.palette[i].rgb)}',
                      code: s.code,
                      onTap: () => _copy(s.palette[i].rgb),
                    ),
                  ),
              ],
            );
          })
        else
          Padding(
            padding: const EdgeInsets.symmetric(vertical: DovoSpacing.sm),
            child: _failed == _paletteKey(widget.photo, s.count)
                ? Text('The colours couldn’t be found in this photo.', style: DovoFlowText.caption)
                : Row(children: [
                    const DovoSpinner(size: 16, semanticLabel: 'Finding the colours'),
                    const SizedBox(width: DovoSpacing.sm),
                    Expanded(child: Text('Finding the colours…', style: DovoFlowText.caption)),
                  ]),
          ),
        const SizedBox(height: DovoSpacing.xs),
        Text('Tap a colour to copy it; tap the photo to pick any colour.', style: DovoFlowText.caption),
        const SizedBox(height: DovoSpacing.md),
        DovoExportOptionRow(
          label: 'Copy as',
          child: DovoExportChoices(
            choices: [
              for (final c in ColourCode.values)
                DovoExportChoice(key: ColoursKeys.code(c), label: c.label, selected: c == s.code, onTap: () => widget.onChanged(s.copyWith(code: c))),
            ],
          ),
        ),
      ],
    );
  }
}

String _percent(double share) => share >= 0.995 ? '100%' : (share < 0.01 ? '<1%' : '${(share * 100).round()}%');

/// A colour: its swatch, its value as copied, a second line; a tap copies it.
class _Swatch extends StatelessWidget {
  const _Swatch({super.key, required this.rgb, required this.line, required this.code, required this.onTap});

  final int rgb;
  final String line;
  final ColourCode code;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final value = code.of(rgb);
    return DovoPressable(
      onTap: onTap,
      semanticLabel: 'Copy $value',
      borderRadius: DovoRadius.thumbAll,
      child: Container(
        padding: const EdgeInsets.all(DovoSpacing.sm),
        decoration: ShapeDecoration(color: DovoColors.surface, shape: DovoDepth.shape(DovoRadius.thumbAll)),
        child: Row(children: [
          Container(
            width: 36,
            height: 36,
            decoration: ShapeDecoration(color: Color(0xFF000000 | rgb), shape: DovoDepth.shape(DovoRadius.thumbAll)),
          ),
          const SizedBox(width: DovoSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(value,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.body.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
                Text(line,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
