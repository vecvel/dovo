// OWNER: LNK-02
//
// Save to Dovo for direct link videos (docs/v1.2/player/LINK_VIDEOS.md): on iOS the app root
// adapts dovo_downloads (a background URLSession download, NWPathMonitor for mobile data) to
// dovo_features' [LinkDownloadPort]. Downloads land in `<Application Support>/dovo/link_saves/
// files/` (excluded from backups by the plugin) until the import takes them. Elsewhere nothing is
// overridden and no link is offered for saving. Only this file imports dovo_downloads (rule D).
//
// Nothing here logs (rule 30).
//
// The port types live in dovo_features' player code, which the package barrel does not export.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io' show Directory, Platform;

import 'package:dovo_data/dovo_data.dart' show AppStorage;
import 'package:dovo_downloads/dovo_downloads.dart';
import 'package:dovo_features/src/player/link_save.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// [LinkDownloadPort] over the dovo_downloads plugin.
final class NativeLinkDownloadPort implements LinkDownloadPort {
  /// A port whose downloads land in [stagingDirectory]; [plugin] is a test seam.
  NativeLinkDownloadPort({required this.stagingDirectory, DovoDownloads? plugin}) : plugin = plugin ?? DovoDownloads();

  /// The plugin.
  final DovoDownloads plugin;

  @override
  final String stagingDirectory;

  /// App Transport Security blocks plain http (Info.plist has no exceptions), so only https
  /// links are offered.
  @override
  bool get allowsInsecureLinks => false;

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

/// The staging directory under the application-support directory [support].
String linkSaveStagingIn(String support) {
  final sep = Platform.pathSeparator;
  return '$support${sep}dovo${sep}link_saves${sep}files';
}

/// The link-save overrides: on iOS ([platform], default this device) the native port; nothing
/// elsewhere. [supportDirectory] is a test seam (default: the app's support directory).
Future<List<Override>> linkSaveOverrides({TargetPlatform? platform, String? supportDirectory, DovoDownloads? plugin}) async {
  final target = platform ?? defaultTargetPlatform;
  if (kIsWeb || target != TargetPlatform.iOS) return const [];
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
  return [linkDownloadPortProvider.overrideWithValue(NativeLinkDownloadPort(stagingDirectory: staging, plugin: plugin))];
}
