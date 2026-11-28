// OWNER: SHR-09
//
// What Share on Wi-Fi shares and receives (docs/v1.2/player/ENGINE_TODO.md §3B): a share is a set
// of items (one video, a photo or an album, a document, or a mixed selection from any tab or
// folder). The host side resolves library items to files it can serve ([resolveWifiShareItems]);
// the receiving side reads the host's list ([SharedItem]) and opens or saves each one. Audio joins
// the kinds with slice S10.
//
// Nothing here logs names, ids or paths (rule 30).

import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_library_native/dovo_library_native.dart' show SystemPhotoLibrary;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/file_actions/file_action_providers.dart';
import '../library/selection/device_actions.dart' show isDeviceLibraryItem;
import '../library/sources/system_photos_source.dart';

/// What kind of file a shared item is: the viewer it opens in.
enum SharedKind {
  video,
  photo,
  document;

  /// The kind named [name] (the server's `kind`), or null.
  static SharedKind? parse(Object? name) {
    for (final k in values) {
      if (k.name == name) return k;
    }
    return null;
  }

  String get noun => switch (this) {
        video => 'video',
        photo => 'photo',
        document => 'document',
      };
}

/// "1 video", "3 photos and 2 documents", "2 videos, 1 photo and 4 documents" for [kinds].
String wifiShareSummary(Iterable<SharedKind> kinds) {
  final counts = {for (final k in SharedKind.values) k: 0};
  for (final k in kinds) {
    counts[k] = counts[k]! + 1;
  }
  final parts = [
    for (final MapEntry(key: kind, value: n) in counts.entries)
      if (n > 0) '$n ${kind.noun}${n == 1 ? '' : 's'}',
  ];
  if (parts.isEmpty) return 'Nothing';
  if (parts.length == 1) return parts.single;
  return '${parts.sublist(0, parts.length - 1).join(', ')} and ${parts.last}';
}

/// One file the host shares.
@immutable
final class WifiShareItem {
  /// A file at [path] shared as [name].
  const WifiShareItem({required this.path, required this.name, required this.kind, this.duration = Duration.zero});

  /// What plays in the player (one video; Watch together follows it).
  factory WifiShareItem.ofMedia(MediaRef media) {
    final name = media.pathOrUri.split(RegExp(r'[/\\]')).last;
    return WifiShareItem(path: media.pathOrUri, name: name, kind: SharedKind.video, duration: media.duration);
  }

  /// A local file.
  final String path;

  /// The name downloads get (the file's own name).
  final String name;
  final SharedKind kind;

  /// A video's length (zero when unknown).
  final Duration duration;

  /// The platform channel's map.
  Map<String, Object?> toMap() => {'path': path, 'name': name, 'kind': kind.name, 'durationMs': duration.inMilliseconds};

  @override
  bool operator ==(Object other) =>
      other is WifiShareItem && other.path == path && other.name == name && other.kind == kind && other.duration == duration;

  @override
  int get hashCode => Object.hash(path, name, kind, duration);

  // Never prints the name or path (rule 30).
  @override
  String toString() => 'WifiShareItem(${kind.name})';
}

/// The kind [item] shares as, or null for what can't be shared yet (audio, until S10).
SharedKind? wifiShareKindOf(MediaItem item) => switch (item) {
      PhotoMediaItem() => SharedKind.photo,
      DocumentMediaItem() => SharedKind.document,
      VideoMediaItem() => item.mimeType.startsWith('audio/') ? null : SharedKind.video,
    };

/// Stable source keys of [items] that can be shared (used to detect when the user taps
/// Share on Wi-Fi again for the exact same items without re-copying device assets or restarting).
List<String> wifiShareSourceKeysOf(List<MediaItem> items) => [
      for (final item in items)
        if (wifiShareKindOf(item) != null) '${item.id.value}|${item.uri}',
    ];

/// The files of [items] (selection order) for a share, and what was left out.
@immutable
final class ResolvedWifiShare {
  /// [items] to share; [skipped] items had no file here (only in iCloud, gone) or a kind that
  /// can't be shared yet; [scratch] holds copies of device-library photos (deleted when the
  /// share stops).
  const ResolvedWifiShare({required this.items, this.skipped = 0, this.scratch});

  final List<WifiShareItem> items;
  final int skipped;
  final Directory? scratch;
}

/// Resolves [items] with the app's library ([libraryFileActionsProvider]) and the device's photo
/// library ([systemPhotoLibraryProvider]).
Future<ResolvedWifiShare> resolveWifiShareItemsWith(WidgetRef ref, List<MediaItem> items) => resolveWifiShareItems(
      items,
      actions: ref.read(libraryFileActionsProvider),
      system: ref.read(systemPhotoLibraryProvider),
    );

/// Resolves [items] to files: Dovo files ([actions]) and linked folders as they are, photos and
/// videos of the device's library ([system]) as temporary copies (in a new folder under
/// [tempRoot], default the system's).
Future<ResolvedWifiShare> resolveWifiShareItems(
  List<MediaItem> items, {
  LibraryFileActions? actions,
  SystemPhotoLibrary? system,
  Directory? tempRoot,
}) async {
  final out = <WifiShareItem>[];
  var skipped = 0;
  Directory? scratch;
  for (final item in items) {
    final kind = wifiShareKindOf(item);
    if (kind == null) {
      skipped++;
      continue;
    }
    final duration = item is VideoMediaItem ? item.duration : Duration.zero;
    String? path;
    var name = item.name;
    if (isDeviceLibraryItem(item)) {
      if (system == null) {
        skipped++;
        continue;
      }
      try {
        scratch ??= await (tempRoot ?? Directory.systemTemp).createTemp('dovo_wifi_share_');
        path = (await system.copyAsset(item.id.value.substring(3), scratch.path)).path;
      } on Object {
        // Only in iCloud, or refused.
      }
    } else {
      final target = FileActionTarget.of(item);
      if (actions != null) {
        final file = actions.outFiles([target]).firstOrNull;
        path = file?.path;
        if (file != null && file.displayName.isNotEmpty) name = file.displayName;
      } else {
        final local = target.localPath;
        if (local != null && File(local).existsSync()) path = local;
      }
    }
    if (path == null) {
      skipped++;
      continue;
    }
    if (name.trim().isEmpty) name = path.split(RegExp(r'[/\\]')).last;
    out.add(WifiShareItem(path: path, name: name, kind: kind, duration: duration));
  }
  return ResolvedWifiShare(items: out, skipped: skipped, scratch: scratch);
}

/// The title of a share of [items]: a single item's name, else what it holds ("12 photos").
String wifiShareTitleOf(List<WifiShareItem> items) {
  if (items.length == 1) {
    final name = items.single.name;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }
  return wifiShareSummary(items.map((i) => i.kind));
}

/// One item of a share as the receiving side sees it (the host's JSON).
@immutable
final class SharedItem {
  /// An item.
  const SharedItem({
    required this.index,
    required this.name,
    required this.kind,
    required this.file,
    this.mime = 'application/octet-stream',
    this.sizeBytes = 0,
    this.duration = Duration.zero,
    this.thumb,
  });

  /// The host's item from [map], or null when it is malformed.
  static SharedItem? fromMap(Object? map) {
    if (map is! Map) return null;
    final kind = SharedKind.parse(map['kind']);
    final file = map['file'], name = map['name'], index = map['index'];
    if (kind == null || file is! String || file.isEmpty || name is! String || index is! num) return null;
    return SharedItem(
      index: index.toInt(),
      name: name,
      kind: kind,
      file: file,
      mime: map['mime'] as String? ?? 'application/octet-stream',
      sizeBytes: (map['size'] as num?)?.toInt() ?? 0,
      duration: Duration(milliseconds: (map['durationMs'] as num?)?.toInt() ?? 0),
      thumb: map['thumb'] as String?,
    );
  }

  /// Its place in the share.
  final int index;

  /// The file's own name.
  final String name;
  final SharedKind kind;

  /// The file below the viewer's base.
  final String file;
  final String mime;
  final int sizeBytes;

  /// A video's length.
  final Duration duration;

  /// Its preview below the base (a JPEG), if the host makes one.
  final String? thumb;

  /// Where the file is for the viewer at [base].
  String url(String base) => '$base$file';

  /// Where its preview is for the viewer at [base].
  String? thumbUrl(String base) => thumb == null ? null : '$base$thumb';

  // Never prints the name (rule 30).
  @override
  String toString() => 'SharedItem($index, ${kind.name})';
}
