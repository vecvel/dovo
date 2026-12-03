// OWNER: LNK-02
//
// Save to Dovo for direct link videos (docs/v1.2/player/LINK_VIDEOS.md): on iOS the app root
// adapts dovo_library's link downloads (a background URLSession download, NWPathMonitor for
// mobile data) to dovo_features' [LinkDownloadPort]. Downloads land in `<Application Support>/
// dovo/link_saves/files/` (excluded from backups by the plugin) until the import takes them.
// Elsewhere nothing is overridden and no link is offered for saving. Only lib/wiring/ imports the
// downloads (rule D).
//
// Nothing here logs (rule 30).
//
// The port types live in dovo_features' player code, which the package barrel does not export.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io' show Directory, Platform;

import 'package:dovo_data/dovo_data.dart' show AppStorage;
import 'package:dovo_library/downloads.dart';
import 'package:dovo_features/links.dart' show BackgroundDownloadPlatformPort, backgroundDownloadPlatformProvider;
import 'package:dovo_features/player_actions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/misc.dart';

/// [LinkDownloadPort] over dovo_library's link downloads.
final class NativeLinkDownloadPort implements LinkDownloadPort {
  /// A port whose downloads land in [stagingDirectory]; [plugin] is a test seam.
  NativeLinkDownloadPort({required this.stagingDirectory, this.allowsInsecureLinks = false, DovoDownloads? plugin})
      : plugin = plugin ?? DovoDownloads();

  /// The plugin.
  final DovoDownloads plugin;

  @override
  final String stagingDirectory;

  @override
  final bool allowsInsecureLinks;

  Stream<LinkSaveEvent>? _events;

  @override
  Future<LinkHeadInfo> head(String url) async {
    final r = await plugin.head(url);
    return LinkHeadInfo(statusCode: r.statusCode, sizeBytes: r.sizeBytes, mimeType: r.mimeType);
  }

  @override
  Future<LinkNetworkInfo> network() async {
    final n = await plugin.networkCost();
    return LinkNetworkInfo(reachable: n.reachable, expensive: n.expensive, constrained: n.constrained);
  }

  @override
  Future<void> start({required String id, required String url, required String destinationPath}) =>
      plugin.start(id: id, url: url, destinationPath: destinationPath);

  @override
  Future<void> cancel(String id) => plugin.cancel(id);

  @override
  Future<List<String>> active() => plugin.active();

  @override
  Stream<LinkSaveEvent> get events => _events ??= plugin.events.map(linkSaveEventOf).asBroadcastStream();

  /// The dovo_features event for a plugin event.
  static LinkSaveEvent linkSaveEventOf(LinkDownloadEvent e) => switch (e) {
        LinkDownloadProgress(:final id, :final receivedBytes, :final totalBytes) => LinkSaveProgressEvent(id, receivedBytes, totalBytes),
        LinkDownloadFinished(:final id, :final path) => LinkSaveDoneEvent(id, path),
        LinkDownloadFailed(:final id, :final reason, :final statusCode) =>
          LinkSaveFailedEvent(id, failureOf(reason), statusCode: statusCode),
        LinkDownloadCancelled(:final id) => LinkSaveCancelledEvent(id),
        LinkDownloadExternalAction(:final id) => LinkSaveCancelledEvent(id),
      };

  /// The dovo_features failure for a plugin failure.
  static LinkSaveFailure failureOf(LinkDownloadFailure f) => switch (f) {
        LinkDownloadFailure.network => LinkSaveFailure.network,
        LinkDownloadFailure.server => LinkSaveFailure.server,
        LinkDownloadFailure.disk => LinkSaveFailure.disk,
        LinkDownloadFailure.insecure => LinkSaveFailure.insecure,
        LinkDownloadFailure.unknown => LinkSaveFailure.unknown,
      };
}

final class _NativeBackgroundDownloadPlatformPort
    implements BackgroundDownloadPlatformPort {
  _NativeBackgroundDownloadPlatformPort(this._plugin);

  final DovoDownloads _plugin;

  @override
  Future<void> beginActivity({
    required String id,
    required String title,
    int? totalBytes,
  }) =>
      _plugin.beginActivity(id: id, title: title, totalBytes: totalBytes);

  @override
  Future<void> updateActivity({
    required String id,
    required String title,
    required int receivedBytes,
    int? totalBytes,
  }) =>
      _plugin.updateActivity(
        id: id,
        title: title,
        receivedBytes: receivedBytes,
        totalBytes: totalBytes,
      );

  @override
  Future<void> endActivity({
    required String id,
    required String title,
    String? destinationPath,
    bool completed = false,
    bool failed = false,
    bool cancelled = false,
  }) =>
      _plugin.endActivity(
        id: id,
        title: title,
        destinationPath: destinationPath,
        completed: completed,
        failed: failed,
        cancelled: cancelled,
      );

  @override
  Stream<String> get cancelRequests => _plugin.events
      .where((e) => e is LinkDownloadExternalAction && e.action == 'cancel')
      .map((e) => e.id);

  @override
  Stream<String> get openRequests => _plugin.events
      .where((e) => e is LinkDownloadExternalAction && e.action == 'open')
      .map((e) => e.id);
}

/// The staging directory under the application-support directory [support].
String linkSaveStagingIn(String support) {
  final sep = Platform.pathSeparator;
  return '$support${sep}dovo${sep}link_saves${sep}files';
}

/// The link-save overrides: on iOS & Android ([platform], default this device) the native ports;
/// nothing elsewhere. [supportDirectory] is a test seam (default: the app's support directory).
Future<List<Override>> linkSaveOverrides({TargetPlatform? platform, String? supportDirectory, DovoDownloads? plugin}) async {
  final target = platform ?? defaultTargetPlatform;
  if (kIsWeb || (target != TargetPlatform.iOS && target != TargetPlatform.android)) return const [];
  String support;
  if (supportDirectory != null) {
    support = supportDirectory;
  } else {
    try {
      await AppStorage.initialize();
      support = AppStorage.appDataDirectory.path;
    } on Object {
      return const [];
    }
  }
  final staging = linkSaveStagingIn(support);
  try {
    await Directory(staging).create(recursive: true);
  } on Object {
    return const [];
  }
  final resolvedPlugin = plugin ?? DovoDownloads();
  return [
    linkDownloadPortProvider.overrideWithValue(
      NativeLinkDownloadPort(
        stagingDirectory: staging,
        allowsInsecureLinks: target == TargetPlatform.android,
        plugin: resolvedPlugin,
      ),
    ),
    backgroundDownloadPlatformProvider.overrideWithValue(
      _NativeBackgroundDownloadPlatformPort(resolvedPlugin),
    ),
  ];
}
