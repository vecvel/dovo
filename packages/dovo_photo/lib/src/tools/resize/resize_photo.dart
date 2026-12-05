// Resize (ENGINE_TODO §3D photo tools): one or many photos given new pixel sizes, by the long
// edge, by a percentage, or to an exact width × height. With the proportions kept, every photo
// gets the width and a height of its own shape; without, Fit keeps the whole photo inside the
// size, Fill covers it and trims the overflow from the middle, Stretch pulls it to the size.
// Presets give the common sizes (posts, stories, link previews, 720p to 4K).
//
// Nothing is made bigger unless Allow enlarging is on: a photo already smaller than the size
// keeps its pixels (Fill still trims it to the shape). The preview shows the result and, for JPEG
// and HEIC, about the size the file will take.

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

/// Resize, for the catalog.
const resizePhotoTool = QuickToolDefinition(
  id: QuickToolId.resize,
  title: 'Resize',
  description: 'New width and height',
  icon: DovoIcons.resize,
  keywords: ['resize', 'scale', 'dimensions', 'pixels', 'width', 'height', 'smaller', 'bigger', '4k', '1080p', 'story', 'post'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<ResizeSettings>(tool: tool, spec: const ResizePhotoSpec(), inputs: inputs);

/// How the new size is given.
enum ResizeBy {
  /// The longer side, in pixels.
  longEdge('Long edge'),

  /// A share of the photo's size.
  percent('Percentage'),

  /// A width and a height.
  exact('Width × height');

  const ResizeBy(this.label);

  /// The chip label.
  final String label;
}

/// How a photo meets an exact size of another shape.
enum ResizeFit {
  /// The whole photo inside the size.
  fit('Fit'),

  /// The size covered, the overflow trimmed from the middle.
  fill('Fill'),

  /// Pulled to the size.
  stretch('Stretch');

  const ResizeFit(this.label);

  /// The chip label.
  final String label;
}

/// A common exact size.
@immutable
final class ResizePreset {
  /// The preset [label] of [width] × [height].
  const ResizePreset(this.label, this.width, this.height);

  /// The chip label.
  final String label;

  /// Width.
  final int width;

  /// Height.
  final int height;
}

/// The exact sizes offered.
const List<ResizePreset> resizePresets = [
  ResizePreset('Square post', 1080, 1080),
  ResizePreset('Portrait post', 1080, 1350),
  ResizePreset('Story', 1080, 1920),
  ResizePreset('Link preview', 1200, 630),
  ResizePreset('720p', 1280, 720),
  ResizePreset('1080p', 1920, 1080),
  ResizePreset('4K', 3840, 2160),
];

/// The long edges offered.
const List<int> resizeLongEdges = [640, 1080, 1280, 1920, 2560, 3840];

/// The largest side Resize makes.
const int resizeMaxSide = 16384;

/// Resize's options.
@immutable
final class ResizeSettings {
  /// The options.
  const ResizeSettings({
    this.by = ResizeBy.longEdge,
    this.longEdge = 1920,
    this.percent = 50,
    this.width = 1920,
    this.height = 1080,
    this.keepProportions = true,
    this.fit = ResizeFit.fit,
    this.enlarge = false,
  });

  /// How the size is given.
  final ResizeBy by;

  /// The long edge, in pixels.
  final int longEdge;

  /// The percentage, 1 to 100 (to 400 when enlarging).
  final int percent;

  /// The exact width.
  final int width;

  /// The exact height (with [keepProportions], only what the photo on screen gets).
  final int height;

  /// Whether every photo keeps its shape: the width given, the height its own.
  final bool keepProportions;

  /// How a photo meets an exact size of another shape.
  final ResizeFit fit;

  /// Whether smaller photos are made bigger.
  final bool enlarge;

  /// A copy with the fields given.
  ResizeSettings copyWith({ResizeBy? by, int? longEdge, int? percent, int? width, int? height, bool? keepProportions, ResizeFit? fit, bool? enlarge}) =>
      ResizeSettings(
        by: by ?? this.by,
        longEdge: longEdge ?? this.longEdge,
        percent: percent ?? this.percent,
        width: width ?? this.width,
        height: height ?? this.height,
        keepProportions: keepProportions ?? this.keepProportions,
        fit: fit ?? this.fit,
        enlarge: enlarge ?? this.enlarge,
      );

  @override
  bool operator ==(Object other) =>
      other is ResizeSettings &&
      other.by == by &&
      other.longEdge == longEdge &&
      other.percent == percent &&
      other.width == width &&
      other.height == height &&
      other.keepProportions == keepProportions &&
      other.fit == fit &&
      other.enlarge == enlarge;

  @override
  int get hashCode => Object.hash(by, longEdge, percent, width, height, keepProportions, fit, enlarge);
}

/// Keys of Resize's own parts (tests).
abstract final class ResizePhotoKeys {
  /// The way chips and each one.
  static const by = ValueKey('resize-by');
  static ValueKey<String> byChip(ResizeBy b) => ValueKey('resize-by-${b.name}');

  /// A long edge chip.
  static ValueKey<String> edgeChip(int px) => ValueKey('resize-edge-$px');

  /// The number fields.
  static const longEdge = ValueKey('resize-long-edge');
  static const width = ValueKey('resize-width');
  static const height = ValueKey('resize-height');

  /// The percentage slider.
  static const percent = ValueKey('resize-percent');

  /// Keep proportions and Allow enlarging.
  static const keepProportions = ValueKey('resize-keep-proportions');
  static const enlarge = ValueKey('resize-enlarge');

  /// A fit chip.
  static ValueKey<String> fitChip(ResizeFit f) => ValueKey('resize-fit-${f.name}');

  /// A preset chip.
  static ValueKey<String> presetChip(ResizePreset p) => ValueKey('resize-preset-${p.width}x${p.height}');

  /// The line saying what the photo on screen becomes.
  static const result = ValueKey('resize-result');
}

/// What a photo of [w] × [h] (upright) becomes: the part of it kept (a centred crop for Fill, null
/// for all of it) and the new size.
@immutable
final class ResizePlan {
  /// The plan.
  const ResizePlan(this.width, this.height, [this.crop]);

  /// The new width.
  final int width;

  /// The new height.
  final int height;

  /// The part kept: x, y, width, height (null: the whole photo).
  final (int, int, int, int)? crop;

  /// The engine's steps (none when nothing changes).
  List<ImageOp> ops(int w, int h) => [
        if (crop case (final x, final y, final cw, final ch)) ImageCrop(x, y, cw, ch),
        if (crop != null || width != w || height != h) ImageResize(width, height),
      ];
}

int _side(double v) => v.round().clamp(1, resizeMaxSide);

/// The plan for a photo of [w] × [h] (upright) under [s].
ResizePlan resizePlanFor(int w, int h, ResizeSettings s) {
  double cap(double scale) => s.enlarge ? scale : math.min(scale, 1);
  ResizePlan scaled(double k) => ResizePlan(_side(w * k), _side(h * k));
  switch (s.by) {
    case ResizeBy.longEdge:
      return scaled(cap(s.longEdge / math.max(w, h)));
    case ResizeBy.percent:
      return scaled(cap(s.percent / 100));
    case ResizeBy.exact when s.keepProportions:
      return scaled(cap(s.width / w));
    case ResizeBy.exact:
      final (tw, th) = (s.width.toDouble(), s.height.toDouble());
      switch (s.fit) {
        case ResizeFit.fit:
          return scaled(cap(math.min(tw / w, th / h)));
        case ResizeFit.fill:
          // The size's shape, as large as the photo allows, from the middle; without enlarging, a
          // photo smaller than the size keeps its own pixels in that shape.
          final k = math.max(tw / w, th / h);
          final cropW = (tw / k).round().clamp(1, w);
          final cropH = (th / k).round().clamp(1, h);
          final crop = ((w - cropW) ~/ 2, (h - cropH) ~/ 2, cropW, cropH);
          return k > 1 && !s.enlarge ? ResizePlan(cropW, cropH, crop) : ResizePlan(_side(tw), _side(th), crop);
        case ResizeFit.stretch:
          final k = math.max(tw / w, th / h);
          return k > 1 && !s.enlarge ? ResizePlan(_side(tw / k), _side(th / k)) : ResizePlan(_side(tw), _side(th));
      }
  }
}

/// Resize's logic.
final class ResizePhotoSpec extends QuickToolSpec<ResizeSettings> {
  /// The spec.
  const ResizePhotoSpec();

  @override
  ResizeSettings initialSettings(QuickToolContext context) {
    final info = context.info;
    if (info == null) return const ResizeSettings();
    // The exact size starts as the photo's own shape at 1920 wide.
    return ResizeSettings(height: _side(1920 * info.displayHeight / info.displayWidth));
  }

  /// Each photo in its own format, where the engine writes it.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => QuickOutputSettings.ownFormat(context.features);

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(keep: true);

  /// Every photo's size is needed to leave out the ones already that size.
  @override
  bool get readsAllPhotos => true;

  @override
  String actionLabel(int photos) => photos == 1 ? 'Resize photo' : 'Resize ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Resizing';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, ResizeSettings settings, ValueChanged<ResizeSettings> update) {
    final info = tool.info;
    final aspect = info == null ? null : info.displayHeight / info.displayWidth;
    final plan = info == null ? null : resizePlanFor(info.displayWidth, info.displayHeight, settings);
    final maxPercent = settings.enlarge ? 400 : 100;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          key: ResizePhotoKeys.by,
          label: 'Resize by',
          child: DovoExportChoices(choices: [
            for (final b in ResizeBy.values)
              DovoExportChoice(key: ResizePhotoKeys.byChip(b), label: b.label, selected: b == settings.by, onTap: () => update(settings.copyWith(by: b))),
          ]),
        ),
        ...switch (settings.by) {
          ResizeBy.longEdge => [
              _fields([_field(ResizePhotoKeys.longEdge, 'Long edge', settings.longEdge, (v) => update(settings.copyWith(longEdge: v)))]),
              Padding(
                padding: const EdgeInsets.only(bottom: DovoSpacing.md),
                child: DovoExportChoices(choices: [
                  for (final px in resizeLongEdges)
                    DovoExportChoice(
                      key: ResizePhotoKeys.edgeChip(px),
                      label: '$px',
                      selected: px == settings.longEdge,
                      onTap: () => update(settings.copyWith(longEdge: px)),
                    ),
                ]),
              ),
            ],
          ResizeBy.percent => [
              QuickSliderRow(
                key: ResizePhotoKeys.percent,
                label: 'Size',
                value: math.min(settings.percent, maxPercent).toDouble(),
                min: 1,
                max: maxPercent.toDouble(),
                divisions: maxPercent - 1,
                valueText: '${math.min(settings.percent, maxPercent)}%',
                onChanged: (v) => update(settings.copyWith(percent: v.round())),
              ),
            ],
          ResizeBy.exact => [
              _fields([
                _field(ResizePhotoKeys.width, 'Width', settings.width, (v) {
                  update(settings.copyWith(width: v, height: settings.keepProportions && aspect != null ? _side(v * aspect) : null));
                }),
                _field(ResizePhotoKeys.height, 'Height', settings.keepProportions && aspect != null ? _side(settings.width * aspect) : settings.height, (v) {
                  update(settings.keepProportions && aspect != null ? settings.copyWith(width: _side(v / aspect), height: v) : settings.copyWith(height: v));
                }),
              ]),
              QuickSettingsGroup(children: [
                DovoSwitchRow(
                  key: ResizePhotoKeys.keepProportions,
                  title: 'Keep proportions',
                  subtitle: settings.keepProportions ? 'Each photo gets this width and a height of its own shape.' : null,
                  value: settings.keepProportions,
                  onChanged: (v) => update(settings.copyWith(keepProportions: v, height: aspect == null ? null : _side(settings.width * aspect))),
                ),
              ]),
              if (!settings.keepProportions)
                DovoExportOptionRow(
                  label: 'Fit',
                  caption: switch (settings.fit) {
                    ResizeFit.fit => 'The whole photo, inside the size.',
                    ResizeFit.fill => 'Covers the size; the edges are trimmed.',
                    ResizeFit.stretch => 'Pulled to the size, changing its shape.',
                  },
                  child: DovoExportChoices(choices: [
                    for (final f in ResizeFit.values)
                      DovoExportChoice(key: ResizePhotoKeys.fitChip(f), label: f.label, selected: f == settings.fit, onTap: () => update(settings.copyWith(fit: f))),
                  ]),
                ),
              DovoExportOptionRow(
                label: 'Sizes',
                child: DovoExportChoices(choices: [
                  for (final p in resizePresets)
                    DovoExportChoice(
                      key: ResizePhotoKeys.presetChip(p),
                      label: p.label,
                      selected: !settings.keepProportions && p.width == settings.width && p.height == settings.height,
                      // A preset is a shape of its own: proportions go, the photo fills it.
                      onTap: () => update(settings.copyWith(
                        width: p.width,
                        height: p.height,
                        keepProportions: false,
                        fit: settings.keepProportions ? ResizeFit.fill : null,
                      )),
                    ),
                ]),
              ),
            ],
        },
        QuickSettingsGroup(children: [
          DovoSwitchRow(
            key: ResizePhotoKeys.enlarge,
            title: 'Allow enlarging',
            subtitle: settings.enlarge ? 'Smaller photos are made bigger to reach the size.' : 'Smaller photos keep their size.',
            value: settings.enlarge,
            onChanged: (v) => update(settings.copyWith(enlarge: v)),
          ),
        ]),
        if (info != null && plan != null)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: Text(
              resizeResultLine(info.displayWidth, info.displayHeight, plan),
              key: ResizePhotoKeys.result,
              style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
      ],
    );
  }

  /// Number fields under one label column as wide as the widest label, so the fields line up.
  Widget _fields(List<TableRow> rows) => Table(
        columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: rows,
      );

  TableRow _field(Key key, String label, int value, ValueChanged<int> onChanged) => TableRow(children: [
        Padding(
          padding: const EdgeInsets.only(right: DovoSpacing.sm, bottom: DovoSpacing.sm),
          child: ExcludeSemantics(child: Text(label, style: DovoTextStyles.label.copyWith(color: DovoColors.textSecondary))),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: DovoSpacing.sm),
          child: DovoNumberField(
            key: key,
            semanticLabel: label,
            value: value.toDouble(),
            min: 1,
            max: resizeMaxSide.toDouble(),
            unit: 'px',
            onChanged: (v) => onChanged(v.round()),
          ),
        ),
      ]);

  @override
  QuickPreviewRequest? preview(QuickToolContext context, ResizeSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    final (w, h) = (info.displayWidth, info.displayHeight);
    final plan = resizePlanFor(w, h, settings);
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: output.chainFor(info, ops: plan.ops(w, h)),
      saveAs: output.imageOutput(info, still: true),
      size: (plan.width, plan.height),
    );
  }

  /// A photo already that size is left out when saving would only copy it; with none left the
  /// run button is off.
  @override
  List<QuickToolJob> jobs(QuickToolContext context, ResizeSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          if (!_stays(context.infoOf(i), settings, output))
            QuickToolJob.single(
              i,
              name: resizeOutputName(context.photos[i].name),
              chain: (info) {
                final (w, h) = (info.displayWidth, info.displayHeight);
                return output.chainFor(info, ops: resizePlanFor(w, h, settings).ops(w, h));
              },
            ),
      ];

  /// A line of the result sheet for the photos left out because they were already that size.
  @override
  Future<QuickRunNote?> afterRun(BuildContext context, QuickToolContext tool, ResizeSettings settings, QuickToolRunResult result) async {
    final left = tool.photos.length - result.outputs.length - result.failures.length;
    if (result.cancelled || left <= 0) return null;
    return QuickRunNote(left == 1 ? '1 photo was already that size and is left as it is.' : '$left photos were already that size and are left as they are.');
  }
}

/// Whether the photo described by [info] already is the size [settings] make and saving it with
/// [output] would only copy it (unknown: no).
bool _stays(ImageFileInfo? info, ResizeSettings settings, QuickOutputSettings output) {
  if (info == null) return false;
  final (w, h) = (info.displayWidth, info.displayHeight);
  return _unchanged(w, h, resizePlanFor(w, h, settings)) && output.keepsAsIs(info);
}

bool _unchanged(int w, int h, ResizePlan plan) => plan.width == w && plan.height == h && plan.crop == null;

/// "4032 × 3024 → 1920 × 1440", or when nothing changes "Stays 800 × 600" and that it is saved
/// only for another format or fewer details.
String resizeResultLine(int w, int h, ResizePlan plan) =>
    _unchanged(w, h, plan) ? 'Stays $w × $h: saved only for another format or fewer details' : '$w × $h → ${plan.width} × ${plan.height}';

/// The new file's name without its extension ("beach resized").
String resizeOutputName(String source) {
  final name = quickToolOutputName(source, suffix: 'resized', extension: 'x');
  return name.substring(0, name.length - 2);
}
