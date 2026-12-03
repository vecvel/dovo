// The one ⋯ menu of a video, audio, photo or document item, wherever it shows (owner 2026-12-03):
// playback (or Open) first, the place's own actions, the file's actions, then the place's remove
// action. Continue watching, Video Playlists, the Home sections and the library tabs all build it
// here, so the same item offers the same actions in the same order everywhere.

import 'dart:async';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart' show FileAction, FileEntry;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../controllers/providers.dart';
import '../../player/link_save.dart' show linkSaveMenuEntries;
import '../../share/wifi_share_entries.dart' show wifiShareOffered;
import '../../share/wifi_share_items.dart' show wifiShareKindOf;
import '../../share/wifi_share_sheets.dart' show WifiShareLabels, shareOnWifi;
import '../add_to_video_playlist_sheet.dart';
import '../library_actions.dart' show dovoPlayItems, showDovoSuccess;
import 'file_action_providers.dart' show fileOutPortProvider;
import 'file_action_runner.dart' show anchorOf, runFileAction;
import 'file_action_sheets.dart' show showFileActionsMenu, showFileInfoSheet;
import 'library_entry_media_item.dart' show localVideoItemOfMedia, mediaItemOfLibraryEntry;

/// Plays [media] after the current item, or starts playing it (and opens the player) when
/// nothing plays.
Future<void> enqueueMediaNext(BuildContext context, WidgetRef ref, MediaRef media, VoidCallback onOpenPlayer) async {
  if (!ref.read(queueControllerProvider).hasCurrent) {
    dovoPlayItems(ref, [media]);
    onOpenPlayer();
    return;
  }
  await ref.read(queueControllerProvider.notifier).playNext(media);
  if (context.mounted) showDovoSuccess(context, 'Playing next');
}

/// Adds [media] at the end of the queue, or starts playing it (and opens the player) when nothing
/// plays.
Future<void> enqueueMediaLast(BuildContext context, WidgetRef ref, MediaRef media, VoidCallback onOpenPlayer) async {
  if (!ref.read(queueControllerProvider).hasCurrent) {
    dovoPlayItems(ref, [media]);
    onOpenPlayer();
    return;
  }
  await ref.read(queueControllerProvider.notifier).addToQueue([media]);
  if (context.mounted) showDovoSuccess(context, 'Added to queue');
}

/// The ⋯ menu of one item.
///
/// - [media]: what plays (or where the file is, for a photo or document).
/// - [entry]: the item's live Dovo library entry, when it is one (favourite, file info and the
///   full file actions); a local file outside Dovo gets file info and Share, a link its save and
///   copy items.
/// - [playable]: videos and audio get Play, Play next, Add to queue and Add to Video Playlist…;
///   anything else gets Open ([onPlay]).
/// - [canPlay]: asked before Play next and Add to queue (false stops them, e.g. a missing file).
/// - [extras]: the place's own actions after playback (Clear watch progress).
/// - [remove]: the place's destructive action, last (Delete, Remove from history…).
List<DovoMenuEntry> mediaItemMenu(
  BuildContext context,
  WidgetRef ref, {
  required MediaRef media,
  required BuildContext anchorContext,
  required VoidCallback onPlay,
  required VoidCallback onOpenPlayer,
  FileEntry? entry,
  String? entryPath,
  bool playable = true,
  String playLabel = 'Play',
  bool enabled = true,
  bool Function()? canPlay,
  bool requireKnownLinkLength = true,
  List<DovoMenuEntry> extras = const [],
  DovoMenuItem? remove,
}) {
  final fileItem = entry != null && entryPath != null
      ? mediaItemOfLibraryEntry(entry, entryPath)
      : (!media.isRemote ? localVideoItemOfMedia(media) : null);
  final port = ref.watch(fileOutPortProvider);
  final canWifiShare = fileItem != null && wifiShareOffered(ref) && wifiShareKindOf(fileItem) != null;
  bool allowed() => canPlay?.call() ?? true;

  final file = <DovoMenuEntry>[
    if (entry != null && fileItem != null) ...[
      DovoMenuItem(
        label: entry.isFavourite ? 'Remove from favourites' : 'Add to favourites',
        icon: entry.isFavourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
        onTap: () => unawaited(runFileAction(context, ref, FileAction.favourite, [fileItem])),
      ),
      if (canWifiShare)
        DovoMenuItem(
          label: WifiShareLabels.share,
          icon: DovoIcons.network,
          onTap: () => unawaited(shareOnWifi(context, ref, [fileItem])),
        ),
      DovoMenuItem(
        label: 'File info',
        icon: DovoIcons.info,
        onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
      ),
      DovoMenuItem(
        label: 'More actions…',
        icon: DovoIcons.more,
        onTap: () => unawaited(showFileActionsMenu(context, ref, fileItem, anchor: anchorOf(anchorContext))),
      ),
    ] else if (fileItem != null) ...[
      if (canWifiShare)
        DovoMenuItem(
          label: WifiShareLabels.share,
          icon: DovoIcons.network,
          onTap: () => unawaited(shareOnWifi(context, ref, [fileItem])),
        ),
      DovoMenuItem(
        label: 'File info',
        icon: DovoIcons.info,
        onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
      ),
      if (port != null && port.capabilities.canShare)
        DovoMenuItem(
          label: 'Share',
          icon: DovoIcons.share,
          onTap: () => unawaited(runFileAction(context, ref, FileAction.share, [fileItem], anchor: anchorOf(anchorContext))),
        ),
    ] else if (media.isRemote) ...[
      ...linkSaveMenuEntries(context, ref, media, requireKnownLength: requireKnownLinkLength),
      DovoMenuItem(
        label: 'Copy link',
        icon: DovoIcons.copy,
        onTap: () async {
          await Clipboard.setData(ClipboardData(text: media.pathOrUri));
          if (context.mounted) showDovoSuccess(context, 'Link copied');
        },
      ),
    ],
  ];

  return [
    if (playable) ...[
      DovoMenuItem(label: playLabel, icon: DovoIcons.play, enabled: enabled, onTap: onPlay),
      DovoMenuItem(
        label: 'Play next',
        icon: DovoIcons.playNext,
        enabled: enabled,
        onTap: () {
          if (allowed()) unawaited(enqueueMediaNext(context, ref, media, onOpenPlayer));
        },
      ),
      DovoMenuItem(
        label: 'Add to queue',
        icon: DovoIcons.addToQueue,
        enabled: enabled,
        onTap: () {
          if (allowed()) unawaited(enqueueMediaLast(context, ref, media, onOpenPlayer));
        },
      ),
      DovoMenuItem(
        label: 'Add to Video Playlist…',
        icon: DovoIcons.videoPlaylistAdd,
        enabled: enabled,
        onTap: () => showDovoAddToVideoPlaylistSheet(context, [media]),
      ),
    ] else
      DovoMenuItem(label: 'Open', icon: DovoIcons.openExternal, enabled: enabled, onTap: onPlay),
    ...extras,
    if (file.isNotEmpty) ...[const DovoMenuDivider(), ...file],
    if (remove != null) ...[const DovoMenuDivider(), remove],
  ];
}
