// OWNER: SHR-03, SHR-04
//
// Share on Wi-Fi's screens (docs/v1.2/BUILD_PLAN.md §1C): the share sheet (QR code and link for
// browsers, who is watching, whether viewers may control playback, Stop sharing), the Nearby sheet
// (the shares on this Wi-Fi; joining asks the host), and the join prompt the host answers.

import 'dart:async';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../library/library_widgets.dart' show DovoLibrarySectionHeader;
import 'wifi_share.dart';

/// Labels of Share on Wi-Fi.
abstract final class WifiShareLabels {
  static const share = 'Share on Wi-Fi';
  static const nearby = 'Nearby on Wi-Fi';
  static const stop = 'Stop sharing';
  static const noNetwork = 'Connect to Wi-Fi to share.';
  static const howTo = 'People on this Wi-Fi can scan the code or open the link in a browser. '
      'Nearby Dovo devices find this share under Nearby on Wi-Fi. Keep Dovo open while you share.';
  static const nearbyOff = 'People on this Wi-Fi can scan the code or open the link in a browser. To let nearby '
      'Dovo devices find this share, allow Local Network for Dovo in the Settings app. Keep Dovo open while '
      'you share.';
  static const control = 'Let viewers pause and seek';
  static const controlDetail = 'Everyone watching together follows what they do';
  static const nobody = 'No one is watching yet.';
  static const looking = 'Looking for shares on this Wi-Fi…';
  static const lookingDetail = 'Ask the person sharing to open Share on Wi-Fi from the player in Dovo.';
}

/// Starts sharing [media] (unless it is already shared) and opens the share sheet.
Future<void> showWifiShareSheet(BuildContext context, WidgetRef ref, MediaRef media) async {
  final controller = ref.read(wifiShareProvider.notifier);
  final current = ref.read(wifiShareProvider);
  if (!current.active || current.media?.pathOrUri != media.pathOrUri) {
    final started = await controller.start(media);
    if (!context.mounted) return;
    if (!started) {
      DovoToast.show(context, WifiShareLabels.noNetwork, kind: DovoToastKind.error, icon: DovoIcons.networkOff);
      return;
    }
  }
  if (!context.mounted) return;
  await showDovoSheet<void>(context, title: WifiShareLabels.share, builder: (_) => const WifiShareSheet());
}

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
  Widget build(BuildContext context) {
    final share = ref.watch(wifiShareProvider);
    final controller = ref.read(wifiShareProvider.notifier);
    final link = share.link;
    if (link == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: DovoSpacing.xl),
        child: Center(child: Text(WifiShareLabels.noNetwork, style: DovoTextStyles.bodySecondary)),
      );
    }
    if (_qrFor != link) {
      _qrFor = link;
      _qr = ref.read(wifiSharePortProvider)?.qrPng(link);
    }
    return SingleChildScrollView(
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
                const SizedBox(height: DovoSpacing.md),
                FutureBuilder<Uint8List?>(
                  future: _qr,
                  builder: (context, snapshot) => SizedBox.square(
                    dimension: 184,
                    child: snapshot.data == null
                        ? const Center(child: DovoSpinner(size: 24))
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
          Padding(
            padding: const EdgeInsets.fromLTRB(DovoRowMetrics.inset, DovoSpacing.sm, DovoRowMetrics.inset, 0),
            child: Text(share.nearbyAvailable ? WifiShareLabels.howTo : WifiShareLabels.nearbyOff,
                style: DovoTextStyles.caption),
          ),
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
          const DovoLibrarySectionHeader('Watching'),
          if (share.viewers.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: DovoRowMetrics.inset),
              child: Text(WifiShareLabels.nobody, key: ValueKey('wifi-share-nobody'), style: DovoTextStyles.bodySecondary),
            )
          else
            DovoGroupedList(
              children: [
                for (final viewer in share.viewers)
                  DovoListTile(
                    key: ValueKey('wifi-share-viewer-${viewer.id}'),
                    leading: DovoIconTile(viewer.browser ? DovoIcons.network : DovoIcons.device),
                    title: viewer.name,
                    subtitle: [viewer.browser ? 'In a browser' : 'In Dovo', if (viewer.following) 'Watching together']
                        .join(' · '),
                    trailing: DovoIconButton(
                      icon: DovoIcons.personRemove,
                      tooltip: 'Remove ${viewer.name}',
                      onPressed: () => unawaited(controller.removeViewer(viewer)),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: DovoSpacing.lg),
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
      ),
    );
  }
}

/// Asks the host's person about each join request while a share is on. Mount it once under the
/// app's navigator ([navigatorContext] gives a context for the dialog).
class WifiShareJoinPrompts extends ConsumerStatefulWidget {
  const WifiShareJoinPrompts({super.key, required this.navigatorContext, required this.child});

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
    final title = ref.read(wifiShareProvider).title ?? '';
    final allow = await showDovoConfirm(
      context,
      title: '${request.name} wants to watch',
      message: title.isEmpty ? 'They join on this Wi-Fi.' : 'They watch "$title" on this Wi-Fi.',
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
            DovoSpinner(size: 24),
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
            leading: const DovoIconTile(DovoIcons.network),
            title: share.host,
            subtitle: _asking == share.id ? 'Asking ${share.host}…' : _subtitle(share),
            trailing: _asking == share.id ? const DovoSpinner(size: 18) : null,
            showChevron: _asking != share.id,
            onTap: _asking == null ? () => unawaited(_join(share)) : null,
          ),
      ],
    );
  }

  static String _subtitle(NearbyShare share) {
    final parts = <String>[if (share.title.isNotEmpty) share.title];
    if (share.duration > Duration.zero) {
      final m = share.duration.inMinutes;
      parts.add(m >= 60 ? '${m ~/ 60} h ${m % 60} min' : '$m min');
    }
    return parts.isEmpty ? 'Sharing on this Wi-Fi' : parts.join(' · ');
  }
}
