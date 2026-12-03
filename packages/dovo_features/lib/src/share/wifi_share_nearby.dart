// OWNER: SHR-09
//
// Nearby on Wi-Fi for photos, documents and sets (docs/v1.2/player/ENGINE_TODO.md §3B): what
// another Dovo shares, opened in Dovo's own viewers. One shared video keeps its own path (it plays
// and Watch together follows the host); anything else opens this screen: the items as a grid or a
// list, each opened one by one (videos stream into the player, photos open in the photo viewer
// with the set's other photos, documents in the document viewer once fetched), Play all (the
// videos in order), and Save to Dovo per item or Download all (one at a time, resumed after a
// drop, into the library).

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../library/library_actions.dart' show dovoPlayItems;
import '../library/library_widgets.dart';
import '../library/photo_viewer/photo_viewer_screen.dart' show openPhotoViewer;
import '../library/photos/photo_grid_item.dart';
import 'wifi_share.dart';
import 'wifi_share_items.dart';
import 'wifi_share_saves.dart';

/// Opens a fetched document ([path], named [name]) in the document viewer; the app root supplies
/// it (null: documents are offered for saving only).
final wifiShareOpenDocumentProvider = Provider<Future<void> Function(BuildContext context, String path, String name)?>(
  (ref) => null,
);

/// Shows the share [join] from [host]: its items to open, play and save. [onOpenPlayer] shows the
/// player after a video starts.
Future<void> openNearbyShare(BuildContext context, WifiShareJoin join, {required String host, required VoidCallback onOpenPlayer}) =>
    Navigator.of(context, rootNavigator: true).push<void>(MaterialPageRoute<void>(
      settings: const RouteSettings(name: 'nearby-share'),
      builder: (_) => NearbyShareScreen(join: join, host: host, onOpenPlayer: onOpenPlayer, openFirst: join.items.length == 1),
    ));

/// A remote video of [join] as the player's item (ephemeral LAN URL: never saved to history).
MediaRef sharedVideoRef(WifiShareJoin join, SharedItem item) {
  final url = item.url(join.base);
  final dot = item.name.lastIndexOf('.');
  return MediaRef(
    id: url,
    title: dot > 0 ? item.name.substring(0, dot) : item.name,
    pathOrUri: url,
    isRemote: true,
    duration: item.duration,
    recordHistory: false,
  );
}

/// The items of a joined share.
class NearbyShareScreen extends ConsumerStatefulWidget {
  const NearbyShareScreen({
    super.key,
    required this.join,
    required this.host,
    required this.onOpenPlayer,
    this.openFirst = false,
  });

  final WifiShareJoin join;
  final String host;
  final VoidCallback onOpenPlayer;

  /// Opens the first item at once (a share of one photo or one document).
  final bool openFirst;

  @override
  ConsumerState<NearbyShareScreen> createState() => _NearbyShareScreenState();
}

class _NearbyShareScreenState extends ConsumerState<NearbyShareScreen> {
  WifiShareFetcher? _fetcher;
  bool _list = false;

  /// The item being fetched to open, and how far it is.
  int? _opening;
  double? _openProgress;

  WifiShareJoin get join => widget.join;

  StreamSubscription<ShareSave>? _finished;

  @override
  void initState() {
    super.initState();
    final port = ref.read(wifiSharePortProvider);
    if (port != null) _fetcher = WifiShareFetcher(port, join);
    // When this share's saves are all done: one toast for the lot.
    final mine = {for (final item in join.items) ShareSavesController.keyOf(join, item)};
    final saves = ref.read(shareSavesProvider.notifier);
    _finished = saves.finished.where((s) => mine.contains(s.key)).listen((save) {
      final summary = saves.summaryOf(join, join.items);
      if (summary.running || !mounted) return;
      if (summary.failed == 0) {
        final what = summary.saved == 1 ? save.name : '${summary.saved} items';
        DovoToast.show(context, 'Saved $what to Dovo', kind: DovoToastKind.success, icon: DovoIcons.checkCircle);
      } else {
        _toast(
          save.failure == WifiShareDownloadFailure.disk
              ? "Some items couldn't be saved on this device"
              : 'Saving stopped. Is ${widget.host} still sharing? Tap ↻ to continue where it stopped',
          error: true,
        );
      }
    });
    if (widget.openFirst) WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_open(join.items.first)));
  }

  @override
  void dispose() {
    unawaited(_finished?.cancel());
    unawaited(_fetcher?.dispose());
    super.dispose();
  }

  List<SharedItem> _ofKind(SharedKind kind) => [for (final i in join.items) if (i.kind == kind) i];

  void _toast(String text, {bool error = false}) {
    if (!mounted) return;
    DovoToast.show(context, text, kind: error ? DovoToastKind.error : DovoToastKind.info, icon: error ? DovoIcons.error : DovoIcons.network);
  }

  Future<void> _open(SharedItem item) async {
    if (_opening != null) return;
    switch (item.kind) {
      case SharedKind.video:
        dovoPlayItems(ref, [sharedVideoRef(join, item)]);
        widget.onOpenPlayer();
      case SharedKind.photo:
        await _openPhotos(item);
      case SharedKind.document:
        await _openDocument(item);
    }
  }

  void _playAll() {
    final videos = _ofKind(SharedKind.video);
    if (videos.isEmpty) return;
    dovoPlayItems(ref, [for (final v in videos) sharedVideoRef(join, v)]);
    widget.onOpenPlayer();
  }

  /// Fetches the set's photos (the tapped one first) and opens the viewer on [item].
  Future<void> _openPhotos(SharedItem item) async {
    final fetcher = _fetcher;
    if (fetcher == null) return;
    final photos = _ofKind(SharedKind.photo);
    final total = photos.fold<int>(0, (t, p) => t + math.max(1, p.sizeBytes));
    var done = 0;
    setState(() {
      _opening = item.index;
      _openProgress = 0;
    });
    final paths = <int, String>{};
    for (final photo in [item, ...photos.where((p) => p.index != item.index)]) {
      final path = await fetcher.fetch(photo, onProgress: (received, _) {
        if (mounted) setState(() => _openProgress = (done + received) / total);
      });
      done += math.max(1, photo.sizeBytes);
      if (!mounted) return;
      if (path != null) paths[photo.index] = path;
      if (photo.index == item.index && path == null) break;
    }
    if (!mounted) return;
    setState(() => _opening = null);
    if (!paths.containsKey(item.index)) return _toast("The photo couldn't be opened. Is ${widget.host} still sharing?", error: true);
    final now = DateTime.now();
    final grid = [
      for (final photo in photos)
        if (paths[photo.index] case final path?)
          PhotoGridItem(
            id: ItemId.opaque(path),
            origin: PhotoOrigin.desktop,
            name: photo.name,
            date: now,
            modifiedAt: now,
            thumbSource: path,
            sizeBytes: photo.sizeBytes,
            media: PhotoMediaItem(
              id: ItemId.opaque(path),
              uri: path,
              name: photo.name,
              modifiedAt: now,
              mimeType: photo.mime,
              sizeBytes: photo.sizeBytes,
              width: 0,
              height: 0,
            ),
          ),
    ];
    final start = grid.indexWhere((p) => p.thumbSource == paths[item.index]);
    await openPhotoViewer(context, grid, math.max(0, start));
  }

  Future<void> _openDocument(SharedItem item) async {
    final fetcher = _fetcher;
    final open = ref.read(wifiShareOpenDocumentProvider);
    if (fetcher == null) return;
    if (open == null) {
      ref.read(shareSavesProvider.notifier).save(join, [item]);
      return _toast('Saving ${item.name} to Dovo');
    }
    setState(() {
      _opening = item.index;
      _openProgress = 0;
    });
    final path = await fetcher.fetch(item, onProgress: (received, total) {
      final size = total ?? item.sizeBytes;
      if (mounted && size > 0) setState(() => _openProgress = received / size);
    });
    if (!mounted) return;
    setState(() => _opening = null);
    if (path == null) return _toast("The document couldn't be opened. Is ${widget.host} still sharing?", error: true);
    await open(context, path, item.name);
  }

  @override
  Widget build(BuildContext context) {
    final saves = ref.watch(shareSavesProvider);
    final controller = ref.read(shareSavesProvider.notifier);
    final summary = controller.summaryOf(join, join.items);
    final videos = _ofKind(SharedKind.video).length;
    final title = join.title.isEmpty ? widget.host : join.title;
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: title,
          subtitle: '${wifiShareSummary(join.items.map((i) => i.kind))} · From ${widget.host}',
          onBack: () => Navigator.of(context).maybePop(),
          actions: [
            DovoIconButton(
              key: const ValueKey('nearby-share-layout'),
              icon: _list ? DovoIcons.grid : DovoIcons.contents,
              tooltip: _list ? 'Show as a grid' : 'Show as a list',
              onPressed: () => setState(() => _list = !_list),
            ),
          ],
        ),
        body: LayoutBuilder(builder: (context, constraints) {
          final insets = DovoSpacing.pageInsets(constraints.maxWidth);
          final width = constraints.maxWidth - insets.horizontal;
          return DovoFrameScrollView(
            padding: insets.copyWith(top: dovoInnerTopInset, bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl),
            children: [
              _actions(summary, videos: videos),
              const SizedBox(height: DovoSpacing.md),
              if (_list)
                DovoGroupedList(children: [for (final item in join.items) _row(item, saves[ShareSavesController.keyOf(join, item)])])
              else
                _grid(width, saves),
            ],
          );
        }),
      ),
    );
  }

  Widget _actions(ShareSavesSummary summary, {required int videos}) {
    final controller = ref.read(shareSavesProvider.notifier);
    final allSaved = summary.total == join.items.length && summary.saved == summary.total;
    final saving = summary.running;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: DovoSpacing.sm,
          runSpacing: DovoSpacing.sm,
          children: [
            if (videos > 0)
              DovoButton.secondary(
                key: const ValueKey('nearby-share-play-all'),
                label: videos == 1 ? 'Play' : 'Play all',
                icon: DovoIcons.play,
                onPressed: _playAll,
              ),
            DovoButton.primary(
              key: const ValueKey('nearby-share-save-all'),
              label: allSaved
                  ? 'Saved to Dovo'
                  : saving
                      ? 'Saving ${summary.saved + 1} of ${summary.total}'
                      : join.items.length == 1
                          ? 'Save to Dovo'
                          : 'Download all',
              icon: allSaved ? DovoIcons.checkCircle : DovoIcons.download,
              onPressed: allSaved || saving ? null : () => controller.save(join, join.items),
            ),
          ],
        ),
        if (saving) ...[
          const SizedBox(height: DovoSpacing.sm),
          DovoProgressBar(value: summary.fraction, height: 4, semanticLabel: 'Saving to Dovo'),
        ],
      ],
    );
  }

  Widget _grid(double width, Map<String, ShareSave> saves) {
    const gap = DovoSpacing.sm;
    final columns = math.max(2, ((width + gap) / (150 + gap)).floor());
    final tile = (width - gap * (columns - 1)) / columns;
    return Wrap(
      spacing: gap,
      runSpacing: DovoSpacing.md,
      children: [
        for (final item in join.items)
          SizedBox(width: tile, child: _tile(item, saves[ShareSavesController.keyOf(join, item)])),
      ],
    );
  }

  Widget _tile(SharedItem item, ShareSave? save) {
    return DovoPressable(
      key: ValueKey('nearby-item-${item.index}'),
      borderRadius: DovoRadius.mediaAll,
      semanticLabel: item.name,
      onTap: () => unawaited(_open(item)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: ClipRRect(
              borderRadius: DovoRadius.mediaAll,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _Preview(join: join, item: item),
                  if (item.kind == SharedKind.video && item.duration > Duration.zero)
                    Positioned(right: DovoSpacing.xs, bottom: DovoSpacing.xs, child: _Badge(_duration(item.duration))),
                  if (_opening == item.index) _Opening(progress: _openProgress),
                ],
              ),
            ),
          ),
          const SizedBox(height: DovoSpacing.xs),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.label),
                    Text(_meta(item, save), maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
                  ],
                ),
              ),
              _SaveButton(join: join, item: item, save: save),
            ],
          ),
        ],
      ),
    );
  }

  Widget _row(SharedItem item, ShareSave? save) {
    return DovoListTile(
      key: ValueKey('nearby-item-${item.index}'),
      leading: SizedBox.square(
        dimension: 44,
        child: ClipRRect(
          borderRadius: DovoRadius.thumbAll,
          child: Stack(fit: StackFit.expand, children: [
            _Preview(join: join, item: item),
            if (_opening == item.index) _Opening(progress: _openProgress),
          ]),
        ),
      ),
      title: item.name,
      subtitle: _meta(item, save),
      trailing: _SaveButton(join: join, item: item, save: save),
      onTap: () => unawaited(_open(item)),
    );
  }

  static String _meta(SharedItem item, ShareSave? save) {
    if (save != null) {
      switch (save.status) {
        case ShareSaveStatus.queued:
          return 'Waiting to save';
        case ShareSaveStatus.saving:
          final f = save.fraction;
          return f == null ? 'Saving…' : 'Saving · ${(f * 100).round()} %';
        case ShareSaveStatus.waiting:
          return 'Waiting for the sharing phone · continues by itself';
        case ShareSaveStatus.importing:
          return 'Adding to Dovo…';
        case ShareSaveStatus.saved:
          return 'Saved to Dovo';
        case ShareSaveStatus.failed:
          return "Couldn't save · tap ↻ to try again";
      }
    }
    final parts = <String>[
      if (item.kind == SharedKind.video && item.duration > Duration.zero) _duration(item.duration) else _ext(item.name),
      if (item.sizeBytes > 0) formatShareSize(item.sizeBytes),
    ];
    return parts.where((p) => p.isNotEmpty).join(' · ');
  }

  static String _ext(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 && dot < name.length - 1 ? name.substring(dot + 1).toUpperCase() : '';
  }

  static String _duration(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60, s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
  }
}

/// "820 KB", "12.4 MB", "1.2 GB".
String formatShareSize(int bytes) {
  if (bytes >= 1000000000) return '${(bytes / 1e9).toStringAsFixed(1)} GB';
  if (bytes >= 1000000) return '${(bytes / 1e6).toStringAsFixed(1)} MB';
  if (bytes >= 1000) return '${(bytes / 1e3).round()} KB';
  return '$bytes B';
}

/// An item's preview from the host, or its kind's icon.
class _Preview extends StatelessWidget {
  const _Preview({required this.join, required this.item});

  final WifiShareJoin join;
  final SharedItem item;

  @override
  Widget build(BuildContext context) {
    final icon = ColoredBox(
      color: DovoColors.surfaceElevated,
      child: Center(
        child: DovoIcon(
          switch (item.kind) {
            SharedKind.video => DovoIcons.video,
            SharedKind.photo => DovoIcons.photo,
            SharedKind.document => item.name.toLowerCase().endsWith('.pdf') ? DovoIcons.pdf : DovoIcons.document,
          },
          size: 24,
          color: DovoColors.textMuted,
        ),
      ),
    );
    final url = item.thumbUrl(join.base);
    if (url == null) return icon;
    return Image.network(
      url,
      fit: BoxFit.cover,
      cacheWidth: 480,
      gaplessPlayback: true,
      errorBuilder: (_, __, ___) => icon,
      loadingBuilder: (_, child, progress) => progress == null ? child : icon,
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: const BoxDecoration(color: DovoColors.overlayDark, borderRadius: DovoRadius.xsAll),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs, vertical: 1),
          child: Text(text, style: DovoTextStyles.caption.copyWith(color: DovoColors.textPrimary)),
        ),
      );
}

/// Over a preview while its item is fetched to open.
class _Opening extends StatelessWidget {
  const _Opening({this.progress});

  final double? progress;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: DovoColors.overlayDark,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(DovoSpacing.sm),
            child: DovoProgressBar(value: progress, height: 4, semanticLabel: 'Opening'),
          ),
        ),
      );
}

/// Save to Dovo for one item: the button, its progress (tap stops it), saved, or try again.
class _SaveButton extends ConsumerWidget {
  const _SaveButton({required this.join, required this.item, required this.save});

  final WifiShareJoin join;
  final SharedItem item;
  final ShareSave? save;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(shareSavesProvider.notifier);
    final save = this.save;
    return switch (save?.status) {
      null => DovoIconButton(
          key: ValueKey('nearby-save-${item.index}'),
          icon: DovoIcons.download,
          tooltip: 'Save to Dovo',
          semanticLabel: 'Save ${item.name} to Dovo',
          onPressed: () => controller.save(join, [item]),
        ),
      ShareSaveStatus.saved => const SizedBox.square(
          dimension: 40,
          child: Center(child: DovoIcon(DovoIcons.checkCircle, size: 20, color: DovoColors.textSecondary)),
        ),
      ShareSaveStatus.failed => DovoIconButton(
          key: ValueKey('nearby-retry-${item.index}'),
          icon: DovoIcons.refresh,
          tooltip: 'Try again',
          onPressed: () => controller.save(join, [item]),
        ),
      _ => DovoIconButton(
          key: ValueKey('nearby-stop-${item.index}'),
          icon: DovoIcons.close,
          tooltip: 'Stop saving',
          onPressed: () => controller.cancel(save!.key),
        ),
    };
  }
}
