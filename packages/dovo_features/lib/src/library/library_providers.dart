import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import '../controllers/providers.dart';
import 'library_controller.dart';

final libraryControllerProvider = NotifierProvider<LibraryController, LibraryState>(LibraryController.new);

/// Watches live [playerControllerProvider] progress for [media] (quantized to seconds, rebuilding
/// only when [media] itself is the active item) and merges it with [stored].
ResumeInfo? watchMediaResume(
  WidgetRef ref,
  MediaRef media, {
  bool exists = true,
  ResumeInfo? stored,
}) {
  final key = canonicalMediaKey(media);
  final live = ref.watch(
    playerControllerProvider.select((s) {
      final current = s.currentMediaRef;
      if (current == null || canonicalMediaKey(current) != key) return null;
      if (s.status == PlaybackStatus.loading ||
          s.status == PlaybackStatus.idle ||
          s.status == PlaybackStatus.error) {
        return null;
      }
      final total = s.duration > Duration.zero ? s.duration : media.duration;
      if (total <= Duration.zero) return null;
      if (s.status == PlaybackStatus.ended) {
        return ResumeInfo(position: total, duration: total);
      }
      final sec = s.position.inSeconds;
      final maxSec = total.inSeconds > 1 ? total.inSeconds - 1 : 0;
      final pos = Duration(seconds: sec.clamp(0, maxSec));
      return ResumeInfo(position: pos, duration: total);
    }),
  );
  if (!exists || live == null) return stored;
  if (live.isCompleted || live.position >= SessionRepository.minResumePosition) {
    return live;
  }
  return stored;
}

/// One level of a folder; invalidate it to re-read the disk. Each read also drops the links to
/// videos that left the folder (Continue watching, video playlists).
final folderListingProvider = FutureProvider.autoDispose.family<DirectoryListing, String>((ref, path) async {
  final listing = await LibraryRepository.browseDirectory(path);
  if (ref.mounted) unawaited(ref.read(libraryControllerProvider.notifier).forgetMissingIn(listing));
  return listing;
});

/// Items of a video playlist in order; null when no video playlist has that name.
final videoPlaylistItemsProvider = Provider.autoDispose.family<List<MediaRef>?, String>((ref, name) {
  ref.watch(libraryControllerProvider.select((s) => s.videoPlaylistRevision));
  final controller = ref.read(libraryControllerProvider.notifier);
  return controller.hasVideoPlaylist(name) ? controller.videoPlaylistItems(name) : null;
});
