// GIF to photos (ENGINE_TODO §3D photo tools): the frames of animated GIFs, PNGs or WebPs saved as
// photos (PNG or JPEG): every frame, every second (third, …) frame, or a range. Each frame is saved
// as the animation shows it (earlier frames drawn under it), one file per frame named in order
// ("spinner frame 01.png"). A range or a step applies to every animation picked, within its own
// frames. The preview shows the first frame saved, as the chosen format saves it.

import 'dart:math' as math;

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

/// GIF to photos, for the catalog.
const gifToPhotosTool = QuickToolDefinition(
  id: QuickToolId.gifToPhotos,
  title: 'GIF to photos',
  description: 'Frames of an animation as photos',
  icon: DovoIcons.gifFrames,
  keywords: ['gif', 'frames', 'split', 'extract', 'animation', 'apng', 'webp', 'stills', 'sequence'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<GifToPhotosSettings>(tool: tool, spec: const GifToPhotosSpec(), inputs: inputs);

/// Which frames are saved.
enum GifFramePick {
  /// Every frame.
  all('All frames'),

  /// Every second, third, … frame, from the first.
  step('Every few'),

  /// From one frame to another.
  range('A range');

  const GifFramePick(this.label);

  /// The chip label.
  final String label;
}

/// GIF to photos' settings.
@immutable
final class GifToPhotosSettings {
  /// The settings; [step] 2 to 10, [first] and [last] counted from 1 ([last] null: the end).
  const GifToPhotosSettings({this.pick = GifFramePick.all, this.step = 2, this.first = 1, this.last});

  /// Which frames.
  final GifFramePick pick;

  /// Every [step]th frame, with [GifFramePick.step].
  final int step;

  /// The range's first frame, from 1.
  final int first;

  /// The range's last frame, from 1 (null: the last one).
  final int? last;

  /// The frames (from 0) of an animation of [count] frames that are saved, in order.
  List<int> framesOf(int count) {
    if (count <= 1) return const [0];
    switch (pick) {
      case GifFramePick.all:
        return [for (var i = 0; i < count; i++) i];
      case GifFramePick.step:
        return [for (var i = 0; i < count; i += step) i];
      case GifFramePick.range:
        final from = (first - 1).clamp(0, count - 1);
        final to = ((last ?? count) - 1).clamp(from, count - 1);
        return [for (var i = from; i <= to; i++) i];
    }
  }

  /// A copy with the fields given.
  GifToPhotosSettings copyWith({GifFramePick? pick, int? step, int? first, int? last}) =>
      GifToPhotosSettings(pick: pick ?? this.pick, step: step ?? this.step, first: first ?? this.first, last: last ?? this.last);

  @override
  bool operator ==(Object other) => other is GifToPhotosSettings && other.pick == pick && other.step == step && other.first == first && other.last == last;

  @override
  int get hashCode => Object.hash(pick, step, first, last);
}

/// Keys of GIF to photos' parts (tests).
abstract final class GifToPhotosKeys {
  /// The line about the animation on screen.
  static const source = ValueKey('gif-to-photos-source');

  /// A pick chip.
  static ValueKey<String> pick(GifFramePick p) => ValueKey('gif-to-photos-pick-${p.name}');

  /// The sliders.
  static const step = ValueKey('gif-to-photos-step');
  static const first = ValueKey('gif-to-photos-first');
  static const last = ValueKey('gif-to-photos-last');
}

/// GIF to photos' logic.
final class GifToPhotosSpec extends QuickToolSpec<GifToPhotosSettings> {
  /// The spec.
  const GifToPhotosSpec();

  @override
  GifToPhotosSettings initialSettings(QuickToolContext context) => const GifToPhotosSettings();

  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings(format: QuickOutputFormat.png, details: QuickDetails.none);

  // Animations carry no camera details worth a choice.
  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(allowed: {QuickOutputFormat.png, QuickOutputFormat.jpeg}, details: false);

  @override
  String actionLabel(int photos) => 'Save frames';

  @override
  String get runningLabel => 'Splitting';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, GifToPhotosSettings settings, ValueChanged<GifToPhotosSettings> update) {
    final info = tool.info;
    final count = info?.frames ?? 1;
    final picked = settings.framesOf(count).length;
    final last = settings.last == null ? count : math.min(settings.last!, count);
    final first = math.min(settings.first, last);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (info != null)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: Text(
              info.frames > 1
                  ? '${info.frames} frames · ${info.displayWidth} × ${info.displayHeight} · ${picked == 1 ? '1 photo' : '$picked photos'} from this one'
                  : 'A still photo: one frame · ${info.displayWidth} × ${info.displayHeight}',
              key: GifToPhotosKeys.source,
              style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        DovoExportOptionRow(
          label: 'Frames',
          caption: tool.photos.length > 1 && settings.pick != GifFramePick.all ? 'The same frames of each animation, within its own.' : null,
          child: DovoExportChoices(
            choices: [
              for (final p in GifFramePick.values)
                DovoExportChoice(key: GifToPhotosKeys.pick(p), label: p.label, selected: p == settings.pick, onTap: () => update(settings.copyWith(pick: p))),
            ],
          ),
        ),
        if (settings.pick == GifFramePick.step)
          QuickSliderRow(
            key: GifToPhotosKeys.step,
            label: 'Every',
            value: settings.step.toDouble(),
            min: 2,
            max: 10,
            divisions: 8,
            valueText: _ordinal(settings.step),
            caption: 'Frame 1, then every ${_ordinal(settings.step)} frame.',
            onChanged: (v) => update(settings.copyWith(step: v.round())),
          ),
        if (settings.pick == GifFramePick.range && count > 1) ...[
          QuickSliderRow(
            key: GifToPhotosKeys.first,
            label: 'From frame',
            value: first.toDouble(),
            min: 1,
            max: count.toDouble(),
            divisions: count - 1,
            onChanged: (v) {
              final from = v.round();
              update(GifToPhotosSettings(pick: settings.pick, step: settings.step, first: from, last: math.max(from, last)));
            },
          ),
          QuickSliderRow(
            key: GifToPhotosKeys.last,
            label: 'To frame',
            value: last.toDouble(),
            min: 1,
            max: count.toDouble(),
            divisions: count - 1,
            onChanged: (v) {
              final to = v.round();
              update(GifToPhotosSettings(pick: settings.pick, step: settings.step, first: math.min(first, to), last: to));
            },
          ),
        ],
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, GifToPhotosSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: ImageChain.input(frame: settings.framesOf(info.frames).first, ops: [const ImageOrient.upright(), ...output.formatOps(info)]),
      saveAs: output.imageOutput(info, still: true),
      size: (info.displayWidth, info.displayHeight),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, GifToPhotosSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: gifToPhotosOutputName(context.photos[i].name),
            chain: (info) => gifFramesChain(info, settings.framesOf(info.frames), output),
          ),
      ];
}

/// The chain saving [frames] of the animation described by [info], one file each.
ImageChain gifFramesChain(ImageFileInfo info, List<int> frames, QuickOutputSettings output) {
  final saved = output.imageOutput(info, still: true);
  return ImageChain.input(
    ops: [const ImageOrient.upright(), ...output.formatOps(info)],
    frames: [for (final f in frames) ImageFrameRef(0, f, Duration.zero)],
  ).savedAs(ImageOutput(saved.format, quality: saved.quality, keep: saved.keep, subsampling: saved.subsampling, frames: ImageFrames.each));
}

/// The frames' name without the number and the extension: "spinner frame".
String gifToPhotosOutputName(String source) {
  final name = quickToolOutputName(source, suffix: 'frame', extension: 'x');
  return name.substring(0, name.length - 2);
}

String _ordinal(int n) => switch (n) {
      2 => '2nd',
      3 => '3rd',
      _ => '${n}th',
    };
