import 'package:flutter/foundation.dart';

import 'media_location.dart';

/// What Media info could read from a photo. Fields the file doesn't state are null.
///
/// On iPhone, iPad and Mac the details come from ImageIO ([PhotoFileInfo.fromNative]); elsewhere
/// only the basic EXIF fields are filled in.
@immutable
class PhotoFileInfo {
  const PhotoFileInfo({
    required this.path,
    required this.fileName,
    required this.sizeBytes,
    required this.format,
    this.modified,
    this.uti,
    this.width,
    this.height,
    this.frameCount = 1,
    this.colorModel,
    this.colorProfile,
    this.bitDepth,
    this.hasAlpha = false,
    this.hdr,
    this.gainMap,
    this.depthMap = false,
    this.livePhoto,
    this.cameraMake,
    this.cameraModel,
    this.lens,
    this.software,
    this.focalLength,
    this.focalLength35,
    this.aperture,
    this.exposureSeconds,
    this.iso,
    this.flash,
    this.exposureBias,
    this.whiteBalance,
    this.takenAt,
    this.takenOffset,
    this.orientation,
    this.location,
    this.warnings = const [],
  });

  final String path;
  final String fileName;
  final int sizeBytes;
  final DateTime? modified;

  /// A short format name: `HEIC`, `JPEG`, `PNG`, `Apple ProRAW (DNG)`, `RAW (CR3)`.
  final String format;

  /// The Apple uniform type identifier ImageIO reported.
  final String? uti;

  /// Pixel size as stored, before [orientation].
  final int? width;
  final int? height;

  /// Images in the file (GIF frames, a burst, an HEIC sequence); 1 for a single photo.
  final int frameCount;

  /// `RGB`, `Gray`, `CMYK` or `Lab`.
  final String? colorModel;

  /// The embedded colour profile's name, e.g. `Display P3`.
  final String? colorProfile;

  /// Bits per colour channel.
  final int? bitDepth;
  final bool hasAlpha;

  /// `HDR (PQ)` or `HDR (HLG)` when the image itself is HDR; null otherwise (see [gainMap]).
  final String? hdr;

  /// `Apple` or `ISO 21496-1` when an HDR gain map is embedded; null when there is none.
  final String? gainMap;

  /// A depth or portrait-matte map is embedded (Portrait mode).
  final bool depthMap;

  /// True when this is the photo of a Live Photo, false when it's an iPhone photo without one;
  /// null when the file can't say (other cameras, edited copies).
  final bool? livePhoto;

  final String? cameraMake;
  final String? cameraModel;
  final String? lens;

  /// The app or firmware that wrote the file.
  final String? software;

  /// Millimetres.
  final double? focalLength;

  /// The 35 mm equivalent focal length in millimetres.
  final int? focalLength35;

  /// The f-number.
  final double? aperture;
  final double? exposureSeconds;
  final int? iso;

  /// The EXIF Flash value (bit 0: it fired).
  final int? flash;

  /// Exposure compensation in EV.
  final double? exposureBias;

  /// The EXIF WhiteBalance value: 0 auto, 1 manual.
  final int? whiteBalance;

  /// When it was taken, as the camera's wall clock showed it (not converted to this device's time
  /// zone); [takenOffset] says which zone that was, when the file records it.
  final DateTime? takenAt;

  /// `+01:00`.
  final String? takenOffset;

  /// The EXIF orientation, 1 (upright) to 8.
  final int? orientation;

  /// Where it was taken; stays on the device.
  final MediaLocation? location;

  /// User-facing notes about anything that couldn't be read.
  final List<String> warnings;

  /// Megapixels, from [width] × [height].
  double? get megapixels => width == null || height == null ? null : width! * height! / 1e6;

  /// A copy with the facts of [other] filled in where this has none (used to complete ImageIO
  /// details with the Dart EXIF reader's, or the other way round).
  PhotoFileInfo filledFrom({
    String? cameraMake,
    String? cameraModel,
    String? lens,
    double? focalLength,
    double? aperture,
    double? exposureSeconds,
    int? iso,
    DateTime? takenAt,
    int? width,
    int? height,
  }) =>
      PhotoFileInfo(
        path: path,
        fileName: fileName,
        sizeBytes: sizeBytes,
        format: format,
        modified: modified,
        uti: uti,
        width: this.width ?? width,
        height: this.height ?? height,
        frameCount: frameCount,
        colorModel: colorModel,
        colorProfile: colorProfile,
        bitDepth: bitDepth,
        hasAlpha: hasAlpha,
        hdr: hdr,
        gainMap: gainMap,
        depthMap: depthMap,
        livePhoto: livePhoto,
        cameraMake: this.cameraMake ?? cameraMake,
        cameraModel: this.cameraModel ?? cameraModel,
        lens: this.lens ?? lens,
        software: software,
        focalLength: this.focalLength ?? focalLength,
        focalLength35: focalLength35,
        aperture: this.aperture ?? aperture,
        exposureSeconds: this.exposureSeconds ?? exposureSeconds,
        iso: this.iso ?? iso,
        flash: flash,
        exposureBias: exposureBias,
        whiteBalance: whiteBalance,
        takenAt: this.takenAt ?? takenAt,
        takenOffset: takenOffset,
        orientation: orientation,
        location: location,
        warnings: warnings,
      );

  /// The details the native ImageIO reader returned for the file at [path].
  factory PhotoFileInfo.fromNative(
    Map<Object?, Object?> map, {
    required String path,
    required String fileName,
    required int sizeBytes,
    DateTime? modified,
  }) {
    String? text(String key) {
      final value = map[key];
      if (value is! String) return null;
      final trimmed = value.replaceAll('\u0000', '').trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    double? number(String key) {
      final value = map[key];
      if (value is num && value.isFinite) return value.toDouble();
      return null;
    }

    int? whole(String key) => number(key)?.round();
    bool flag(String key) => map[key] == true;

    final uti = text('uti');
    final make = text('make');
    final taken = text('dateTimeOriginal');
    final lat = number('latitude');
    final lon = number('longitude');
    final altitude = number('altitude');
    final hdrTransfer = text('hdrTransfer');
    return PhotoFileInfo(
      path: path,
      fileName: fileName,
      sizeBytes: sizeBytes,
      modified: modified,
      uti: uti,
      format: photoFormatName(uti: uti, fileName: fileName, make: make),
      width: whole('width'),
      height: whole('height'),
      frameCount: whole('frameCount') ?? 1,
      colorModel: text('colorModel'),
      colorProfile: text('profileName'),
      bitDepth: whole('depth'),
      hasAlpha: flag('hasAlpha'),
      hdr: hdrTransfer == null ? null : 'HDR ($hdrTransfer)',
      gainMap: text('gainMap'),
      depthMap: flag('depthMap'),
      livePhoto: map['livePhoto'] is bool ? map['livePhoto'] as bool : null,
      cameraMake: make,
      cameraModel: text('model'),
      lens: text('lensModel') ?? text('lensMake'),
      software: text('software'),
      focalLength: number('focalLength'),
      focalLength35: whole('focalLength35'),
      aperture: number('fNumber'),
      exposureSeconds: number('exposureTime'),
      iso: whole('iso'),
      flash: whole('flash'),
      exposureBias: number('exposureBias'),
      whiteBalance: whole('whiteBalance'),
      takenAt: taken == null ? null : parseExifDate(taken),
      takenOffset: text('offsetTimeOriginal'),
      orientation: whole('orientation'),
      location: MediaLocation.of(lat, lon, altitude: altitude),
    );
  }

  /// `HEIC`, `JPEG`, `Apple ProRAW (DNG)`… from the type ImageIO reported, else the extension.
  static String photoFormatName({String? uti, required String fileName, String? make}) {
    final apple = make?.toLowerCase() == 'apple';
    final named = switch (uti) {
      'public.heic' => 'HEIC',
      'public.heics' => 'HEIC sequence',
      'public.heif' => 'HEIF',
      'public.avif' || 'public.avci' => 'AVIF',
      'public.jpeg' => 'JPEG',
      'public.png' => 'PNG',
      'public.tiff' => 'TIFF',
      'com.compuserve.gif' => 'GIF',
      'org.webmproject.webp' => 'WebP',
      'com.microsoft.bmp' => 'BMP',
      'com.adobe.raw-image' => apple ? 'Apple ProRAW (DNG)' : 'DNG',
      _ => null,
    };
    if (named != null) return named;
    final dot = fileName.lastIndexOf('.');
    final ext = dot < 0 ? '' : fileName.substring(dot + 1).toLowerCase();
    return switch (ext) {
      'jpg' || 'jpeg' => 'JPEG',
      'tif' || 'tiff' => 'TIFF',
      'webp' => 'WebP',
      'dng' => apple ? 'Apple ProRAW (DNG)' : 'DNG',
      'cr2' || 'cr3' || 'nef' || 'arw' || 'raf' || 'orf' || 'rw2' => 'RAW (${ext.toUpperCase()})',
      '' => 'Image',
      _ => ext.toUpperCase(),
    };
  }

  /// An EXIF date (`2026:10:03 09:41:22`) as a wall-clock time; null when malformed.
  static DateTime? parseExifDate(String text) {
    final m = RegExp(r'^(\d{4})[:-](\d{2})[:-](\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?').firstMatch(text.trim());
    if (m == null) return null;
    final values = [for (var i = 1; i <= 6; i++) int.tryParse(m[i] ?? '0') ?? 0];
    if (values[0] < 1800 || values[1] < 1 || values[1] > 12 || values[2] < 1 || values[2] > 31) return null;
    return DateTime(values[0], values[1], values[2], values[3], values[4], values[5]);
  }
}
