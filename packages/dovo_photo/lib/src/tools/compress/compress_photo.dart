// Compress (ENGINE_TODO §3D photo tools): one or many photos saved smaller, at a quality level or
// to fit a file size. Each photo keeps its format (a HEIC stays HEIC where the system writes it,
// a PNG stays a lossless PNG compressed harder), or all become JPEG or HEIC.
//
// At a quality level the preview shows the photo as it will be saved, with about the size it will
// take. For a file size each photo is tried in memory at full size: the best quality that fits is
// kept, and a photo that doesn't fit even at the lowest quality (or a lossless one) is also made
// smaller, a few steps at most. Either way a lossy file never comes out larger than its original:
// the quality steps down until it is smaller. The result sheet shows every file's size before and
// after.

import 'dart:math' as math;

import 'package:dovo_data/domain.dart' show formatDataSize;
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

/// Compress, for the catalog.
const compressPhotoTool = QuickToolDefinition(
  id: QuickToolId.compress,
  title: 'Compress',
  description: 'Smaller files, same look',
  icon: DovoIcons.compress,
  keywords: ['compress', 'smaller', 'reduce', 'file size', 'shrink', 'optimise', 'optimize', 'quality', 'kb', 'mb', 'email'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<CompressSettings>(tool: tool, spec: const CompressPhotoSpec(), inputs: inputs);

/// What Compress aims at.
enum CompressTarget {
  /// A quality level, the same for every photo.
  quality('Quality'),

  /// A file size no photo goes over.
  size('File size');

  const CompressTarget(this.label);

  /// The chip label.
  final String label;
}

/// The format Compress saves in.
enum CompressFormat {
  /// Each photo's own (where the engine writes it).
  same('Same as original'),

  /// JPEG.
  jpeg('JPEG'),

  /// HEIC (where the system writes it).
  heic('HEIC');

  const CompressFormat(this.label);

  /// The chip label.
  final String label;
}

/// The file sizes offered, in bytes.
const List<int> compressSizes = [100000, 250000, 500000, 1000000, 2000000, 5000000];

/// The lowest and highest qualities Compress uses.
const int compressMinQuality = 10, compressMaxQuality = 95;

/// Compress's options.
@immutable
final class CompressSettings {
  /// The options.
  const CompressSettings({this.target = CompressTarget.quality, this.quality = 75, this.maxBytes = 1000000, this.format = CompressFormat.same});

  /// Quality or file size.
  final CompressTarget target;

  /// The quality, [compressMinQuality] to [compressMaxQuality].
  final int quality;

  /// The largest file, for [CompressTarget.size].
  final int maxBytes;

  /// The format.
  final CompressFormat format;

  /// A copy with the fields given.
  CompressSettings copyWith({CompressTarget? target, int? quality, int? maxBytes, CompressFormat? format}) => CompressSettings(
        target: target ?? this.target,
        quality: quality ?? this.quality,
        maxBytes: maxBytes ?? this.maxBytes,
        format: format ?? this.format,
      );

  @override
  bool operator ==(Object other) =>
      other is CompressSettings && other.target == target && other.quality == quality && other.maxBytes == maxBytes && other.format == format;

  @override
  int get hashCode => Object.hash(target, quality, maxBytes, format);
}

/// Keys of Compress's own parts (tests).
abstract final class CompressPhotoKeys {
  /// The target chips and each one.
  static const target = ValueKey('compress-target');
  static ValueKey<String> targetChip(CompressTarget t) => ValueKey('compress-target-${t.name}');

  /// The quality slider.
  static const quality = ValueKey('compress-quality');

  /// The file size chips and each one.
  static const size = ValueKey('compress-size');
  static ValueKey<String> sizeChip(int bytes) => ValueKey('compress-size-$bytes');

  /// The format chips and each one.
  static const format = ValueKey('compress-format');
  static ValueKey<String> formatChip(CompressFormat f) => ValueKey('compress-format-${f.name}');
}

/// The format a photo described by [info] is saved in: its own where the engine writes it and it
/// compresses (a BMP becomes a PNG; a WebP a JPEG, or a PNG when it has clear parts), or the one
/// chosen; HEIC only where the system writes it.
QuickOutputFormat compressFormatOf(ImageFileInfo info, CompressFormat format, ImageFeatures features) {
  final heic = features.writeHeic ? QuickOutputFormat.heic : QuickOutputFormat.jpeg;
  return switch (format) {
    CompressFormat.jpeg => QuickOutputFormat.jpeg,
    CompressFormat.heic => heic,
    CompressFormat.same => switch (QuickOutputFormat.ofSource(info.format)) {
        QuickOutputFormat.heic => heic,
        QuickOutputFormat.bmp => QuickOutputFormat.png,
        null => info.hasAlpha ?? false ? QuickOutputFormat.png : QuickOutputFormat.jpeg,
        final own => own,
      },
  };
}

/// The chain saving a photo described by [info] in [format] at [quality] with [details], made
/// [scale] times its size (1: as it is): upright, what the format needs, and the format's
/// strongest lossless compression.
ImageChain compressChain(ImageFileInfo info, QuickOutputFormat format, {required int quality, required QuickDetails details, double scale = 1}) {
  final settings = QuickOutputSettings(format: format, quality: quality, details: details);
  final out = settings.imageOutput(info);
  final (w, h) = (info.displayWidth, info.displayHeight);
  return settings.chainFor(info, ops: [
    if (scale < 1) ImageResize(math.max(1, (w * scale).round()), math.max(1, (h * scale).round())),
  ]).savedAs(ImageOutput(
    out.format,
    quality: out.quality,
    keep: out.keep,
    frames: out.frames,
    subsampling: out.subsampling,
    effort: ImagePngEffort.best,
  ));
}

/// The chain to save: the best quality up to [top] whose file fits [maxBytes] (when given) and,
/// for a lossy format, comes out smaller than the original (its size from [info], when known), so
/// Compress never makes a file larger. The range is halved with sizes [measure]d in memory; when
/// even the lowest quality misses [maxBytes] (or the format is lossless) the photo is made smaller
/// too, at most three times. Returns the smallest tried when nothing fits.
Future<ImageChain> compressToFit(
  ImageFileInfo info,
  QuickOutputFormat format, {
  int? maxBytes,
  int top = compressMaxQuality,
  required QuickDetails details,
  required QuickMeasure measure,
}) async {
  ImageChain chain(int quality, double scale) => compressChain(info, format, quality: quality, details: details, scale: scale);
  final original = format.lossy && info.bytes > 0 ? info.bytes - 1 : null;
  final limit = switch ((maxBytes, original)) {
    (final m?, final o?) => math.min(m, o),
    (final m, final o) => m ?? o,
  };
  if (limit == null) return chain(top, 1);
  var scale = 1.0;
  var smallest = chain(compressMinQuality, scale);
  for (var round = 0; round < 4; round++) {
    if (!format.lossy) {
      final c = chain(top, scale);
      final size = await measure(c);
      if (size <= limit) return c;
      smallest = c;
      scale *= math.sqrt(limit / size) * 0.95;
      continue;
    }
    final best = chain(top, scale);
    if (await measure(best) <= limit) return best;
    final worst = chain(compressMinQuality, scale);
    final worstSize = await measure(worst);
    smallest = worst;
    if (maxBytes != null && worstSize > maxBytes) {
      scale *= math.sqrt(maxBytes / worstSize) * 0.95;
      continue;
    }
    // It fits the size asked for but no quality beats the original: the smallest is the closest.
    if (worstSize > limit) return worst;
    // compressMinQuality fits and top doesn't: halve the range down to 5 steps.
    var (lo, hi) = (compressMinQuality, top);
    while (hi - lo > 5) {
      final mid = (lo + hi) ~/ 2;
      if (await measure(chain(mid, scale)) <= limit) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return chain(lo, scale);
  }
  return smallest;
}

/// Compress's logic.
final class CompressPhotoSpec extends QuickToolSpec<CompressSettings> {
  /// The spec.
  const CompressPhotoSpec();

  @override
  CompressSettings initialSettings(QuickToolContext context) => const CompressSettings();

  /// Only the details: the tool decides each file's format and quality.
  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(formats: false, quality: false);

  @override
  String actionLabel(int photos) => photos == 1 ? 'Compress photo' : 'Compress ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Compressing';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, CompressSettings settings, ValueChanged<CompressSettings> update) {
    final info = tool.info;
    final estimate = tool.estimate;
    final formats = [
      for (final f in CompressFormat.values)
        if (f != CompressFormat.heic || tool.features.writeHeic) f,
    ];
    final own = info == null ? null : compressFormatOf(info, settings.format, tool.features);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          key: CompressPhotoKeys.target,
          label: 'Make smaller by',
          child: DovoExportChoices(choices: [
            for (final t in CompressTarget.values)
              DovoExportChoice(
                key: CompressPhotoKeys.targetChip(t),
                label: t.label,
                selected: t == settings.target,
                onTap: () => update(settings.copyWith(target: t)),
              ),
          ]),
        ),
        if (settings.target == CompressTarget.quality)
          QuickSliderRow(
            key: CompressPhotoKeys.quality,
            label: 'Quality',
            value: settings.quality.toDouble(),
            min: compressMinQuality.toDouble(),
            max: compressMaxQuality.toDouble(),
            divisions: compressMaxQuality - compressMinQuality,
            caption: switch ((info, estimate, own?.lossy)) {
              (final i?, final e?, true) when i.bytes > 0 && e >= i.bytes =>
                'Now ${formatDataSize(i.bytes)}, already smaller than this quality makes it: the quality steps down until it is smaller.',
              (final i?, final e?, true) => 'About ${formatDataSize(e)} for this photo, now ${formatDataSize(i.bytes)}',
              (_, _, false) => '${own!.label} stays lossless: it is compressed harder, not changed.',
              _ => null,
            },
            onChanged: (v) => update(settings.copyWith(quality: v.round())),
          )
        else
          DovoExportOptionRow(
            key: CompressPhotoKeys.size,
            label: 'At most',
            caption: 'Each photo gets the best quality that fits; one that doesn’t fit is made smaller too.',
            child: DovoExportChoices(choices: [
              for (final bytes in compressSizes)
                DovoExportChoice(
                  key: CompressPhotoKeys.sizeChip(bytes),
                  label: formatDataSize(bytes),
                  selected: bytes == settings.maxBytes,
                  onTap: () => update(settings.copyWith(maxBytes: bytes)),
                ),
            ]),
          ),
        DovoExportOptionRow(
          key: CompressPhotoKeys.format,
          label: 'Format',
          caption: switch (settings.format) {
            CompressFormat.same => 'Each photo keeps its format; HEIC and JPEG get smaller the most.',
            CompressFormat.jpeg => 'Opens everywhere; clear parts become white.',
            CompressFormat.heic => 'About half a JPEG’s size; newer devices.',
          },
          child: DovoExportChoices(choices: [
            for (final f in formats)
              DovoExportChoice(
                key: CompressPhotoKeys.formatChip(f),
                label: f.label,
                selected: f == settings.format,
                onTap: () => update(settings.copyWith(format: f)),
              ),
          ]),
        ),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, CompressSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    final format = compressFormatOf(info, settings.format, context.features);
    // At a quality the preview shows the saved look and gives the estimate; for a file size the
    // quality is found per photo when it runs.
    final quality = settings.target == CompressTarget.quality ? settings.quality : compressMaxQuality;
    final chain = compressChain(info, format, quality: quality, details: output.details);
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: chain,
      saveAs: settings.target == CompressTarget.quality ? QuickOutputSettings(format: format, quality: quality).imageOutput(info, still: true) : null,
      size: (info.displayWidth, info.displayHeight),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, CompressSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: compressOutputName(context.photos[i].name),
            chain: (info) =>
                compressChain(info, compressFormatOf(info, settings.format, context.features), quality: settings.quality, details: output.details),
            refine: (info, measure) => compressToFit(
              info,
              compressFormatOf(info, settings.format, context.features),
              maxBytes: settings.target == CompressTarget.size ? settings.maxBytes : null,
              top: settings.target == CompressTarget.size ? compressMaxQuality : settings.quality,
              details: output.details,
              measure: measure,
            ),
          ),
      ];
}

/// The new file's name without its extension ("beach compressed").
String compressOutputName(String source) {
  final name = quickToolOutputName(source, suffix: 'compressed', extension: 'x');
  return name.substring(0, name.length - 2);
}
