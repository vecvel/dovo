// OWNER: SHR-09
//
// Where Share on Wi-Fi starts besides the player (docs/v1.2/player/ENGINE_TODO.md §3B): the Home's
// multi-select bar (everything selected, from any tab or folder, as one share) and the photo
// viewer's ⋯ menu (this photo, or every photo the viewer was opened with: the album). The document
// viewer's file menu (lib/wiring) calls [shareOnWifi] with its file. Every entry is hidden unless
// the flag is on and the platform has the share server.

import 'dart:async';

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../flags.dart';
import '../library/selection/selection_actions.dart';
import 'wifi_share.dart';
import 'wifi_share_sheets.dart';

/// The id of the multi-select bar's Share on Wi-Fi group.
const String wifiShareSelectionGroupId = 'wifi-share';

/// Share on Wi-Fi for the whole selection (the app root registers it where the share server
/// exists).
SelectionActionGroup? wifiShareSelectionGroup(SelectionActionContext context) {
  if (!FeatureFlags.wifiShareEnabled || context.selection.isEmpty) return null;
  return SelectionActionGroup(
    id: wifiShareSelectionGroupId,
    title: WifiShareLabels.share,
    order: 8,
    actions: [
      SelectionAction(
        id: 'wifi-share',
        label: WifiShareLabels.share,
        icon: DovoIcons.network,
        semanticLabel: 'Share the selection on Wi-Fi',
        onInvoke: (inv) {
          final items = inv.selection.items;
          inv.clearSelection();
          unawaited(shareOnWifi(inv.context, inv.ref, items));
        },
      ),
    ],
  );
}

/// Whether Share on Wi-Fi is offered here.
bool wifiShareOffered(WidgetRef ref) => FeatureFlags.wifiShareEnabled && ref.read(wifiShareProvider.notifier).available;

/// The photo viewer's ⋯ menu entries: share [photo], and with more than one photo open, all of
/// [album] (resolved only when chosen).
List<DovoMenuEntry> wifiSharePhotoMenu(
  BuildContext context,
  WidgetRef ref, {
  required PhotoMediaItem Function() photo,
  required int albumLength,
  required List<PhotoMediaItem> Function() album,
}) {
  if (!wifiShareOffered(ref)) return const [];
  return [
    DovoMenuItem(
      label: WifiShareLabels.share,
      icon: DovoIcons.network,
      subtitle: 'Let people on this Wi-Fi see this photo',
      onTap: () => unawaited(shareOnWifi(context, ref, [photo()])),
    ),
    if (albumLength > 1)
      DovoMenuItem(
        label: 'Share all $albumLength on Wi-Fi',
        icon: DovoIcons.photos,
        subtitle: 'Every photo you can swipe to here',
        onTap: () => unawaited(shareOnWifi(context, ref, album(), title: '$albumLength photos')),
      ),
  ];
}
