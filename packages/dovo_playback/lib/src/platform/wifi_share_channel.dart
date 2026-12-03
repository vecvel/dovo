// OWNER: SHR-03, SHR-04
//
// Share on Wi-Fi on the native side (docs/v1.2/BUILD_PLAN.md §1C): the `dovo_playback/share`
// methods and the `dovo_playback/share/events` stream (iOS). The app adapts it to the features'
// port in lib/wiring; on platforms without it every call throws MissingPluginException.

import 'package:flutter/services.dart';

/// The native share server and Nearby browser.
class AvWifiShareChannel {
  /// The channel (stateless: the native side holds the share).
  const AvWifiShareChannel();

  static const MethodChannel _methods = MethodChannel('dovo_playback/share');
  static const EventChannel _events = EventChannel('dovo_playback/share/events');

  /// Events: `nearby` {shares}, `joinRequest` {id, name}, `joinExpired` {id}, `viewers` {viewers},
  /// `viewerRequest` {action, position, viewer}.
  Stream<Map<String, Object?>> get events =>
      _events.receiveBroadcastStream().map((event) => Map<String, Object?>.from(event as Map));

  /// Starts sharing [items] ({path, name, kind: video | photo | document, durationMs}, in order)
  /// as [title]; returns {link, shareId}, or null without a local network.
  Future<Map<String, Object?>?> startShare({
    required List<Map<String, Object?>> items,
    required String title,
    required String hostName,
    bool viewerControl = false,
    bool watchTogether = false,
  }) =>
      _methods.invokeMapMethod<String, Object?>('startShare', {
        'items': items,
        'title': title,
        'hostName': hostName,
        'viewerControl': viewerControl,
        'watchTogether': watchTogether,
      });

  /// Stops the share: the server, its viewers and the Bonjour record go.
  Future<void> stopShare() => _methods.invokeMethod<void>('stopShare');

  /// The host's playback for viewers who watch together.
  Future<void> updatePlayback({required bool playing, required int positionMs, required double rate}) =>
      _methods.invokeMethod<void>('updatePlayback', {'playing': playing, 'positionMs': positionMs, 'rate': rate});

  /// Enables or disables Watch together while keeping the share alive.
  Future<void> setWatchTogether(bool active) => _methods.invokeMethod<void>('setWatchTogether', {'active': active});

  /// The host's answer to join request [id].
  Future<void> answerJoin(String id, {required bool allow}) =>
      _methods.invokeMethod<void>('answerJoin', {'id': id, 'allow': allow});

  /// Ends viewer [id]'s access.
  Future<void> removeViewer(String id) => _methods.invokeMethod<void>('removeViewer', {'id': id});

  /// Whether viewers may play, pause and seek for everyone.
  Future<void> setViewerControl(bool allowed) => _methods.invokeMethod<void>('setViewerControl', {'allowed': allowed});

  /// Starts listing the shares on the network (`nearby` events).
  Future<void> startBrowsing() => _methods.invokeMethod<void>('startBrowsing');

  /// Stops listing shares.
  Future<void> stopBrowsing() => _methods.invokeMethod<void>('stopBrowsing');

  /// Asks the host of share [id] to let [name] in: {base, title, kind, host, items}, and for one
  /// video {file, durationMs}; or null.
  Future<Map<String, Object?>?> join(String id, {required String name}) =>
      _methods.invokeMapMethod<String, Object?>('join', {'id': id, 'name': name});

  /// A QR code of [text] as PNG bytes.
  Future<Uint8List?> qrPng(String text, {int size = 512}) =>
      _methods.invokeMethod<Uint8List>('qrPng', {'text': text, 'size': size});
}
