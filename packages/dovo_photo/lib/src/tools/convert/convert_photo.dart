// Convert photo (ENGINE_TODO §3D photo tools): one or many photos saved in another format (JPEG,
// PNG, HEIC where the system writes it, GIF, TIFF, BMP), keeping or removing their details. The
// reference tool for the lanes: it is built only from the shared kit (../kit), so its pieces are
// the pattern to copy: a definition for the catalog, a spec with the settings, the preview and the
// jobs, and nothing else.
//
// Each photo is turned upright and saved in the chosen format; an animation stays one where the
// format holds it (GIF, PNG). Pictures keep their colour profile where the format stores one and
// are converted to sRGB where it doesn't; clear parts get white in a JPEG. The preview shows the
// photo as the chosen format saves it, so JPEG quality and a GIF's 256 colours can be judged, with
// the size the file will about take.

import 'package:dovo_data/domain.dart' show formatDataSize;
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

/// Convert photo, for the catalog.
const convertPhotoTool = QuickToolDefinition(
  id: QuickToolId.convert,
  title: 'Convert photo',
  description: 'JPEG, PNG, HEIC and more',
  icon: DovoIcons.convert,
  keywords: ['format', 'jpeg', 'jpg', 'png', 'heic', 'gif', 'tiff', 'bmp', 'change type', 'save as', 'export'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<QuickNoSettings>(tool: tool, spec: const ConvertPhotoSpec(), inputs: inputs);

/// Keys of Convert's own parts (tests).
abstract final class ConvertPhotoKeys {
  /// The line about the photo on screen ("HEIC · 4032 × 3024 · 2.4 MB").
  static const source = ValueKey('convert-photo-source');
}

/// Convert photo's logic.
final class ConvertPhotoSpec extends QuickToolSpec<QuickNoSettings> {
  /// The spec.
  const ConvertPhotoSpec();

  @override
  QuickNoSettings initialSettings(QuickToolContext context) => const QuickNoSettings();

  /// A HEIC (or anything else) becomes a JPEG, which everything opens; a JPEG becomes a PNG.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => QuickOutputSettings(
        format: QuickOutputFormat.ofSource(context.info?.format ?? '') == QuickOutputFormat.jpeg ? QuickOutputFormat.png : QuickOutputFormat.jpeg,
      );

  @override
  String actionLabel(int photos) => photos == 1 ? 'Convert photo' : 'Convert ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Converting';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, QuickNoSettings settings, ValueChanged<QuickNoSettings> update) {
    final info = tool.info;
    if (info == null) return null;
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.sm),
      child: Text(
        '${convertSourceLabel(info.format)} · ${info.displayWidth} × ${info.displayHeight} · ${formatDataSize(info.bytes)}'
        '${info.animated ? ' · ${info.frames} frames' : ''}',
        key: ConvertPhotoKeys.source,
        style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, QuickNoSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: output.chainFor(info),
      saveAs: output.imageOutput(info, still: true),
      size: (info.displayWidth, info.displayHeight),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, QuickNoSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          QuickToolJob.single(
            i,
            name: convertOutputName(context.photos[i].name, output.format),
            chain: output.chainFor,
          ),
      ];
}

/// The new file's name without its extension: "beach" for beach.heic as JPEG, "beach converted"
/// when the format stays (beach.jpg saved as JPEG again, smaller or without its details).
String convertOutputName(String source, QuickOutputFormat format) {
  final dot = source.lastIndexOf('.');
  final same = dot > 0 && QuickOutputFormat.ofSource(_formatOfExtension(source.substring(dot + 1))) == format;
  final name = quickToolOutputName(source, suffix: same ? 'converted' : null, extension: format.extension);
  return name.substring(0, name.length - format.extension.length - 1);
}

String _formatOfExtension(String extension) => switch (extension.toLowerCase()) {
      'jpg' || 'jpeg' || 'jpe' || 'jfif' => 'jpeg',
      'tif' || 'tiff' => 'tiff',
      'heic' || 'heif' || 'hif' => 'heif',
      final other => other,
    };

/// The name people know a source format by ("heif" is HEIC).
String convertSourceLabel(String format) => switch (format) {
      'heif' => 'HEIC',
      'webp' => 'WebP',
      final other => other.toUpperCase(),
    };
