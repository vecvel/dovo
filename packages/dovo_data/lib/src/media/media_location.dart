import 'package:flutter/foundation.dart';

/// Where a photo or a video was taken, as the file records it. It is shown on the device only.
@immutable
class MediaLocation {
  const MediaLocation({required this.latitude, required this.longitude, this.altitude});

  /// Degrees north (negative: south).
  final double latitude;

  /// Degrees east (negative: west).
  final double longitude;

  /// Metres above sea level (negative: below), when recorded.
  final double? altitude;

  /// A location from [latitude] and [longitude] when both are real coordinates; null otherwise.
  static MediaLocation? of(double? latitude, double? longitude, {double? altitude}) {
    if (latitude == null || longitude == null) return null;
    if (!latitude.isFinite || !longitude.isFinite) return null;
    if (latitude.abs() > 90 || longitude.abs() > 180) return null;
    // 0,0 is what some apps write for "no fix".
    if (latitude == 0 && longitude == 0) return null;
    return MediaLocation(
      latitude: latitude,
      longitude: longitude,
      altitude: altitude != null && altitude.isFinite ? altitude : null,
    );
  }

  /// An ISO 6709 point in decimal degrees, as QuickTime and MP4 files store it:
  /// `+37.3349-122.0090+010.000/`. Null when [text] isn't one.
  static MediaLocation? parseIso6709(String text) {
    final match = RegExp(r'^\s*([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)?').firstMatch(text);
    if (match == null) return null;
    return of(
      double.tryParse(match[1]!),
      double.tryParse(match[2]!),
      altitude: match[3] == null ? null : double.tryParse(match[3]!),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MediaLocation && other.latitude == latitude && other.longitude == longitude && other.altitude == altitude;

  @override
  int get hashCode => Object.hash(latitude, longitude, altitude);

  // Never prints the coordinates: they are personal data.
  @override
  String toString() => 'MediaLocation(…)';
}
