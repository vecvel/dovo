// OWNER: MI-01
//
// Media info's native readers (More › Tools › Media info): photo details through ImageIO
// (`CGImageSourceCopyPropertiesAtIndex`: format, size, colour, HDR and gain map, depth, Live
// Photo, camera EXIF, capture date, GPS) and PDF details through PDFKit (version, pages, first
// page size, metadata, encryption and permissions, sampled text layer, outline, form fields,
// annotations). A plain method channel beside the frozen Pigeon surface; iOS and macOS only, every
// other platform answers null so the caller falls back to what Dart can read. Files are opened
// read-only (rule 27) and nothing is logged (rule 30). The location stays on the device: it is
// returned to the app and never sent anywhere.

import 'package:flutter/services.dart';

/// The native photo and PDF readers of Media info.
final class NativeMediaInfo {
  /// The readers on [channel] (tests pass a mock one).
  const NativeMediaInfo({MethodChannel channel = const MethodChannel(channelName)}) : _channel = channel;

  /// The channel the Apple plugin answers on.
  static const String channelName = 'danaview_library_native/media_info';

  final MethodChannel _channel;

  /// ImageIO's details of the image at [path]; null when the platform has no reader or the file
  /// isn't an image ImageIO can open.
  Future<Map<Object?, Object?>?> readImage(String path) => _call('readImage', path);

  /// PDFKit's details of the PDF at [path]; null when the platform has no reader or the file isn't
  /// a PDF it can open.
  Future<Map<Object?, Object?>?> readPdf(String path) => _call('readPdf', path);

  Future<Map<Object?, Object?>?> _call(String method, String path) async {
    try {
      return await _channel.invokeMapMethod<Object?, Object?>(method, {'path': path});
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
