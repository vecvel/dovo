// OWNER: NAT-02
//
// The MP4 rewrap port (docs/v1.2/player/NATIVE_ENGINE.md, foundation): on iOS with the native
// engine on, dovo_playback's native writer turns an MKV, WebM, TS, AVI or FLV into an MP4 (picture
// copied as is, audio AAC) for the editor's import, Save as MP4 and Save to Photos. Elsewhere the port is null:
// "Save as MP4" stays hidden and the editor keeps its "can't edit MKV" message. Nothing is logged.

import 'dart:io' show File;

import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_features/media_rewrap.dart';
// The app root reads the package's flags file directly, like the other wiring files.
// ignore: implementation_imports
import 'package:dovo_features/flags.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// [MediaRewrapPort] over dovo_playback's [MediaRewrapper].
final class NativeMediaRewrapPort implements MediaRewrapPort {
  NativeMediaRewrapPort([MediaRewrapper? rewrapper]) : _rewrapper = rewrapper ?? NativeMediaRewrapper();

  final MediaRewrapper _rewrapper;

  @override
  bool handles(String path) => isRewrappablePath(path);

  @override
  Future<RewrapToMp4> toMp4(String path, {String? outputDir, void Function(double fraction)? onProgress,
      RewrapCancellation? cancellation}) async {
    final dir = outputDir ?? (await rewrapTempDir()).path;
    final name = mp4NameFor(path.split('/').last);
    var output = '$dir/$name';
    for (var i = 2; File(output).existsSync(); i++) {
      output = '$dir/${name.substring(0, name.length - 4)} ($i).mp4';
    }
    if (cancellation?.isCancelled ?? false) return const RewrapToMp4.failed(cancelled: true);
    final outcome = await _rewrapper.rewrap(path, output, onProgress: onProgress, onStart: cancellation?.attach);
    if (outcome.ok) return RewrapToMp4.done(output);
    return RewrapToMp4.failed(cancelled: outcome.cancelled);
  }
}

/// The rewrap port's override on iOS with `DOVO_NATIVE_ENGINE`; none elsewhere.
List<Override> mediaRewrapOverrides({TargetPlatform? platform, MediaRewrapPort? port}) {
  final target = platform ?? defaultTargetPlatform;
  if (kIsWeb || target != TargetPlatform.iOS || !FeatureFlags.nativeEngineEnabled) return const [];
  return [mediaRewrapPortProvider.overrideWithValue(port ?? NativeMediaRewrapPort())];
}
