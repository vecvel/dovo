// How a photo tool saves its pictures: the file formats the engine writes on this device, the
// quality, what of the details (EXIF, location) is kept, and the names of the new files. Pure Dart:
// tools turn these settings into the engine's ImageOutput with [QuickOutputSettings.imageOutput].
//
// Names follow the app's rule for new files made from a photo ("beach rotated.jpg"): the original
// name, an optional word for what the tool did, and the new format's extension; a clash inside one
// run gets the library's " (2)". Originals are never written.

import 'package:dovo_library/core.dart' show uniqueName;
import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

/// A format a photo tool saves in. WebP joins the list when the engine writes it (image engine
/// part 2).
enum QuickOutputFormat {
  /// JPEG: photos, the smallest lossy files everything opens.
  jpeg('JPEG', 'jpg', 'image/jpeg', ImageFileFormat.jpeg),

  /// PNG: lossless, keeps transparency.
  png('PNG', 'png', 'image/png', ImageFileFormat.png),

  /// HEIC: the camera's format, about half a JPEG's size (where the system writes it).
  heic('HEIC', 'heic', 'image/heic', ImageFileFormat.heic),

  /// GIF: 256 colours, keeps animation.
  gif('GIF', 'gif', 'image/gif', ImageFileFormat.gif),

  /// TIFF: lossless, for print and archives.
  tiff('TIFF', 'tiff', 'image/tiff', ImageFileFormat.tiff),

  /// BMP: uncompressed, for old software.
  bmp('BMP', 'bmp', 'image/bmp', ImageFileFormat.bmp);

  const QuickOutputFormat(this.label, this.extension, this.mime, this.engine);

  /// The name people see.
  final String label;

  /// The file extension, without the dot.
  final String extension;

  /// The MIME type.
  final String mime;

  /// The engine's format.
  final ImageFileFormat engine;

  /// Whether a quality setting applies.
  bool get lossy => this == jpeg || this == heic;

  /// Whether it can hold an animation.
  bool get animates => this == gif || this == png;

  /// Whether it stores a colour profile (otherwise pictures are converted to sRGB first).
  bool get keepsProfile => this != gif && this != bmp;

  /// Whether it keeps transparency (a JPEG gets white behind it).
  bool get keepsAlpha => this != jpeg;

  /// The formats the engine saves on a device with [features], in chip order.
  static List<QuickOutputFormat> available(ImageFeatures features) => [
        for (final f in values)
          if (f != heic || features.writeHeic) f,
      ];

  /// The format a source file of the engine's [format] name already is ("heif" is HEIC), or null
  /// when the engine doesn't save it.
  static QuickOutputFormat? ofSource(String format) => switch (format) {
        'jpeg' => jpeg,
        'png' || 'apng' => png,
        'heif' || 'heic' => heic,
        'gif' => gif,
        'tiff' => tiff,
        'bmp' => bmp,
        _ => null,
      };
}

/// What of a photo's details (EXIF, XMP) a saved file keeps.
enum QuickDetails {
  /// Everything: camera, date, place.
  all('All'),

  /// Everything but where it was taken.
  noLocation('No location'),

  /// None (the colour profile and the orientation stay, as the picture needs them).
  none('None');

  const QuickDetails(this.label);

  /// The chip label.
  final String label;

  /// The engine's setting.
  ImageMetadataKeep get engine => switch (this) {
        QuickDetails.all => ImageMetadataKeep.all,
        QuickDetails.noLocation => ImageMetadataKeep.noLocation,
        QuickDetails.none => ImageMetadataKeep.colourOnly,
      };
}

/// How a tool's results are saved: format, quality and details.
@immutable
final class QuickOutputSettings {
  /// The settings; [quality] 1 (smallest) to 100 (best) applies to JPEG and HEIC.
  const QuickOutputSettings({
    this.format = QuickOutputFormat.jpeg,
    this.quality = 90,
    this.details = QuickDetails.noLocation,
    this.keepFormat = false,
    this.writable = _everyFormat,
  }) : assert(quality >= 1 && quality <= 100);

  /// Each photo saved in its own format, where the engine on a device with [features] writes it,
  /// otherwise in [fallback] (a mixed batch keeps its JPEGs, PNGs and HEICs as they are).
  QuickOutputSettings.ownFormat(ImageFeatures features, {QuickOutputFormat fallback = QuickOutputFormat.jpeg, QuickDetails details = QuickDetails.noLocation})
      : this(format: fallback, details: details, keepFormat: true, writable: QuickOutputFormat.available(features).toSet());

  /// The file format, or with [keepFormat] the one for photos whose own format isn't [writable].
  final QuickOutputFormat format;

  /// Each photo keeps its own format ([formatFor]).
  final bool keepFormat;

  /// The formats a photo may keep (those the device writes).
  final Set<QuickOutputFormat> writable;

  /// 1 to 100, for lossy formats.
  final int quality;

  /// What of the details is kept.
  final QuickDetails details;

  /// A copy with the fields given.
  QuickOutputSettings copyWith({QuickOutputFormat? format, int? quality, QuickDetails? details, bool? keepFormat}) => QuickOutputSettings(
        format: format ?? this.format,
        quality: quality ?? this.quality,
        details: details ?? this.details,
        keepFormat: keepFormat ?? this.keepFormat,
        writable: writable,
      );

  /// The format a picture described by [info] is saved in: [format], or its own with [keepFormat].
  QuickOutputFormat formatFor(ImageFileInfo info) {
    final own = keepFormat ? QuickOutputFormat.ofSource(info.format) : null;
    return own != null && writable.contains(own) ? own : format;
  }

  /// Whether saving a picture described by [info] unchanged would only copy it: it keeps its own
  /// format (an animation stays one) and loses none of the details it has. A tool skips such a
  /// photo rather than save a copy that differs in nothing.
  bool keepsAsIs(ImageFileInfo info) {
    final format = formatFor(info);
    if (format != QuickOutputFormat.ofSource(info.format) || (info.animated && !format.animates)) return false;
    return switch (details) {
      QuickDetails.all => true,
      QuickDetails.noLocation => !info.hasLocation,
      QuickDetails.none => !info.hasExif && !info.hasXmp,
    };
  }

  /// The engine's output for a picture described by [info]: an animation stays one where the
  /// format holds it, unless [still].
  ImageOutput imageOutput(ImageFileInfo info, {bool still = false}) {
    final format = formatFor(info);
    return ImageOutput(
        format.engine,
        quality: quality,
        keep: details.engine,
        frames: !still && info.animated && format.animates ? ImageFrames.animation : ImageFrames.still,
        // Full colour detail once the quality asks for it: small text and red edges stay crisp.
        subsampling: quality >= 95 ? ImageSubsampling.s444 : ImageSubsampling.s420,
      );
  }

  /// The steps a picture described by [info] needs before it is saved in [format]: formats without
  /// a colour profile get sRGB, so their colours look as they did, and a JPEG (which has no
  /// transparency) gets white behind clear parts, which would otherwise turn black.
  List<ImageOp> formatOps(ImageFileInfo info) {
    final format = formatFor(info);
    return [
        if (!format.keepsProfile && info.hasProfile && !_isSrgb(info.profile)) const ImageConvert(ImageColourSpace.srgb),
        if (!format.keepsAlpha)
          ImageShape(
            ImagePath().rect(0, 0, _wholePicture, _wholePicture),
            ImageColour.white,
            paint: const ImagePaint(operator: ImageOperator.destinationOver),
          ),
      ];
  }

  /// The usual chain of a tool that makes one picture from one photo: upright, [ops], what the
  /// format needs, saved with these settings.
  ImageChain chainFor(ImageFileInfo info, {List<ImageOp> ops = const [], int input = 0}) => ImageChain.input(
        input: input,
        ops: [const ImageOrient.upright(), ...ops, ...formatOps(info)],
      ).savedAs(imageOutput(info));

  @override
  bool operator ==(Object other) =>
      other is QuickOutputSettings &&
      other.format == format &&
      other.quality == quality &&
      other.details == details &&
      other.keepFormat == keepFormat &&
      other.writable.length == writable.length &&
      other.writable.containsAll(writable);

  @override
  int get hashCode => Object.hash(format, quality, details, keepFormat, writable.length);
}

const Set<QuickOutputFormat> _everyFormat = {
  QuickOutputFormat.jpeg,
  QuickOutputFormat.png,
  QuickOutputFormat.heic,
  QuickOutputFormat.gif,
  QuickOutputFormat.tiff,
  QuickOutputFormat.bmp,
};

/// A rectangle covering any picture (at most 65 535 pixels a side).
const double _wholePicture = 65536;

bool _isSrgb(String? profile) => profile != null && profile.toLowerCase().contains('srgb');

/// The name of a new file made from [source] ("beach.heic"): "beach.jpg", or "beach resized.jpg"
/// with [suffix]; [extension] without the dot.
String quickToolOutputName(String source, {String? suffix, required String extension}) {
  var base = source.trim();
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  if (base.isEmpty) base = 'Photo';
  final word = suffix?.trim() ?? '';
  return word.isEmpty ? '$base.$extension' : '$base $word.$extension';
}

/// [names] made unique against each other, case-insensitively ("beach.jpg", "beach (2).jpg").
List<String> quickToolUniqueNames(List<String> names) {
  final taken = <String>{};
  return [
    for (final n in names)
      () {
        final unique = uniqueName(n, taken);
        taken.add(unique.toLowerCase());
        return unique;
      }(),
  ];
}
