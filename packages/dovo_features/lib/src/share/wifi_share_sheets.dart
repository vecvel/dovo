// OWNER: SHR-03, SHR-04, SHR-09
//
// Share on Wi-Fi's screens (docs/v1.2/BUILD_PLAN.md §1C, ENGINE_TODO §3B): the share sheet (QR
// code and link for browsers, what is shared, who is connected, whether viewers may control
// playback of a shared video, Stop sharing), the Nearby sheet (the shares on this Wi-Fi; joining
// asks the host), and the join prompt the host answers. Entry points: the player's ⋯ menu
// ([showWifiShareSheet]), the photo viewer's and document viewer's menus and the Home's
// multi-select bar ([shareOnWifi]).

import 'dart:async';

import 'package:dovo_data/domain.dart';
import 'package:dovo_library/core.dart' show MediaItem;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../library/thumbs/local_file_thumb_tile.dart';
import 'wifi_share.dart';
import 'wifi_share_items.dart';

/// Labels of Share on Wi-Fi.
abstract final class WifiShareLabels {
  static const share = 'Share on Wi-Fi';
  static const activeSharing = 'Sharing on Wi-Fi';
  static const nearby = 'Nearby on Wi-Fi';
  static const stop = 'Stop sharing';
  static const noNetwork = 'Connect to Wi-Fi to share.';
  static const howTo = 'People on this Wi-Fi can scan the code or open the link in a browser. '
      'Nearby Dovo devices find this share under Nearby on Wi-Fi.';
  static const nearbyOff = 'People on this Wi-Fi can scan the code or open the link in a browser. To let nearby '
      'Dovo devices find this share, allow Local Network for Dovo in the Settings app.';

  /// What happens when Dovo leaves the screen: iOS lets it run on only while sound plays.
  static const awayFiles = 'If you leave Dovo or lock the phone, sharing pauses after about half a minute '
      'and carries on when you come back.';
  static const awayVideo = 'While the video plays here, sharing keeps going with the phone locked or in '
      'another app. Paused, it stops after about half a minute and carries on when you come back.';
  static const control = 'Let viewers pause and seek';
  static const controlDetail = 'Everyone watching together follows what they do';
  static const nobody = 'No one is watching yet.';
  static const nobodyConnected = 'No one has opened it yet.';
  static const looking = 'Looking for shares on this Wi-Fi…';
  static const lookingDetail = 'Ask the person sharing to choose Share on Wi-Fi in Dovo.';
  static const nothing = "These items aren't on this device, so they can't be shared.";
}

bool _wifiShareSheetOpening = false;
bool _wifiShareSheetOpen = false;

/// Opens [WifiShareSheet] unless a share sheet is already open, preventing stacked duplicates.
Future<void> openActiveWifiShareSheet(BuildContext context) async {
  if (_wifiShareSheetOpening || _wifiShareSheetOpen || !context.mounted) return;
  _wifiShareSheetOpening = true;
  try {
    await showDovoSheet<void>(context, title: WifiShareLabels.share, isScrollControlled: false, builder: (_) => const WifiShareSheet());
  } finally {
    _wifiShareSheetOpening = false;
  }
}

/// Starts sharing [media] from the player (unless it is already shared) and opens the share sheet.
Future<void> showWifiShareSheet(BuildContext context, WidgetRef ref, MediaRef media) async {
  final current = ref.read(wifiShareProvider);
  if (!current.active || current.media?.pathOrUri != media.pathOrUri) {
    final started = await ref.read(wifiShareProvider.notifier).start(media);
    // Null: stopped, or another start took over (it opens the sheet).
    if (started == null || !context.mounted) return;
    if (!started) return _noNetwork(context);
  }
  await openActiveWifiShareSheet(context);
}

/// Shares [items] (a photo, an album, a document, a selection; in this order) as one share and
/// opens the share sheet. [title] names the share (default: one item's name, else what it holds).
Future<void> shareOnWifi(BuildContext context, WidgetRef ref, List<MediaItem> items, {String? title}) async {
  if (items.isEmpty) return;
  final keys = wifiShareSourceKeysOf(items);
  final current = ref.read(wifiShareProvider);
  if (current.active && !current.watchTogether && current.matchesSources(keys)) {
    await openActiveWifiShareSheet(context);
    return;
  }
  final resolved = await resolveWifiShareItemsWith(ref, items);
  if (!context.mounted) return;
  if (resolved.items.isEmpty) {
    DovoToast.show(context, WifiShareLabels.nothing, kind: DovoToastKind.error, icon: DovoIcons.networkOff);
    return;
  }
  final started = await ref.read(wifiShareProvider.notifier).startItems(
        resolved.items,
        title: title,
        scratch: resolved.scratch,
        sourceKeys: keys,
      );
  if (started == null || !context.mounted) return;
  if (!started) return _noNetwork(context);
  if (resolved.skipped > 0) {
    final n = resolved.skipped;
    DovoToast.show(context, n == 1 ? "1 item isn't shared: it isn't on this device or is audio" : "$n items aren't shared: they aren't on this device or are audio",
        icon: DovoIcons.info);
  }
  await openActiveWifiShareSheet(context);
}

void _noNetwork(BuildContext context) =>
    DovoToast.show(context, WifiShareLabels.noNetwork, kind: DovoToastKind.error, icon: DovoIcons.networkOff);

/// The share sheet (shown while a share is on).
class WifiShareSheet extends ConsumerStatefulWidget {
  const WifiShareSheet({super.key});

  @override
  ConsumerState<WifiShareSheet> createState() => _WifiShareSheetState();
}

class _WifiShareSheetState extends ConsumerState<WifiShareSheet> {
  Future<Uint8List?>? _qr;
  String? _qrFor;

  @override
  void initState() {
    super.initState();
    _wifiShareSheetOpen = true;
  }

  @override
  void dispose() {
    _wifiShareSheetOpen = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final share = ref.watch(wifiShareProvider);
    final controller = ref.read(wifiShareProvider.notifier);
    final link = share.link;
    if (link == null) {
      return const DovoSheetBody(
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: DovoSpacing.xl),
          child: Center(child: Text(WifiShareLabels.noNetwork, style: DovoTextStyles.bodySecondary)),
        ),
      );
    }
    if (_qrFor != link) {
      _qrFor = link;
      _qr = ref.read(wifiSharePortProvider)?.qrPng(link);
    }
    // The share scrolls; Stop sharing stays pinned under it (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        DovoButton.destructive(
          key: const ValueKey('wifi-share-stop'),
          label: WifiShareLabels.stop,
          icon: DovoIcons.stop,
          expand: true,
          onPressed: () {
            unawaited(controller.stop());
            Navigator.of(context).maybePop();
          },
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DovoSurface(
            color: DovoColors.surface,
            padding: const EdgeInsets.all(DovoRowMetrics.inset),
            child: Column(
              children: [
                Text(share.title ?? '', maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center,
                    style: DovoTextStyles.headline),
                if (!share.watchTogether &&
                    share.items.isNotEmpty &&
                    wifiShareSummary(share.items.map((i) => i.kind)) != share.title)
                  Text(wifiShareSummary(share.items.map((i) => i.kind)),
                      key: const ValueKey('wifi-share-summary'), textAlign: TextAlign.center, style: DovoTextStyles.caption),
                const SizedBox(height: DovoSpacing.md),
                FutureBuilder<Uint8List?>(
                  future: _qr,
                  builder: (context, snapshot) => SizedBox.square(
                    dimension: 184,
                    child: snapshot.data == null
                        ? const Center(child: DovoSpinner(size: DovoIconSizes.xxl))
                        : ClipRRect(
                            borderRadius: DovoRadius.smAll,
                            child: Image.memory(snapshot.data!, key: const ValueKey('wifi-share-qr'),
                                filterQuality: FilterQuality.none, semanticLabel: 'QR code of the share link'),
                          ),
                  ),
                ),
                const SizedBox(height: DovoSpacing.md),
                SelectableText(link, textAlign: TextAlign.center, style: DovoTextStyles.caption),
                const SizedBox(height: DovoSpacing.sm),
                DovoButton.secondary(
                  key: const ValueKey('wifi-share-copy'),
                  label: 'Copy link',
                  icon: DovoIcons.copy,
                  size: DovoButtonSize.sm,
                  onPressed: () {
                    unawaited(Clipboard.setData(ClipboardData(text: link)));
                    DovoToast.show(context, 'Link copied', icon: DovoIcons.copy);
                  },
                ),
              ],
            ),
          ),
          // Notes line up with the card and the section titles (the sheet's content edge).
          Padding(
            padding: const EdgeInsets.only(top: DovoSpacing.sm),
            child: Text(
                '${share.nearbyAvailable ? WifiShareLabels.howTo : WifiShareLabels.nearbyOff} '
                '${share.watchTogether ? WifiShareLabels.awayVideo : WifiShareLabels.awayFiles}',
                style: DovoTextStyles.caption),
          ),
          if (share.watchTogether) ...[
            const SizedBox(height: DovoSpacing.md),
            DovoGroupedList(
              children: [
                DovoSwitchRow(
                  key: const ValueKey('wifi-share-control'),
                  title: WifiShareLabels.control,
                  subtitle: WifiShareLabels.controlDetail,
                  value: share.viewerControl,
                  onChanged: (on) => unawaited(controller.setViewerControl(on)),
                ),
              ],
            ),
          ],
          DovoLibrarySectionHeader('Shared files (${share.items.length})'),
          DovoGroupedList(
            children: [
              for (final item in share.items)
                DovoListTile(
                  key: ValueKey('wifi-share-item-${item.path}'),
                  dense: true,
                  leading: switch (item.kind) {
                    // A frame of the video, the photo itself; the icon while it loads.
                    SharedKind.video => LocalFileThumbTile(pathOrUri: item.path, icon: DovoIcons.video),
                    SharedKind.photo => LocalFileThumbTile(pathOrUri: item.path, icon: DovoIcons.photo),
                    SharedKind.document => const DovoIconTile(DovoIcons.document),
                  },
                  title: item.name,
                  subtitle: switch (item.kind) {
                    SharedKind.video when item.duration > Duration.zero => 'Video · ${_shareDuration(item.duration)}',
                    SharedKind.video => 'Video',
                    SharedKind.photo => 'Photo',
                    SharedKind.document => 'Document',
                  },
                ),
            ],
          ),
          DovoLibrarySectionHeader(share.watchTogether ? 'Watching' : 'Connected'),
          if (share.viewers.isEmpty)
            Text(share.watchTogether ? WifiShareLabels.nobody : WifiShareLabels.nobodyConnected,
                key: const ValueKey('wifi-share-nobody'), style: DovoTextStyles.bodySecondary)
          else
            DovoGroupedList(
              children: [
                for (final viewer in share.viewers)
                  DovoListTile(
                    key: ValueKey('wifi-share-viewer-${viewer.id}'),
                    leading: DovoIconTile(viewer.browser ? DovoIcons.network : DovoIcons.device),
                    title: viewer.name,
                    subtitle: [viewer.browser ? 'In a browser' : 'In Dovo', if (viewer.following && share.watchTogether) 'Watching together']
                        .join(' · '),
                    trailing: DovoIconButton(
                      icon: DovoIcons.personRemove,
                      tooltip: 'Remove ${viewer.name}',
                      onPressed: () => unawaited(controller.removeViewer(viewer)),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Asks the host's person about each join request while a share is on. Mount it once under the
/// app's navigator ([navigatorContext] gives a context for the confirmation dialog).
class WifiShareJoinPrompts extends ConsumerStatefulWidget {
  const WifiShareJoinPrompts({
    super.key,
    required this.navigatorContext,
    required this.child,
  });

  final BuildContext? Function() navigatorContext;
  final Widget child;

  @override
  ConsumerState<WifiShareJoinPrompts> createState() => _WifiShareJoinPromptsState();
}

class _WifiShareJoinPromptsState extends ConsumerState<WifiShareJoinPrompts> {
  StreamSubscription<ShareJoinRequest>? _requests;
  StreamSubscription<String>? _expired;
  final Map<String, NavigatorState> _open = {};

  @override
  void initState() {
    super.initState();
    final controller = ref.read(wifiShareProvider.notifier);
    _requests = controller.joinRequests.listen(_ask);
    _expired = controller.expiredRequests.listen((id) => _open.remove(id)?.maybePop());
  }

  Future<void> _ask(ShareJoinRequest request) async {
    final context = widget.navigatorContext();
    if (context == null || !context.mounted) return;
    _open[request.id] = Navigator.of(context);
    final share = ref.read(wifiShareProvider);
    final title = share.title ?? '';
    final allow = await showDovoConfirm(
      context,
      title: share.watchTogether ? '${request.name} wants to watch' : '${request.name} wants to open your share',
      message: title.isEmpty
          ? 'They join on this Wi-Fi.'
          : share.watchTogether
              ? 'They watch "$title" on this Wi-Fi.'
              : 'They see "$title" on this Wi-Fi and can save it.',
      confirmLabel: 'Allow',
      cancelLabel: 'Decline',
      icon: DovoIcons.network,
    );
    if (_open.remove(request.id) == null) return; // expired meanwhile
    await ref.read(wifiShareProvider.notifier).answer(request, allow: allow);
  }

  @override
  void dispose() {
    unawaited(_requests?.cancel());
    unawaited(_expired?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

String _shareDuration(Duration d) {
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

/// The result of joining from the Nearby sheet.
typedef NearbyJoin = ({WifiShareJoin join, String host});

/// The Nearby sheet; returns the joined share, or null.
Future<NearbyJoin?> showNearbySharesSheet(BuildContext context) =>
    showDovoSheet<NearbyJoin>(context, title: WifiShareLabels.nearby, builder: (_) => const NearbySharesSheet());

/// The shares on this Wi-Fi; tapping one asks its host.
class NearbySharesSheet extends ConsumerStatefulWidget {
  const NearbySharesSheet({super.key});

  @override
  ConsumerState<NearbySharesSheet> createState() => _NearbySharesSheetState();
}

class _NearbySharesSheetState extends ConsumerState<NearbySharesSheet> {
  String? _asking;

  Future<void> _join(NearbyShare share) async {
    final port = ref.read(wifiSharePortProvider);
    if (port == null || _asking != null) return;
    setState(() => _asking = share.id);
    final join = await port.join(share.id, name: ref.read(wifiShareDeviceNameProvider));
    if (!mounted) return;
    setState(() => _asking = null);
    if (join == null) {
      DovoToast.show(context, "${share.host} didn't let you join, or didn't answer.", kind: DovoToastKind.error,
          icon: DovoIcons.network);
      return;
    }
    Navigator.of(context).pop<NearbyJoin>((join: join, host: share.host));
  }

  @override
  Widget build(BuildContext context) {
    final shares = ref.watch(nearbySharesProvider);
    if (shares.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: DovoSpacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DovoSpinner(size: DovoIconSizes.xxl),
            SizedBox(height: DovoSpacing.md),
            Text(WifiShareLabels.looking, key: ValueKey('nearby-looking'), style: DovoTextStyles.body),
            SizedBox(height: DovoSpacing.xs),
            Text(WifiShareLabels.lookingDetail, textAlign: TextAlign.center, style: DovoTextStyles.caption),
          ],
        ),
      );
    }
    return DovoGroupedList(
      children: [
        for (final share in shares)
          DovoListTile(
            key: ValueKey('nearby-share-${share.id}'),
            leading: DovoIconTile(switch (share.kind) {
              SharedKind.video => DovoIcons.video,
              SharedKind.photo => DovoIcons.photo,
              SharedKind.document => DovoIcons.document,
              null => DovoIcons.network,
            }),
            title: share.host,
            subtitle: _asking == share.id ? 'Asking ${share.host}…' : _subtitle(share),
            trailing: _asking == share.id ? const DovoSpinner(size: DovoIconSizes.md) : null,
            showChevron: _asking != share.id,
            onTap: _asking == null ? () => unawaited(_join(share)) : null,
          ),
      ],
    );
  }

  static String _subtitle(NearbyShare share) {
    final parts = <String>[if (share.title.isNotEmpty) share.title];
    if (share.kind == null && share.count > 1) parts.add('${share.count} items');
    if (share.kind == SharedKind.video && share.duration > Duration.zero) {
      final m = share.duration.inMinutes;
      parts.add(m >= 60 ? '${m ~/ 60} h ${m % 60} min' : '$m min');
    }
    return parts.isEmpty ? 'Sharing on this Wi-Fi' : parts.join(' · ');
  }
}
