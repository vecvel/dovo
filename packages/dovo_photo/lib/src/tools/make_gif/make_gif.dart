// Make GIF (ENGINE_TODO §3D photo tools): several photos made into one animated GIF, or an
// animated PNG. The frames go in the photos' order (dragged in the photo strip); each shows for the
// same delay or its own (the photo on screen's);
// the animation loops forever, once or a few times, and may play back and forth (boomerang). Its
// size is the longest side; photos of another shape are fitted on black or fill the frame. For a
// GIF the colours trade quality for size (256 dithered down to 48 with a pattern).
//
// Each photo is fitted to the frame on its own first (a chain per photo, encoded into memory and
// read back), then the frames are joined; the preview does the same at a small size, saved as the
// chosen format and played as saved, so the palette can be judged. Frames made for the preview
// are kept for a while, so changing the delay or the loop doesn't make them again.

import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';

/// Make GIF, for the catalog.
const makeGifTool = QuickToolDefinition(
  id: QuickToolId.makeGif,
  title: 'Make GIF',
  description: 'Photos into an animation',
  icon: DovoIcons.gif,
  keywords: ['gif', 'animation', 'animated', 'apng', 'slideshow', 'loop', 'boomerang', 'frames', 'stop motion'],
  inputs: QuickToolInputs.several,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<MakeGifSettings>(tool: tool, spec: const MakeGifSpec(), inputs: inputs);

/// The file an animation is saved as.
enum GifFormat {
  /// GIF: plays everywhere, 256 colours.
  gif('GIF'),

  /// Animated PNG: full colour, larger.
  apng('Animated PNG');

  const GifFormat(this.label);

  /// The chip label.
  final String label;
}

/// How a photo of another shape goes into the frame.
enum GifFit {
  /// All of it, on black.
  fit('Fit'),

  /// Filling the frame, its edges cut.
  fill('Fill');

  const GifFit(this.label);

  /// The chip label.
  final String label;
}

/// A GIF's colours: quality against size.
enum GifColours {
  /// 256 colours, smoothly dithered.
  best('Best', 256, ImageDither.floydSteinberg),

  /// 128 colours, dithered.
  balanced('Balanced', 128, ImageDither.floydSteinberg),

  /// 48 colours in a pattern: the smallest file.
  smallest('Smallest', 48, ImageDither.ordered);

  const GifColours(this.label, this.count, this.dither);

  /// The chip label.
  final String label;

  /// The palette's size.
  final int count;

  /// How missing colours are made.
  final ImageDither dither;
}

/// How often the animation plays.
enum GifLoop {
  /// Again and again.
  forever('Forever', 0),

  /// Once.
  once('Once', null),

  /// Three times.
  three('3 times', 2),

  /// Five times.
  five('5 times', 4);

  const GifLoop(this.label, this.repeats);

  /// The chip label.
  final String label;

  /// Times it plays after the first (0: forever; null: once).
  final int? repeats;
}

/// The longest sides offered, in pixels.
const List<int> gifSizes = [320, 480, 640, 800, 1080];

/// The longest side of the preview's frames.
const int gifPreviewSide = 480;

/// Make GIF's settings.
@immutable
final class MakeGifSettings {
  /// The settings; [delay] in milliseconds.
  const MakeGifSettings({
    this.delay = 500,
    this.perFrame = false,
    this.delays = const {},
    this.loop = GifLoop.forever,
    this.size = 640,
    this.fit = GifFit.fit,
    this.format = GifFormat.gif,
    this.colours = GifColours.best,
    this.boomerang = false,
  });

  /// Every frame's delay, or the delay of frames without their own (milliseconds).
  final int delay;

  /// Whether frames have their own delays.
  final bool perFrame;

  /// Frames' own delays (milliseconds), with [perFrame].
  final Map<QuickToolInput, int> delays;

  /// How often it plays.
  final GifLoop loop;

  /// The longest side, in pixels.
  final int size;

  /// How photos of another shape go in.
  final GifFit fit;

  /// GIF or animated PNG.
  final GifFormat format;

  /// A GIF's colours.
  final GifColours colours;

  /// Whether it plays forwards then backwards.
  final bool boomerang;

  /// The delay of [photo] (milliseconds).
  int delayOf(QuickToolInput photo) => perFrame ? delays[photo] ?? delay : delay;

  /// A copy with the fields given.
  MakeGifSettings copyWith({
    int? delay,
    bool? perFrame,
    Map<QuickToolInput, int>? delays,
    GifLoop? loop,
    int? size,
    GifFit? fit,
    GifFormat? format,
    GifColours? colours,
    bool? boomerang,
  }) =>
      MakeGifSettings(
        delay: delay ?? this.delay,
        perFrame: perFrame ?? this.perFrame,
        delays: delays ?? this.delays,
        loop: loop ?? this.loop,
        size: size ?? this.size,
        fit: fit ?? this.fit,
        format: format ?? this.format,
        colours: colours ?? this.colours,
        boomerang: boomerang ?? this.boomerang,
      );

  /// How the animation is saved.
  ImageOutput get output => ImageOutput(
        format == GifFormat.gif ? ImageFileFormat.gif : ImageFileFormat.png,
        frames: ImageFrames.animation,
        loops: loop.repeats,
        colours: format == GifFormat.gif ? colours.count : 0,
        dither: colours.dither,
        keep: ImageMetadataKeep.colourOnly,
      );

  @override
  bool operator ==(Object other) =>
      other is MakeGifSettings &&
      other.delay == delay &&
      other.perFrame == perFrame &&
      _sameMap(other.delays, delays) &&
      other.loop == loop &&
      other.size == size &&
      other.fit == fit &&
      other.format == format &&
      other.colours == colours &&
      other.boomerang == boomerang;

  @override
  int get hashCode => Object.hash(delay, perFrame, delays.length, loop, size, fit, format, colours, boomerang);
}

bool _sameMap<K, V>(Map<K, V> a, Map<K, V> b) => a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

/// Keys of Make GIF's parts (tests).
abstract final class MakeGifKeys {
  /// Same delay for all, or per frame.
  static const sameDelay = ValueKey('make-gif-same-delay');
  static const perFrame = ValueKey('make-gif-per-frame');

  /// The delay slider.
  static const delay = ValueKey('make-gif-delay');

  /// Chips.
  static ValueKey<String> loop(GifLoop l) => ValueKey('make-gif-loop-${l.name}');
  static ValueKey<String> size(int s) => ValueKey('make-gif-size-$s');
  static ValueKey<String> fit(GifFit f) => ValueKey('make-gif-fit-${f.name}');
  static ValueKey<String> format(GifFormat f) => ValueKey('make-gif-format-${f.name}');
  static ValueKey<String> colours(GifColours c) => ValueKey('make-gif-colours-${c.name}');

  /// Boomerang.
  static const boomerang = ValueKey('make-gif-boomerang');
}

/// Make GIF's logic.
final class MakeGifSpec extends QuickToolSpec<MakeGifSettings> {
  /// The spec.
  const MakeGifSpec();

  @override
  MakeGifSettings initialSettings(QuickToolContext context) => const MakeGifSettings();

  // The tool decides the format (its own chips): no shared panel.
  @override
  QuickOutputPanel? get outputPanel => null;

  // The frames play in the photos' order, dragged in the strip.
  @override
  bool get reorderable => true;

  @override
  String actionLabel(int photos) => 'Make GIF';

  @override
  String get runningLabel => 'Making the animation';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, MakeGifSettings settings, ValueChanged<MakeGifSettings> update) =>
      _MakeGifOptions(photos: tool.photos, current: tool.current, settings: settings, update: update);

  @override
  QuickPreviewRequest? preview(QuickToolContext context, MakeGifSettings settings, QuickOutputSettings output) {
    if (context.info == null) return null;
    final frames = context.photos;
    return QuickPreviewRequest.built((c) => _animation(c, frames, settings, preview: true), saveAs: settings.output);
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, MakeGifSettings settings, QuickOutputSettings output) {
    final frames = context.photos;
    return [
      QuickToolJob.built(
        inputs: [for (var i = 0; i < frames.length; i++) i],
        name: _outputName(frames.first.name),
        builder: (c) => _animation(c, frames, settings, preview: false),
      ),
    ];
  }
}

/// The animation's name without its extension: "beach animation".
String _outputName(String first) {
  final name = quickToolOutputName(first, suffix: 'animation', extension: 'x');
  return name.substring(0, name.length - 2);
}

/// The frames' order of [count] photos: forwards, then back without repeating the ends.
List<int> gifSequence(int count, {required bool boomerang}) => [
      for (var i = 0; i < count; i++) i,
      if (boomerang) for (var i = count - 2; i > 0; i--) i,
    ];

/// The frame of an animation whose first photo is [width] x [height], longest side [side].
(int, int) gifCanvas(int width, int height, int side) {
  final s = side / math.max(width, height);
  return (math.max(1, (width * s).round()), math.max(1, (height * s).round()));
}

/// The chain putting a [width] x [height] photo (input 0) into a [cw] x [ch] frame by [fit].
ImageChain _gifFrameChain(int width, int height, int cw, int ch, GifFit fit) {
  final scale = fit == GifFit.fit ? math.min(cw / width, ch / height) : math.max(cw / width, ch / height);
  final w = math.max(1, (width * scale).round()), h = math.max(1, (height * scale).round());
  final layer = fit == GifFit.fit
      ? ImageLayer(0, x: (cw - w) ~/ 2, y: (ch - h) ~/ 2, ops: [const ImageOrient.upright(), ImageResize(w, h)])
      : ImageLayer(0, ops: [
          const ImageOrient.upright(),
          ImageResize(w, h),
          ImageCrop(math.max(0, (w - cw) ~/ 2), math.max(0, (h - ch) ~/ 2), math.min(cw, w), math.min(ch, h)),
        ]);
  return ImageChain.canvas(cw, ch, colour: ImageColour.black, alpha: false, ops: [layer])
      .savedAs(const ImageOutput(ImageFileFormat.png, effort: ImagePngEffort.fast, keep: ImageMetadataKeep.colourOnly));
}

/// Frames made for previews, newest last, at most [_cacheBytes] together.
final LinkedHashMap<String, Uint8List> _frameCache = LinkedHashMap();
const int _cacheBytes = 16 << 20;

/// Empties the preview's frames (tests start without them).
@visibleForTesting
void clearGifFrameCache() => _frameCache.clear();

Uint8List? _cached(String key) {
  final bytes = _frameCache.remove(key);
  if (bytes != null) _frameCache[key] = bytes;
  return bytes;
}

void _keep(String key, Uint8List bytes) {
  _frameCache[key] = bytes;
  var total = _frameCache.values.fold(0, (sum, b) => sum + b.length);
  while (total > _cacheBytes && _frameCache.length > 1) {
    total -= _frameCache.remove(_frameCache.keys.first)!.length;
  }
}

/// Each photo fitted to the frame and read back, then joined in order with its delay. Photos are
/// opened one at a time and closed once their frame is made.
Future<QuickBuiltChain> _animation(QuickChainContext c, List<QuickToolInput> photos, MakeGifSettings s, {required bool preview}) async {
  final frames = <ImageSource>[];
  (int, int)? canvas;
  for (final photo in photos) {
    String keyOf((int, int) frame) => '${photo.path}|${photo.modifiedAt?.microsecondsSinceEpoch}|${s.fit.name}|$frame';
    var bytes = preview && canvas != null ? _cached(keyOf(canvas)) : null;
    if (bytes == null) {
      final source = await c.engine.open(photo.path);
      final (int, int) frame;
      try {
        final info = source.info;
        frame = canvas ??= gifCanvas(info.displayWidth, info.displayHeight, preview ? math.min(s.size, gifPreviewSide) : s.size);
        bytes = preview ? _cached(keyOf(frame)) : null;
        bytes ??= await c.engine.encode(_gifFrameChain(info.displayWidth, info.displayHeight, frame.$1, frame.$2, s.fit), [source], task: c.task);
      } finally {
        c.engine.close(source);
      }
      if (preview) _keep(keyOf(frame), bytes);
    }
    frames.add(await c.openBytes(bytes));
  }
  final order = gifSequence(photos.length, boomerang: s.boomerang);
  final chain = ImageChain.input(frames: [
    for (final i in order) ImageFrameRef(i, 0, Duration(milliseconds: s.delayOf(photos[i]))),
  ]).savedAs(s.output);
  return QuickBuiltChain(chain, frames);
}

String _seconds(int ms) => ms % 1000 == 0 ? '${ms ~/ 1000} s' : '${(ms / 1000).toStringAsFixed(ms % 100 == 0 ? 1 : 2)} s';

/// Make GIF's options: the delay (the photo on screen's, per frame), then loop, size, fit, format,
/// colours and boomerang. The frames' order is the photo strip's.
class _MakeGifOptions extends StatelessWidget {
  const _MakeGifOptions({required this.photos, required this.current, required this.settings, required this.update});

  final List<QuickToolInput> photos;
  final int current;
  final MakeGifSettings settings;
  final ValueChanged<MakeGifSettings> update;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final selected = current.clamp(0, photos.length - 1);
    final delay = s.perFrame ? s.delayOf(photos[selected]) : s.delay;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Delay',
          caption: s.perFrame ? 'Tap a photo above to set its own delay; hold and drag one to change the order.' : 'Hold and drag a photo above to change the order.',
          child: DovoExportChoices(
            choices: [
              DovoExportChoice(key: MakeGifKeys.sameDelay, label: 'Same for all', selected: !s.perFrame, onTap: () => update(s.copyWith(perFrame: false))),
              DovoExportChoice(key: MakeGifKeys.perFrame, label: 'Per frame', selected: s.perFrame, onTap: () => update(s.copyWith(perFrame: true))),
            ],
          ),
        ),
        QuickSliderRow(
          key: MakeGifKeys.delay,
          label: s.perFrame ? 'Frame ${selected + 1}' : 'Every frame',
          value: delay.toDouble(),
          min: 50,
          max: 3000,
          divisions: 59,
          valueText: _seconds(delay),
          onChanged: (v) {
            final ms = (v / 50).round() * 50;
            update(s.perFrame ? s.copyWith(delays: {...s.delays, photos[selected]: ms}) : s.copyWith(delay: ms));
          },
        ),
        _chips('Plays', [
          for (final l in GifLoop.values) DovoExportChoice(key: MakeGifKeys.loop(l), label: l.label, selected: l == s.loop, onTap: () => update(s.copyWith(loop: l))),
        ]),
        _chips('Size', caption: 'The longest side, in pixels.', [
          for (final size in gifSizes)
            DovoExportChoice(key: MakeGifKeys.size(size), label: '$size', selected: size == s.size, onTap: () => update(s.copyWith(size: size))),
        ]),
        _chips('Photos of another shape', caption: s.fit == GifFit.fit ? 'Shown whole, on black.' : 'Fill the frame; their edges are cut.', [
          for (final f in GifFit.values) DovoExportChoice(key: MakeGifKeys.fit(f), label: f.label, selected: f == s.fit, onTap: () => update(s.copyWith(fit: f))),
        ]),
        _chips('Format', caption: s.format == GifFormat.gif ? 'Plays everywhere; up to 256 colours.' : 'Full colour; larger files.', [
          for (final f in GifFormat.values)
            DovoExportChoice(key: MakeGifKeys.format(f), label: f.label, selected: f == s.format, onTap: () => update(s.copyWith(format: f))),
        ]),
        if (s.format == GifFormat.gif)
          _chips('Colours', caption: _coloursCaption(s.colours), [
            for (final c in GifColours.values)
              DovoExportChoice(key: MakeGifKeys.colours(c), label: c.label, selected: c == s.colours, onTap: () => update(s.copyWith(colours: c))),
          ]),
        Padding(
          padding: const EdgeInsets.only(bottom: DovoSpacing.lg),
          child: DovoGroupedList(
            children: [
              DovoSwitchRow(
                key: MakeGifKeys.boomerang,
                title: 'Boomerang',
                subtitle: 'Plays forwards, then backwards.',
                value: s.boomerang,
                onChanged: (v) => update(s.copyWith(boomerang: v)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

Widget _chips(String label, List<DovoExportChoice> choices, {String? caption}) =>
    DovoExportOptionRow(label: label, caption: caption, child: DovoExportChoices(choices: choices));

String _coloursCaption(GifColours c) => switch (c) {
      GifColours.best => '256 colours, smoothly blended: the best look.',
      GifColours.balanced => '128 colours: smaller, nearly as smooth.',
      GifColours.smallest => '48 colours in a fine pattern: the smallest file.',
    };
