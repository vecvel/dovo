// OWNER: S11-W, SHR-09
//
// Share on Wi-Fi (slice S11, docs/v1.2/BUILD_PLAN.md §1C, ENGINE_TODO §3B) behind DOVO_WIFI_SHARE:
// the features' WifiSharePort on the native share server and Nearby browser (iOS), Watch
// together's HTTP (the host's events, its clock and viewer requests) on dart:io, saves and opens of
// shared items through dovo_library's resumable downloads, and the document viewer for fetched
// documents. Nothing with the flag off or on platforms without the native side.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/data.dart' show AppStorage;
import 'package:dovo_library/downloads.dart' show RangeDownloadException, RangeDownloadFailure, RangeDownloader;
import 'package:dovo_playback/dovo_playback.dart' show AvWifiShareChannel;
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/share.dart';
import 'package:dovo_documents/viewers.dart' show ViewerFile;
import 'package:dovo_library/core.dart' show classify;
import 'package:flutter/services.dart' show MethodChannel, MissingPluginException, PlatformException;
import 'package:flutter_riverpod/misc.dart';

import 'documents_wiring.dart' show documentTypeOf, openDocumentViewer;

/// The app root's Share on Wi-Fi overrides: none unless the flag is on and the platform has it.
/// Nearby saves download under [support] (default: the app's support folder, ready once the
/// Files Home set up [AppStorage]), so a part resumes after a relaunch too.
List<Override> wifiShareOverrides({bool? isIOS, String? support}) {
  if (!FeatureFlags.wifiShareEnabled || !(isIOS ?? Platform.isIOS)) return const [];
  return [
    wifiShareSavesDirectoryProvider.overrideWithValue('${support ?? AppStorage.appDataDirectory.path}/DovoNearbySaves'),
    wifiSharePortProvider.overrideWithValue(ChannelWifiSharePort(const AvWifiShareChannel())),
    wifiShareOpenDocumentProvider.overrideWith((ref) => (context, path, name) => openDocumentViewer(
          context,
          ref.read,
          viewerFileOfFetched(path, name),
        )),
  ];
}

/// The viewer's file for a document fetched from a share: its kind and types from its name.
ViewerFile viewerFileOfFetched(String path, String name) {
  final cls = classify(fileName: name);
  final type = documentTypeOf(name);
  return ViewerFile(
    path: path,
    displayName: name,
    kind: cls.kind,
    docKind: cls.docKind,
    sizeBytes: File(path).existsSync() ? File(path).lengthSync() : null,
    mime: type.mime,
    uti: type.uti,
  );
}

/// [WifiSharePort] on the native channel and dart:io.
class ChannelWifiSharePort implements WifiSharePort {
  ChannelWifiSharePort(this._channel, {HttpClient Function()? client, RangeDownloader? downloader})
      : _client = client ?? HttpClient.new,
        _downloader = downloader ?? RangeDownloader(client: client);

  final AvWifiShareChannel _channel;
  final HttpClient Function() _client;
  final RangeDownloader _downloader;
  late final Stream<Map<String, Object?>> _events = _channel.events.asBroadcastStream();

  @override
  Stream<Map<String, Object?>> get events => _events;

  @override
  Future<String?> start({
    required List<WifiShareItem> items,
    required String title,
    required String hostName,
    required bool viewerControl,
    bool watchTogether = false,
  }) async {
    final result = await _channel.startShare(
      items: [for (final item in items) item.toMap()],
      title: title,
      hostName: hostName,
      viewerControl: viewerControl,
      watchTogether: watchTogether,
    );
    return result?['link'] as String?;
  }

  @override
  Future<void> download(
    String url,
    String destination, {
    void Function(int received, int? total)? onProgress,
    bool Function()? cancelled,
  }) async {
    try {
      await _downloader.download(url, destination, onProgress: onProgress, cancelled: cancelled);
    } on RangeDownloadException catch (e) {
      throw WifiShareDownloadException(switch (e.reason) {
        RangeDownloadFailure.network => WifiShareDownloadFailure.network,
        RangeDownloadFailure.server => WifiShareDownloadFailure.server,
        RangeDownloadFailure.disk => WifiShareDownloadFailure.disk,
        RangeDownloadFailure.cancelled => WifiShareDownloadFailure.cancelled,
      });
    }
  }

  @override
  Future<void> stop() => _channel.stopShare();

  /// The share's Live Activity and pause note (ios/Runner/ShareStatusBridge.swift).
  static const _status = MethodChannel('dovo/share_status');
  StreamController<void>? _stops;

  Future<void> _invokeStatus(String method, [Object? args]) async {
    try {
      await _status.invokeMethod<void>(method, args);
    } on PlatformException {
      // The share goes on without its Live Activity.
    } on MissingPluginException {
      // Not on this platform.
    }
  }

  @override
  Future<void> askForNotes() => _invokeStatus('askForNotes');

  @override
  Future<void> showStatus({required String title, required int viewers, required bool awake}) =>
      _invokeStatus('show', {'title': title, 'viewers': viewers, 'awake': awake});

  @override
  Future<void> hideStatus() => _invokeStatus('hide');

  @override
  Stream<void> get stopRequests {
    final stops = _stops ??= StreamController<void>.broadcast();
    _status.setMethodCallHandler((call) async {
      if (call.method == 'stop') stops.add(null);
    });
    return stops.stream;
  }

  @override
  Future<void> updatePlayback({required bool playing, required Duration position, required double rate}) =>
      _channel.updatePlayback(playing: playing, positionMs: position.inMilliseconds, rate: rate);

  @override
  Future<void> answerJoin(String id, {required bool allow}) => _channel.answerJoin(id, allow: allow);

  @override
  Future<void> removeViewer(String id) => _channel.removeViewer(id);

  @override
  Future<void> setViewerControl(bool allowed) => _channel.setViewerControl(allowed);

  @override
  Future<void> setWatchTogether(bool active) => _channel.setWatchTogether(active);

  @override
  Future<void> startBrowsing() => _channel.startBrowsing();

  @override
  Future<void> stopBrowsing() => _channel.stopBrowsing();

  @override
  Future<WifiShareJoin?> join(String id, {required String name}) async =>
      WifiShareJoin.fromMap(await _channel.join(id, name: name));

  @override
  Future<Uint8List?> qrPng(String text) => _channel.qrPng(text);

  @override
  Stream<Map<String, Object?>> follow(String base) async* {
    final client = _client()..idleTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(Uri.parse('${base}events'));
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      final response = await request.close();
      if (response.statusCode != 200) return;
      String? event;
      final data = StringBuffer();
      // The host sends a keep-alive every 5 s: three missed mean its phone stopped answering (it
      // left Dovo or the Wi-Fi without closing the connection).
      final lines = response.transform(utf8.decoder).transform(const LineSplitter()).timeout(const Duration(seconds: 15));
      await for (final line in lines) {
        if (line.isEmpty) {
          if (event == 'state' && data.isNotEmpty) {
            final decoded = jsonDecode(data.toString());
            if (decoded is Map) yield Map<String, Object?>.from(decoded);
          }
          event = null;
          data.clear();
        } else if (line.startsWith('event:')) {
          event = line.substring(6).trim();
        } else if (line.startsWith('data:')) {
          data.write(line.substring(5).trim());
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<({int hostMs, int sentMs, int receivedMs})> clock(String base) async {
    final client = _client();
    try {
      final sent = DateTime.now().millisecondsSinceEpoch;
      final response = await (await client.getUrl(Uri.parse('${base}clock'))).close();
      final body = await response.transform(utf8.decoder).join();
      final received = DateTime.now().millisecondsSinceEpoch;
      final now = (jsonDecode(body) as Map)['now'] as num;
      return (hostMs: now.toInt(), sentMs: sent, receivedMs: received);
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> request(String base, {required String action, required Duration position}) async {
    final client = _client();
    try {
      final request = await client.postUrl(Uri.parse('${base}request'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'action': action, 'position': position.inMilliseconds}));
      await (await request.close()).drain<void>();
    } catch (_) {
      // The host may have stopped sharing; the viewer's player goes on.
    } finally {
      client.close(force: true);
    }
  }
}
