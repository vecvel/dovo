import 'dart:math' as math;

import 'package:dovo_data/data.dart';
import 'package:dovo_data/domain.dart' show formatDataSize, trimmedDecimals, unitSpace;

import '../../library/library_format.dart';

/// `1,523,456,789`.
String formatThousands(int value) {
  final digits = value.abs().toString();
  final buffer = StringBuffer(value < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}

/// `5 Mbps`, `12.5 Mbps`.
String formatMbps(double megabitsPerSecond) =>
    '${trimmedDecimals(megabitsPerSecond, megabitsPerSecond >= 100 ? 0 : 1)}${unitSpace}Mbps';

/// `8.2 Mbps`, `128 kbps`.
String formatBitRate(num bitsPerSecond) {
  if (bitsPerSecond >= 1e6) return formatMbps(bitsPerSecond / 1e6);
  if (bitsPerSecond >= 1e3) return '${(bitsPerSecond / 1e3).round()}${unitSpace}kbps';
  return '${bitsPerSecond.round()}${unitSpace}bps';
}

/// `23.976 fps`, `29.97 fps`, `30 fps`.
String formatFrameRate(double fps) => '${trimmedDecimals(fps, 3)}${unitSpace}fps';

/// `48 kHz`, `44.1 kHz`.
String formatSampleRate(int hertz) => '${trimmedDecimals(hertz / 1000, 2)}${unitSpace}kHz';

/// `5.1`, `6.1` or `7.1` for surround layouts; null otherwise.
String? surroundName(int channels) => const {6: '5.1', 7: '6.1', 8: '7.1'}[channels];

/// `Mono`, `Stereo`, `5.1 (6 channels)`.
String formatChannels(int channels) {
  if (channels == 1) return 'Mono';
  if (channels == 2) return 'Stereo';
  final surround = surroundName(channels);
  return surround == null ? '$channels channels' : '$surround ($channels channels)';
}

/// `4 h 26 min`, `45 min`, `2 h`; `Under a minute` for anything shorter.
String formatWatchTime(Duration d) {
  if (d < const Duration(minutes: 1)) return d > Duration.zero ? 'Under a minute' : '0${unitSpace}min';
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  if (h == 0) return '$m${unitSpace}min';
  return m == 0 ? '$h${unitSpace}h' : '$h${unitSpace}h $m${unitSpace}min';
}

/// `4K`, `1080p`, `720p`…, named from the longer side so portrait and widescreen videos match
/// their landscape equivalents; null below 360p.
String? resolutionName(int width, int height) {
  final long = math.max(width, height);
  final short = math.min(width, height);
  return switch ((long, short)) {
    (>= 7600, _) => '8K',
    (>= 3800, _) || (_, >= 2100) => '4K',
    (>= 2500, _) || (_, >= 1400) => '1440p',
    (>= 1900, _) || (_, >= 1060) => '1080p',
    (>= 1260, _) || (_, >= 700) => '720p',
    (>= 840, _) || (_, >= 470) => '480p',
    (_, >= 350) => '360p',
    _ => null,
  };
}

/// `1920 × 1080 (1080p)`.
String formatResolution(int width, int height) {
  final name = resolutionName(width, height);
  return name == null ? '$width × $height' : '$width × $height ($name)';
}

String formatContainer(MediaContainer container) {
  if (container == MediaContainer.unknown) return container.label;
  if (container.label.toUpperCase() == container.shortName) return container.label;
  return '${container.label} (${container.shortName})';
}

const _languageNames = {
  'en': 'English', 'eng': 'English',
  'es': 'Spanish', 'spa': 'Spanish',
  'fr': 'French', 'fre': 'French', 'fra': 'French',
  'de': 'German', 'ger': 'German', 'deu': 'German',
  'it': 'Italian', 'ita': 'Italian',
  'pt': 'Portuguese', 'por': 'Portuguese',
  'nl': 'Dutch', 'dut': 'Dutch', 'nld': 'Dutch',
  'sv': 'Swedish', 'swe': 'Swedish',
  'no': 'Norwegian', 'nb': 'Norwegian', 'nor': 'Norwegian', 'nob': 'Norwegian',
  'da': 'Danish', 'dan': 'Danish',
  'fi': 'Finnish', 'fin': 'Finnish',
  'pl': 'Polish', 'pol': 'Polish',
  'cs': 'Czech', 'cze': 'Czech', 'ces': 'Czech',
  'hu': 'Hungarian', 'hun': 'Hungarian',
  'ro': 'Romanian', 'rum': 'Romanian', 'ron': 'Romanian',
  'el': 'Greek', 'gre': 'Greek', 'ell': 'Greek',
  'tr': 'Turkish', 'tur': 'Turkish',
  'ru': 'Russian', 'rus': 'Russian',
  'uk': 'Ukrainian', 'ukr': 'Ukrainian',
  'ar': 'Arabic', 'ara': 'Arabic',
  'he': 'Hebrew', 'heb': 'Hebrew',
  'fa': 'Persian', 'per': 'Persian', 'fas': 'Persian',
  'hi': 'Hindi', 'hin': 'Hindi',
  'bn': 'Bengali', 'ben': 'Bengali',
  'ur': 'Urdu', 'urd': 'Urdu',
  'ta': 'Tamil', 'tam': 'Tamil',
  'te': 'Telugu', 'tel': 'Telugu',
  'ml': 'Malayalam', 'mal': 'Malayalam',
  'th': 'Thai', 'tha': 'Thai',
  'vi': 'Vietnamese', 'vie': 'Vietnamese',
  'id': 'Indonesian', 'ind': 'Indonesian',
  'ms': 'Malay', 'may': 'Malay', 'msa': 'Malay',
  'fil': 'Filipino', 'tl': 'Tagalog', 'tgl': 'Tagalog',
  'zh': 'Chinese', 'chi': 'Chinese', 'zho': 'Chinese',
  'ja': 'Japanese', 'jpn': 'Japanese',
  'ko': 'Korean', 'kor': 'Korean',
};

/// Whether language codes [a] and [b] name the same language, whatever their form (`en`, `eng`,
/// `en-US`; `de`, `ger`, `deu`).
bool sameLanguage(String a, String b) {
  String key(String code) {
    final primary = code.split(RegExp('[-_]')).first.toLowerCase();
    return _languageNames[primary] ?? primary;
  }

  return key(a) == key(b);
}

/// `Japanese`, `Portuguese (pt-BR)`; unknown codes are shown as written.
String formatLanguage(String code) {
  final parts = code.split(RegExp('[-_]'));
  final name = _languageNames[parts.first.toLowerCase()];
  if (name == null) return code;
  return parts.length > 1 ? '$name ($code)' : name;
}

/// `90°` clockwise.
String formatRotation(int degrees) => '$degrees°';

/// `H.264 (AVC) · 1920 × 1080 (1080p) · 23.976 fps` for one-line summaries.
String describeTrack(MediaTrackInfo track) {
  final parts = <String>[
    track.codec,
    if (track.profile != null) track.profile!,
    if (track.width != null && track.height != null) formatResolution(track.width!, track.height!),
    if (track.frameRate != null) formatFrameRate(track.frameRate!),
    if (track.bitDepth != null) '${track.bitDepth}-bit',
    if (track.hdr != null) track.hdr!,
    if (track.rotation != 0) 'rotated ${formatRotation(track.rotation)}',
    if (track.channels != null) formatChannels(track.channels!),
    if (track.sampleRate != null) formatSampleRate(track.sampleRate!),
    if (track.bitrate != null) formatBitRate(track.bitrate!),
    if (track.language != null) formatLanguage(track.language!),
    if (track.name != null) '"${track.name}"',
    if (track.isDefault && track.kind == MediaTrackKind.subtitle) 'default',
    if (track.isForced) 'forced',
    if (track.encrypted) 'encrypted',
  ];
  return parts.join(' · ');
}

/// What "fast start" means for this file, or null when it doesn't apply.
String? formatFastStart(MediaFileInfo info) {
  final fastStart = info.fastStart;
  if (fastStart == null) return null;
  if (info.fragmented) return 'Fragmented, ready for streaming';
  return fastStart ? 'Optimized (fast start)' : 'Not optimized: the index is at the end';
}

/// A plain-text report of [info] for the clipboard. The location is left out unless
/// [includeLocation] is set: it stays on the device by default.
String mediaInfoSummary(MediaFileInfo info, {bool includeLocation = false}) {
  final lines = <String>[
    'File: ${info.fileName}',
    'Size: ${formatDataSize(info.sizeBytes)} (${formatThousands(info.sizeBytes)} bytes)',
    'Format: ${formatContainer(info.container)}',
    if (info.duration != null) 'Duration: ${formatClock(info.duration!)}',
    if (info.createdAt != null) 'Recorded: ${formatDateTime(info.createdAt!)}',
    if (includeLocation && info.location != null) ...locationSummaryLines(info.location!),
    if (info.overallBitrate != null) 'Overall bitrate: ${formatBitRate(info.overallBitrate!)}',
    if (info.title != null) 'Title: ${info.title}',
    if (info.encoder != null) 'Written by: ${info.encoder}',
    if (formatFastStart(info) case final streaming?) 'Streaming: $streaming',
  ];
  void addTracks(String label, List<MediaTrackInfo> tracks) {
    for (var i = 0; i < tracks.length; i++) {
      lines.add('$label${tracks.length > 1 ? ' ${i + 1}' : ''}: ${describeTrack(tracks[i])}');
    }
  }

  addTracks('Video', info.videoTracks);
  addTracks('Audio', info.audioTracks);
  addTracks('Subtitles', info.subtitleTracks);
  for (final warning in info.warnings) {
    lines.add('Note: $warning');
  }
  return lines.join('\n').replaceAll(unitSpace, ' ');
}

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// `3 Oct 2026, 09:41` in local time.
String formatDateTime(DateTime time) {
  final t = time.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.day} ${_months[t.month - 1]} ${t.year}, ${two(t.hour)}:${two(t.minute)}';
}

/// The last segment of a path, with either separator.
String fileNameOf(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

// Photos and documents

/// `12.2 MP`.
String formatMegapixels(double megapixels) =>
    '${trimmedDecimals(megapixels, megapixels >= 10 ? 1 : 2)}${unitSpace}MP';

/// `4032 × 3024 (12.2 MP)`.
String formatPhotoDimensions(int width, int height) => '$width × $height (${formatMegapixels(width * height / 1e6)})';

/// `ƒ/1.8`.
String formatAperture(double fNumber) => 'ƒ/${trimmedDecimals(fNumber, 1)}';

/// `1/120 s`, `0.5 s`, `2 s`.
String formatShutter(double seconds) {
  if (seconds <= 0) return '0${unitSpace}s';
  if (seconds < 0.4) return '1/${(1 / seconds).round()}${unitSpace}s';
  return '${trimmedDecimals(seconds, 1)}${unitSpace}s';
}

/// `6.9 mm (24 mm in 35 mm terms)`.
String formatFocalLength(double? mm, int? equivalent35) {
  final own = mm == null ? null : '${trimmedDecimals(mm, 1)}${unitSpace}mm';
  final eq = equivalent35 == null || equivalent35 <= 0 ? null : '$equivalent35${unitSpace}mm in 35${unitSpace}mm terms';
  if (own == null) return eq ?? '';
  return eq == null ? own : '$own ($eq)';
}

/// `+0.7 EV`, `0 EV`, `−1 EV`.
String formatExposureBias(double ev) {
  final rounded = (ev * 10).round() / 10;
  if (rounded == 0) return '0${unitSpace}EV';
  return '${rounded > 0 ? '+' : '−'}${trimmedDecimals(rounded.abs(), 1)}${unitSpace}EV';
}

/// The EXIF Flash value in words: `Fired`, `Did not fire (auto)`, `No flash`.
String formatFlash(int value) {
  if (value & 0x20 != 0) return 'No flash';
  final fired = value & 0x1 != 0;
  final mode = (value >> 3) & 0x3;
  final text = fired ? 'Fired' : 'Did not fire';
  return switch (mode) { 3 => '$text (auto)', 2 => '$text (off)', 1 => '$text (on)', _ => text };
}

/// `Auto` or `Manual`.
String formatWhiteBalance(int value) => value == 1 ? 'Manual' : 'Auto';

/// The EXIF orientation in words.
String formatOrientation(int value) => switch (value) {
      2 => 'Mirrored',
      3 => 'Rotated 180°',
      4 => 'Mirrored upside down',
      5 => 'Mirrored, rotated 90° anticlockwise',
      6 => 'Rotated 90° clockwise',
      7 => 'Mirrored, rotated 90° clockwise',
      8 => 'Rotated 90° anticlockwise',
      _ => 'Upright',
    };

/// `3 Oct 2026, 09:41 (UTC+01:00)`: the camera's wall clock and, when known, its time zone.
String formatTaken(DateTime takenAt, String? offset) {
  final t = takenAt.isUtc ? takenAt.toLocal() : takenAt;
  final base = formatDateTime(t);
  return offset == null ? base : '$base (UTC$offset)';
}

/// `37.33490° N, 122.00900° W`.
String formatCoordinates(MediaLocation location) {
  String part(double value, String positive, String negative) =>
      '${value.abs().toStringAsFixed(5)}°$unitSpace${value >= 0 ? positive : negative}';
  return '${part(location.latitude, 'N', 'S')}, ${part(location.longitude, 'E', 'W')}';
}

/// `12 m above sea level`, `3 m below sea level`.
String formatAltitude(double metres) =>
    '${metres.abs().round()}${unitSpace}m ${metres < 0 ? 'below' : 'above'} sea level';

/// The location lines of a copied summary.
List<String> locationSummaryLines(MediaLocation location) => [
      'Location: ${formatCoordinates(location)}',
      if (location.altitude != null) 'Altitude: ${formatAltitude(location.altitude!)}',
    ];

/// `A4 (210 × 297 mm)`, `US Letter (8.5 × 11 in)`, `600 × 400 pt (212 × 141 mm)` from a page size
/// in points.
String formatPageSize(double width, double height) {
  final wMm = width / 72 * 25.4;
  final hMm = height / 72 * 25.4;
  bool near(double a, double b) => (a - b).abs() <= 2;
  bool matches(double w, double h) => (near(wMm, w) && near(hMm, h)) || (near(wMm, h) && near(hMm, w));
  final landscape = width > height ? ', landscape' : '';
  String mm() => '${wMm.round()} × ${hMm.round()}${unitSpace}mm';
  for (final (name, w, h) in const [('A3', 297.0, 420.0), ('A4', 210.0, 297.0), ('A5', 148.0, 210.0), ('B5', 176.0, 250.0)]) {
    if (matches(w, h)) return '$name (${mm()}$landscape)';
  }
  String inches() => '${trimmedDecimals(width / 72, 2)} × ${trimmedDecimals(height / 72, 2)}${unitSpace}in';
  if (matches(215.9, 279.4)) return 'US Letter (${inches()}$landscape)';
  if (matches(215.9, 355.6)) return 'US Legal (${inches()}$landscape)';
  return '${width.round()} × ${height.round()}${unitSpace}pt (${mm()})';
}

/// `Yes` or `No`.
String formatYesNo(bool value) => value ? 'Yes' : 'No';

/// `Apple ProRAW (DNG) · 4032 × 3024 (12.2 MP) · Display P3 · 10-bit` for one-line summaries.
String describePhoto(PhotoFileInfo info) => [
      info.format,
      if (info.width != null && info.height != null) formatPhotoDimensions(info.width!, info.height!),
      if (info.colorProfile != null) info.colorProfile!,
      if (info.bitDepth != null) '${info.bitDepth}-bit',
      if (info.hdr != null) info.hdr!,
      if (info.gainMap != null) 'HDR gain map',
    ].join(' · ');

/// The camera's make and model without repeating the make (`Apple iPhone 17 Pro`).
String? cameraName(String? make, String? model) {
  if (model == null) return make;
  if (make == null || model.toLowerCase().startsWith(make.toLowerCase())) return model;
  return '$make $model';
}

/// A plain-text report of a photo for the clipboard; the location only with [includeLocation].
String photoInfoSummary(PhotoFileInfo info, {bool includeLocation = false}) {
  final camera = cameraName(info.cameraMake, info.cameraModel);
  final lines = <String>[
    'File: ${info.fileName}',
    'Size: ${formatDataSize(info.sizeBytes)} (${formatThousands(info.sizeBytes)} bytes)',
    'Image: ${describePhoto(info)}',
    if (info.livePhoto == true) 'Live Photo: Yes',
    if (info.takenAt != null) 'Taken: ${formatTaken(info.takenAt!, info.takenOffset)}',
    if (camera != null) 'Camera: $camera',
    if (info.lens != null) 'Lens: ${info.lens}',
    if (info.focalLength != null || info.focalLength35 != null)
      'Focal length: ${formatFocalLength(info.focalLength, info.focalLength35)}',
    if (info.aperture != null) 'Aperture: ${formatAperture(info.aperture!)}',
    if (info.exposureSeconds != null) 'Shutter speed: ${formatShutter(info.exposureSeconds!)}',
    if (info.iso != null) 'ISO: ${info.iso}',
    if (info.exposureBias != null) 'Exposure: ${formatExposureBias(info.exposureBias!)}',
    if (info.flash != null) 'Flash: ${formatFlash(info.flash!)}',
    if (info.whiteBalance != null) 'White balance: ${formatWhiteBalance(info.whiteBalance!)}',
    if (includeLocation && info.location != null) ...locationSummaryLines(info.location!),
    for (final warning in info.warnings) 'Note: $warning',
  ];
  return lines.join('\n').replaceAll(unitSpace, ' ');
}

/// A plain-text report of a document for the clipboard.
String documentInfoSummary(DocumentFileInfo info) {
  final lines = <String>[
    'File: ${info.fileName}',
    'Size: ${formatDataSize(info.sizeBytes)} (${formatThousands(info.sizeBytes)} bytes)',
    'Type: ${info.typeLabel}',
    if (info.pdfVersion != null) 'PDF version: ${info.pdfVersion}',
    if (info.pageCount != null) 'Pages: ${formatThousands(info.pageCount!)}',
    if (info.pageWidth != null && info.pageHeight != null) 'Page size: ${formatPageSize(info.pageWidth!, info.pageHeight!)}',
    if (info.slideCount != null) 'Slides: ${formatThousands(info.slideCount!)}',
    if (info.sheetCount != null) 'Sheets: ${formatThousands(info.sheetCount!)}',
    if (info.wordCount != null) 'Words: ${formatThousands(info.wordCount!)}',
    if (info.title != null) 'Title: ${info.title}',
    if (info.author != null) 'Author: ${info.author}',
    if (info.subject != null) 'Subject: ${info.subject}',
    if (info.keywords != null) 'Keywords: ${info.keywords}',
    if (info.creator != null) 'Created with: ${info.creator}',
    if (info.producer != null) 'Producer: ${info.producer}',
    if (info.createdAt != null) 'Created: ${formatDateTime(info.createdAt!)}',
    if (info.modifiedAt != null) 'Last saved: ${formatDateTime(info.modifiedAt!)}',
    if (info.locked == true) 'Security: Locked with a password' else if (info.encrypted == true) 'Security: Encrypted',
    for (final warning in info.warnings) 'Note: $warning',
  ];
  return lines.join('\n').replaceAll(unitSpace, ' ');
}
