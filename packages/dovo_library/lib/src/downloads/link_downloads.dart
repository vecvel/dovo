// OWNER: LNK-02
//
// The Dart side of the link downloads (docs/v1.2/player/LINK_VIDEOS.md): a method channel for the
// HEAD request, the network cost, start, cancel and the running downloads, and an event channel
// for progress, completion and failure. Nothing here logs; links and paths never leave the
// arguments of the calls (rule 30).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The method channel of the plugin.
const String linkDownloadsMethodChannel = 'dovo_downloads/methods';

/// The event channel of the plugin.
const String linkDownloadsEventChannel = 'dovo_downloads/events';

/// What a HEAD request for a link said.
@immutable
final class LinkHeadResult {
  /// A result.
  const LinkHeadResult({required this.statusCode, this.sizeBytes, this.mimeType});

  /// The HTTP status; 0 when the server could not be reached.
  final int statusCode;

  /// The `Content-Length`, or null when the server did not say.
  final int? sizeBytes;

  /// The `Content-Type` without parameters, or null.
  final String? mimeType;

  /// Decodes the plugin's answer (null or malformed: unreachable).
  static LinkHeadResult decode(Object? raw) {
    if (raw is! Map) return const LinkHeadResult(statusCode: 0);
    final status = raw['status'];
    final size = raw['size'];
    final mime = raw['mime'];
    return LinkHeadResult(
      statusCode: status is int ? status : 0,
      sizeBytes: size is int && size >= 0 ? size : null,
      mimeType: mime is String && mime.isNotEmpty ? mime : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LinkHeadResult && other.statusCode == statusCode && other.sizeBytes == sizeBytes && other.mimeType == mimeType;

  @override
  int get hashCode => Object.hash(statusCode, sizeBytes, mimeType);

  @override
  String toString() => 'LinkHeadResult($statusCode, $sizeBytes)';
}

/// The current network path (NWPathMonitor).
@immutable
final class NetworkCost {
  /// A path.
  const NetworkCost({this.reachable = true, this.expensive = false, this.constrained = false});

  /// Whether any path is up.
  final bool reachable;

  /// Mobile data or a personal hotspot (`isExpensive`).
  final bool expensive;

  /// Low Data Mode (`isConstrained`).
  final bool constrained;

  /// Decodes the plugin's answer (malformed: an unmetered, reachable path).
  static NetworkCost decode(Object? raw) {
    if (raw is! Map) return const NetworkCost();
    return NetworkCost(
      reachable: raw['reachable'] != false,
      expensive: raw['expensive'] == true,
      constrained: raw['constrained'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is NetworkCost && other.reachable == reachable && other.expensive == expensive && other.constrained == constrained;

  @override
  int get hashCode => Object.hash(reachable, expensive, constrained);
}

/// Why a download failed.
enum LinkDownloadFailure {
  /// No connection, a timeout or a dropped connection.
  network,

  /// The server answered 4xx or 5xx ([LinkDownloadFailed.statusCode]).
  server,

  /// The file could not be written (a full disk).
  disk,

  /// iOS refused a plain `http` link (App Transport Security).
  insecure,

  /// Anything else.
  unknown;

  /// The failure for the plugin's reason code.
  static LinkDownloadFailure decode(Object? code) => switch (code) {
        'network' => network,
        'server' => server,
        'disk' => disk,
        'insecure' => insecure,
        _ => unknown,
      };
}

/// An event of one download ([id] is the caller's id).
@immutable
sealed class LinkDownloadEvent {
  const LinkDownloadEvent(this.id);

  /// The download.
  final String id;

  /// Decodes one event of the event channel, or null when it is malformed.
  static LinkDownloadEvent? decode(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    if (id is! String || id.isEmpty) return null;
    switch (raw['type']) {
      case 'progress':
        final received = raw['received'];
        final total = raw['total'];
        return LinkDownloadProgress(id, received is int ? received : 0, total is int && total > 0 ? total : null);
      case 'done':
        final path = raw['path'];
        return path is String && path.isNotEmpty ? LinkDownloadFinished(id, path) : null;
      case 'failed':
        final status = raw['status'];
        return LinkDownloadFailed(id, LinkDownloadFailure.decode(raw['reason']), statusCode: status is int && status > 0 ? status : null);
      case 'cancelled':
        return LinkDownloadCancelled(id);
      case 'action':
        final action = raw['action'];
        if (action == 'cancel' || action == 'open') {
          return LinkDownloadExternalAction(id, action as String);
        }
    }
    return null;
  }
}

/// Bytes arrived.
final class LinkDownloadProgress extends LinkDownloadEvent {
  /// Progress of [id].
  const LinkDownloadProgress(super.id, this.receivedBytes, this.totalBytes);

  /// Bytes written so far.
  final int receivedBytes;

  /// The expected size, or null when unknown.
  final int? totalBytes;

  /// The fraction done in [0, 1], or null when the size is unknown.
  double? get fraction => totalBytes == null ? null : (receivedBytes / totalBytes!).clamp(0.0, 1.0);
}

/// The file is complete at [path] (the destination the download was started with).
final class LinkDownloadFinished extends LinkDownloadEvent {
  /// [id] finished.
  const LinkDownloadFinished(super.id, this.path);

  /// Where the file is.
  final String path;
}

/// The download failed; nothing is left at the destination.
final class LinkDownloadFailed extends LinkDownloadEvent {
  /// [id] failed for [reason].
  const LinkDownloadFailed(super.id, this.reason, {this.statusCode});

  /// Why.
  final LinkDownloadFailure reason;

  /// The HTTP status for [LinkDownloadFailure.server].
  final int? statusCode;
}

/// The download was cancelled; nothing is left at the destination.
final class LinkDownloadCancelled extends LinkDownloadEvent {
  /// [id] was cancelled.
  const LinkDownloadCancelled(super.id);
}

/// User tapped Cancel or Open directly on the Dynamic Island / Lock Screen / Notification.
final class LinkDownloadExternalAction extends LinkDownloadEvent {
  /// External [action] (`'cancel'` or `'open'`) for download [id].
  const LinkDownloadExternalAction(super.id, this.action);

  /// `'cancel'` or `'open'`.
  final String action;
}

/// The plugin: background downloads of links on iOS & Android.
final class DovoDownloads {
  /// The plugin over its channels ([methods] and [events] are test seams).
  DovoDownloads({MethodChannel? methods, EventChannel? events})
      : _methods = methods ?? const MethodChannel(linkDownloadsMethodChannel),
        _eventChannel = events ?? const EventChannel(linkDownloadsEventChannel);

  final MethodChannel _methods;
  final EventChannel _eventChannel;
  Stream<LinkDownloadEvent>? _events;

  /// Whether this platform has the native side (iOS or Android).
  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// Sends a HEAD request for [url] (10 s timeout). Never throws: an unreachable server is status 0.
  Future<LinkHeadResult> head(String url) async {
    try {
      return LinkHeadResult.decode(await _methods.invokeMethod<Object?>('head', {'url': url}));
    } on PlatformException {
      return const LinkHeadResult(statusCode: 0);
    } on MissingPluginException {
      return const LinkHeadResult(statusCode: 0);
    }
  }

  /// The current network path. Never throws.
  Future<NetworkCost> networkCost() async {
    try {
      return NetworkCost.decode(await _methods.invokeMethod<Object?>('networkCost'));
    } on PlatformException {
      return const NetworkCost();
    } on MissingPluginException {
      return const NetworkCost();
    }
  }

  /// Starts (or resumes, with the resume data of an earlier failure) downloading [url] into
  /// [destinationPath] as download [id]. Events of [id] arrive on [events].
  Future<void> start({
    required String id,
    required String url,
    required String destinationPath,
    String? title,
  }) =>
      _methods.invokeMethod<void>('start', {
        'id': id,
        'url': url,
        'destination': destinationPath,
        if (title != null && title.isNotEmpty) 'title': title,
      });

  /// Mirrors a Dart-driven download's Live Activity (iOS) / Foreground notification (Android).
  Future<void> beginActivity({required String id, required String title, int? totalBytes}) =>
      _invokeIgnoreMissing('beginActivity', {
        'id': id,
        'title': title,
        'total': totalBytes ?? -1,
      });

  /// Updates progress on the Live Activity / Foreground notification for [id].
  Future<void> updateActivity({
    required String id,
    required String title,
    required int receivedBytes,
    int? totalBytes,
  }) =>
      _invokeIgnoreMissing('updateActivity', {
        'id': id,
        'title': title,
        'received': receivedBytes,
        'total': totalBytes ?? -1,
      });

  /// Ends or completes the Live Activity / Foreground notification for [id].
  Future<void> endActivity({
    required String id,
    required String title,
    String? destinationPath,
    bool completed = false,
    bool failed = false,
    bool cancelled = false,
  }) =>
      _invokeIgnoreMissing('endActivity', {
        'id': id,
        'title': title,
        if (destinationPath != null) 'destination': destinationPath,
        'completed': completed,
        'failed': failed,
        'cancelled': cancelled,
      });

  Future<void> _invokeIgnoreMissing(String method, Map<String, Object?> args) async {
    try {
      await _methods.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // Tests and desktop stubs omit Live Activity / foreground notifications.
    } on PlatformException {
      // Never fail a download over a Live Activity update error.
    }
  }

  /// Cancels download [id] and drops its partial data. Nothing happens for an unknown id.
  Future<void> cancel(String id) => _methods.invokeMethod<void>('cancel', {'id': id});

  /// The ids of the downloads still running (also those started before the app was relaunched).
  Future<List<String>> active() async {
    final raw = await _methods.invokeMethod<List<Object?>>('active');
    return [for (final id in raw ?? const <Object?>[]) if (id is String) id];
  }

  /// Progress, completion and failure of every download.
  Stream<LinkDownloadEvent> get events => _events ??= _eventChannel
      .receiveBroadcastStream()
      .map(LinkDownloadEvent.decode)
      .where((e) => e != null)
      .cast<LinkDownloadEvent>()
      .asBroadcastStream();
}
