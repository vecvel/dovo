import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_domain/danaview_domain.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../controllers/providers.dart';
import '../flags.dart';
import '../library/home/home_tabs.dart' show HomeTab;
import '../library/library_controller.dart';
import '../library/library_format.dart';
import '../library/library_providers.dart';
import '../library/library_widgets.dart';
import 'media_tool_format.dart';
import 'media_tool_widgets.dart';
import 'storage_inventory.dart';
import 'storage_usage.dart';

export 'storage_inventory.dart'
    show
        LibraryInventory,
        StorageInventory,
        StorageInventoryService,
        StorageLibraryType,
        storageInventoryServiceProvider,
        storageSignatureStoreProvider;
export 'storage_usage.dart'
    show
        CacheClearResult,
        FolderUsage,
        StorageClearAction,
        StorageClearOutcome,
        StorageContributor,
        StorageContributorUsage,
        StorageGroup,
        StorageOpenAction,
        StorageUsage,
        StorageUsageService,
        storageContributorsProvider,
        storageUsageServiceProvider;

/// Storage & history: everything Danaview keeps on this device, grouped as Library, Caches, Editor
/// and Privacy data, with a total and a split bar at the top.
///
/// Library files are never deleted from here: each type offers Manage, which opens its library tab
/// ([onOpenLibraryTab]), and only Recently deleted can be emptied. Caches and history are cleared
/// after a confirmation. Photos, documents, other files, Recently deleted, thumbnails, recent files
/// and saved signatures appear with DANAVIEW_FILES_HOME; storage kept by other packages (the video
/// editor, the speech model) comes in through [storageContributorsProvider] (ARCH §17.10).
///
/// Sizes are measured off the UI isolate, kept for the next visit and measured again whenever the
/// screen comes back into view.
class DanaviewStorageScreen extends ConsumerStatefulWidget {
  const DanaviewStorageScreen({super.key, required this.onBack, this.onOpenLibraryTab});

  final VoidCallback onBack;

  /// Opens the Home's library tab for a type ("Manage"); null hides Manage.
  final ValueChanged<HomeTab>? onOpenLibraryTab;

  @override
  ConsumerState<DanaviewStorageScreen> createState() => _DanaviewStorageScreenState();
}

/// The last figures, shown at once on the next visit while they are measured again.
@immutable
class _StorageCache {
  const _StorageCache({this.usage, this.inventory, this.contributors = const {}});

  final StorageUsage? usage;
  final StorageInventory? inventory;
  final Map<String, StorageContributorUsage> contributors;
}

final _storageCacheProvider = StateProvider<_StorageCache>((ref) => const _StorageCache());

/// One row of the screen.
class _Row {
  const _Row({
    required this.id,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.bytes = 0,
    this.measuring = false,
    this.actionLabel,
    this.onAction,
    this.onTap,
    this.spokenAction,
  });

  final String id;
  final IconData icon;
  final String title;
  final String subtitle;

  /// Counted in the total and the split bar.
  final int bytes;
  final bool measuring;

  /// `Clear`, `Empty`, `Manage`, `Delete`; null shows no action.
  final String? actionLabel;

  /// Null shows the action disabled.
  final VoidCallback? onAction;

  /// Tapping the row itself (contributors that open a screen).
  final VoidCallback? onTap;

  /// Spoken after the row when it opens a screen.
  final String? spokenAction;
}

class _DanaviewStorageScreenState extends ConsumerState<DanaviewStorageScreen> {
  StorageUsage? _usage;
  StorageInventory? _inventory;
  bool _measuring = true;
  bool _busy = false;

  /// Bumped by every measurement so a slow, superseded one can't replace a newer result.
  int _token = 0;

  List<StorageContributor> _contributors = const [];
  final Map<String, StreamSubscription<StorageContributorUsage>> _subscriptions = {};
  final Map<String, StorageContributorUsage> _contributorUsage = {};
  final Set<String> _contributorFailed = {};

  @override
  void initState() {
    super.initState();
    final cached = ref.read(_storageCacheProvider);
    _usage = cached.usage;
    _inventory = cached.inventory;
    _contributorUsage.addAll(cached.contributors);
    _measure();
    ref.listenManual<List<StorageContributor>>(
      storageContributorsProvider,
      (_, next) => _watchContributors(next),
      fireImmediately: true,
    );
  }

  @override
  void dispose() {
    _cancelContributors();
    super.dispose();
  }

  bool get _filesHome => FeatureFlags.filesHomeEnabled;

  void _remember() {
    ref.read(_storageCacheProvider.notifier).state =
        _StorageCache(usage: _usage, inventory: _inventory, contributors: Map.of(_contributorUsage));
  }

  void _cancelContributors() {
    for (final subscription in _subscriptions.values) {
      subscription.cancel();
    }
    _subscriptions.clear();
  }

  /// (Re)starts measuring every contributor; the last figures stay on screen meanwhile.
  void _watchContributors(List<StorageContributor> contributors) {
    _cancelContributors();
    _contributors = contributors;
    final ids = {for (final contributor in contributors) contributor.id};
    _contributorUsage.removeWhere((id, _) => !ids.contains(id));
    _contributorFailed.removeWhere((id) => !ids.contains(id));
    for (final contributor in contributors) {
      _subscriptions[contributor.id] = contributor.watchUsage().listen(
        (usage) {
          if (!mounted) return;
          setState(() {
            _contributorUsage[contributor.id] = usage;
            _contributorFailed.remove(contributor.id);
          });
          _remember();
        },
        onError: (Object e) {
          debugPrint('[Storage] Measuring ${contributor.id} failed: $e');
          if (mounted) setState(() => _contributorFailed.add(contributor.id));
        },
      );
    }
  }

  Future<void> _measure() async {
    final token = ++_token;
    if (!_measuring) setState(() => _measuring = true);
    Future<T?> attempt<T>(Future<T> Function() run, String what) async {
      try {
        return await run();
      } catch (e) {
        debugPrint('[Storage] Measuring $what failed: $e');
        return null;
      }
    }

    final (usage, inventory) = await (
      attempt(() => ref.read(storageUsageServiceProvider).measure(), 'the app folders'),
      attempt(() => ref.read(storageInventoryServiceProvider).measure(), 'the library'),
    ).wait;
    if (!mounted || token != _token) return;
    setState(() {
      _usage = usage ?? _usage;
      _inventory = inventory ?? _inventory;
      _measuring = false;
    });
    _remember();
  }

  Future<void> _refresh() async {
    _watchContributors(_contributors);
    await ref.read(libraryControllerProvider.notifier).refresh();
    await _measure();
  }

  /// History and playlist items, each once: the videos whose resume points the app can list.
  List<MediaRef> _knownMedia(LibraryState library) {
    final controller = ref.read(libraryControllerProvider.notifier);
    final seen = <String>{};
    return [
      for (final media in [
        for (final item in library.recent) item.media,
        for (final playlist in library.playlists) ...controller.playlistItems(playlist.name),
      ])
        if (seen.add(media.id)) media,
    ];
  }

  /// Runs one clean-up at a time and reports how it went.
  Future<void> _run(Future<String> Function() action, {required String failure}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final message = await action();
      if (mounted) {
        DanaviewToast.show(context, message, kind: DanaviewToastKind.success, icon: DanaviewIcons.checkCircle);
      }
    } on _ClearBlocked catch (blocked) {
      if (mounted) DanaviewToast.show(context, blocked.reason, icon: DanaviewIcons.info);
    } catch (e) {
      debugPrint('[Storage] $failure: $e');
      if (mounted) {
        DanaviewToast.show(context, failure, kind: DanaviewToastKind.error, icon: DanaviewIcons.error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Asks first; runs [action] only after the confirm button.
  Future<void> _confirmThen({
    required String title,
    required String message,
    required IconData icon,
    String confirmLabel = 'Clear',
    bool destructive = true,
    required String failure,
    required Future<String> Function() action,
  }) async {
    final confirmed = await showDanaviewConfirm(
      context,
      title: title,
      message: message,
      confirmLabel: confirmLabel,
      destructive: destructive,
      icon: icon,
    );
    if (!confirmed || !mounted) return;
    await _run(action, failure: failure);
  }

  String _freed(int bytes, String fallback) => bytes > 0 ? 'Freed ${formatDataSize(bytes)}' : fallback;

  Future<void> _clearHistory(int count) => _confirmThen(
        title: 'Clear watch history',
        message: 'Continue watching and the resume points of ${formatCount(count, 'video')} will be cleared. '
            'Your videos, playlists and folders stay.',
        icon: DanaviewIcons.history,
        failure: "Couldn't clear the watch history.",
        action: () async {
          await ref.read(libraryControllerProvider.notifier).clearHistory();
          return 'Watch history cleared';
        },
      );

  Future<void> _clearResumePoints(List<MediaRef> media) => _confirmThen(
        title: 'Clear resume points',
        message: '${formatCount(media.length, 'video')} will start from the beginning next time. '
            'Your watch history stays.',
        icon: DanaviewIcons.clock,
        failure: "Couldn't clear the resume points.",
        action: () async {
          final session = ref.read(sessionRepositoryProvider);
          for (final item in media) {
            await session.clearResumePosition(item.id);
          }
          await ref.read(libraryControllerProvider.notifier).refresh();
          return 'Resume points cleared';
        },
      );

  Future<void> _clearCache() => _confirmThen(
        title: 'Clear temporary files',
        // Only phones and tablets copy picked videos; computers open them where they are.
        message: context.isTouchPlatform
            ? 'Temporary files Danaview made, such as copies of picked videos and leftovers of PDF tools, '
                'will be deleted. Your videos and library stay.'
            : 'Temporary files Danaview made will be deleted. Your videos and library stay.',
        icon: DanaviewIcons.clean,
        destructive: false,
        failure: "Couldn't clear the temporary files.",
        action: () async {
          final current = ref.read(playerControllerProvider).currentMediaRef;
          final result = await ref.read(storageUsageServiceProvider).clearCache(
            keep: {if (current != null && !current.isRemote) current.pathOrUri},
          );
          await _measure();
          final freed = result.files == 0 ? 'Temporary files cleared' : 'Freed ${formatDataSize(result.bytes)}';
          return result.kept == 0 ? freed : '$freed. Files in use were kept.';
        },
      );

  Future<void> _emptyTrash(int files) => _confirmThen(
        title: 'Empty Recently deleted',
        message: '${formatCount(files, 'file')} in Recently deleted will be removed for good. This cannot be undone. '
            'Files in your library stay.',
        icon: DanaviewIcons.delete,
        confirmLabel: 'Empty',
        failure: "Couldn't empty Recently deleted.",
        action: () async {
          final freed = await ref.read(storageInventoryServiceProvider).emptyTrash();
          await _measure();
          return _freed(freed, 'Recently deleted emptied');
        },
      );

  Future<void> _clearThumbnails() => _confirmThen(
        title: 'Clear thumbnails and previews',
        message: 'Thumbnails and previews of your photos, videos and documents will be deleted and made again '
            'when they are shown. Your files stay.',
        icon: DanaviewIcons.grid,
        destructive: false,
        failure: "Couldn't clear the thumbnails.",
        action: () async {
          final freed = await ref.read(storageInventoryServiceProvider).clearThumbnails();
          await _measure();
          return _freed(freed, 'Thumbnails cleared');
        },
      );

  Future<void> _clearRecentFiles() => _confirmThen(
        title: 'Clear recent photos and documents',
        message: 'The list of photos, documents and files you opened recently will be cleared. The files stay.',
        icon: DanaviewIcons.history,
        failure: "Couldn't clear the recent files.",
        action: () async {
          await ref.read(storageInventoryServiceProvider).clearRecentFiles();
          await _measure();
          return 'Recent files cleared';
        },
      );

  Future<void> _deleteSignatures(int count) => _confirmThen(
        title: 'Delete saved signatures',
        message: '${formatCount(count, 'saved signature')} will be deleted. PDFs you already signed keep their signatures.',
        icon: DanaviewIcons.sign,
        confirmLabel: 'Delete',
        failure: "Couldn't delete the saved signatures.",
        action: () async {
          await ref.read(storageInventoryServiceProvider).deleteSignatures();
          await _measure();
          return 'Saved signatures deleted';
        },
      );

  /// Asks with the contributor's own copy, then runs its clean-up and measures it again.
  Future<void> _clearContributor(StorageContributor contributor, StorageClearAction action) async {
    final blocked = _contributorUsage[contributor.id]?.clearBlockedReason;
    if (blocked != null) {
      DanaviewToast.show(context, blocked, icon: DanaviewIcons.info);
      return;
    }
    final confirmed = await showDanaviewConfirm(
      context,
      title: action.confirmTitle,
      message: action.confirmMessage,
      confirmLabel: action.confirmLabel,
      destructive: action.destructive,
      icon: action.icon ?? DanaviewIcons.clean,
    );
    if (!confirmed || !mounted) return;
    await _run(failure: "Couldn't finish: ${action.label}.", () async {
      final outcome = await action.run();
      if (mounted) _watchContributors(_contributors);
      final reason = outcome.blockedReason;
      if (reason != null) throw _ClearBlocked(reason);
      final freed = outcome.freedBytes;
      return outcome.message ?? (freed > 0 ? 'Freed ${formatDataSize(freed)}' : 'Cleared');
    });
  }

  // ---------------------------------------------------------------------------------------------
  // Rows
  // ---------------------------------------------------------------------------------------------

  /// `3 files · 1.2 GB`, `At least 1.2 GB` when part couldn't be read.
  String _amount(FolderUsage usage, {String? detail}) {
    final size = _size(usage);
    return detail == null ? size : '$detail · $size';
  }

  String? get _waiting => _measuring ? 'Calculating…' : null;

  VoidCallback? _manage(HomeTab tab) {
    final open = widget.onOpenLibraryTab;
    return open == null || !_filesHome ? null : () => open(tab);
  }

  List<_Row> _libraryRows() {
    final usage = _usage;
    final device = usage?.deviceVideos;
    final library = _filesHome ? _inventory?.library : null;
    final libraryVideos = library?.of(StorageLibraryType.videos) ?? const FolderUsage();
    final videos = FolderUsage(
      files: (device?.files ?? 0) + libraryVideos.files,
      bytes: (device?.bytes ?? 0) + libraryVideos.bytes,
      complete: (device?.complete ?? true) && libraryVideos.complete,
    );
    final videosManage = _manage(HomeTab.videos);
    final rows = <_Row>[
      _Row(
        id: 'videos',
        icon: DanaviewIcons.videos,
        title: 'Videos',
        subtitle: switch ((usage, library)) {
          (null, null) => _waiting ?? "Couldn't be measured",
          _ when device == null && library == null => 'Nothing is copied: videos play from their own folders',
          _ when videos.files == 0 => 'No videos yet',
          _ => _amount(videos, detail: _countOf(videos.files, 'video')),
        },
        bytes: videos.bytes,
        measuring: usage == null && library == null && _measuring,
        actionLabel: videosManage == null ? null : 'Manage',
        onAction: videosManage,
      ),
    ];
    if (library == null) return rows;
    _Row type(StorageLibraryType type, HomeTab? tab, IconData icon, String title, String noun) {
      final used = library.of(type);
      final manage = tab == null ? null : _manage(tab);
      return _Row(
        id: type.name,
        icon: icon,
        title: title,
        subtitle: used.files == 0 ? 'None yet' : _amount(used, detail: _countOf(used.files, noun)),
        bytes: used.bytes,
        actionLabel: manage == null ? null : 'Manage',
        onAction: used.files == 0 ? null : manage,
      );
    }

    final other = library.of(StorageLibraryType.other);
    final trash = library.trash;
    return [
      ...rows,
      type(StorageLibraryType.photos, HomeTab.photos, DanaviewIcons.photos, 'Photos', 'photo'),
      type(StorageLibraryType.documents, HomeTab.documents, DanaviewIcons.document, 'Documents', 'document'),
      _Row(
        id: 'other',
        icon: DanaviewIcons.file,
        title: 'Other',
        subtitle: _amount(
          FolderUsage(files: other.files, bytes: other.bytes + library.databaseBytes, complete: other.complete),
          detail: other.files == 0 ? 'Library index' : '${_countOf(other.files, 'file')} and the library index',
        ),
        bytes: other.bytes + library.databaseBytes,
      ),
      _Row(
        id: 'trash',
        icon: DanaviewIcons.delete,
        title: 'Recently deleted',
        subtitle: trash.files == 0
            ? 'Empty. Deleted files stay here for 30 days'
            : '${_amount(trash, detail: _countOf(trash.files, 'file'))}. Kept for 30 days',
        bytes: trash.bytes,
        actionLabel: 'Empty',
        onAction: trash.files == 0 ? null : () => _emptyTrash(trash.files),
      ),
    ];
  }

  List<_Row> _cacheRows() {
    final thumbnails = _filesHome ? _inventory?.thumbnails : null;
    final cache = _usage?.cache;
    return [
      if (thumbnails != null)
        _Row(
          id: 'thumbnails',
          icon: DanaviewIcons.grid,
          title: 'Thumbnails and previews',
          subtitle: thumbnails.files == 0 ? 'Nothing cached' : _amount(thumbnails, detail: 'Photos, videos and documents'),
          bytes: thumbnails.bytes,
          actionLabel: 'Clear',
          onAction: thumbnails.files == 0 ? null : _clearThumbnails,
        ),
      ..._contributorRows(StorageGroup.caches),
      if (cache != null || _measuring)
        _Row(
          id: 'temporary',
          icon: DanaviewIcons.clean,
          title: 'Temporary files',
          subtitle: switch (cache) {
            null => _waiting ?? "Couldn't be measured",
            FolderUsage(files: 0) => 'Nothing to clear',
            _ => _amount(cache, detail: _countOf(cache.files, 'file')),
          },
          bytes: cache?.bytes ?? 0,
          measuring: cache == null && _measuring,
          actionLabel: 'Clear',
          onAction: cache == null || cache.files == 0 ? null : _clearCache,
        ),
    ];
  }

  List<_Row> _privacyRows(LibraryState library, List<MediaRef> resumable) {
    final loaded = library.hasLoaded;
    String count(int value, String noun) => loaded ? formatCount(value, noun) : '…';
    final inventory = _filesHome ? _inventory : null;
    final recents = inventory?.library?.recentFiles;
    final signatures = inventory?.signatures;
    return [
      _Row(
        id: 'history',
        icon: DanaviewIcons.history,
        title: 'Watch history',
        subtitle: library.recent.isEmpty && loaded ? 'History is empty' : count(library.recent.length, 'video'),
        actionLabel: 'Clear',
        onAction: library.recent.isEmpty ? null : () => _clearHistory(library.recent.length),
      ),
      _Row(
        id: 'resume',
        icon: DanaviewIcons.clock,
        title: 'Resume points',
        subtitle: resumable.isEmpty && loaded ? 'No saved positions' : count(resumable.length, 'saved position'),
        actionLabel: 'Clear',
        onAction: resumable.isEmpty ? null : () => _clearResumePoints(resumable),
      ),
      if (recents != null)
        _Row(
          id: 'recents',
          icon: DanaviewIcons.history,
          title: 'Recent photos and documents',
          subtitle: recents == 0 ? 'Nothing opened recently' : _countOf(recents, 'file'),
          actionLabel: 'Clear',
          onAction: recents == 0 ? null : _clearRecentFiles,
        ),
      if (signatures != null)
        _Row(
          id: 'signatures',
          icon: DanaviewIcons.sign,
          title: 'Saved signatures',
          subtitle: signatures.files == 0 ? 'None saved' : _amount(signatures, detail: _countOf(signatures.files, 'signature')),
          bytes: signatures.bytes,
          actionLabel: 'Delete',
          onAction: signatures.files == 0 ? null : () => _deleteSignatures(signatures.files),
        ),
      ..._contributorRows(StorageGroup.privacy),
    ];
  }

  bool _contributorMeasuring(StorageContributor contributor) =>
      !_contributorUsage.containsKey(contributor.id) && !_contributorFailed.contains(contributor.id);

  List<_Row> _contributorRows(StorageGroup group) => [
        for (final contributor in _contributors)
          if (contributor.group == group) _contributorRow(contributor),
      ];

  _Row _contributorRow(StorageContributor contributor) {
    final usage = _contributorUsage[contributor.id];
    final open = contributor.openAction;
    final clear = contributor.clearAction;
    final blocked = usage?.clearBlockedReason;
    final String subtitle;
    if (usage == null) {
      subtitle = _contributorMeasuring(contributor) ? 'Calculating…' : "Couldn't be measured";
    } else {
      final size = formatDataSize(usage.bytes);
      final amount = usage.complete ? size : 'At least $size';
      final line = usage.detail == null ? amount : '${usage.detail} · $amount';
      subtitle = clear != null && blocked != null && usage.bytes > 0 ? '$line. $blocked' : line;
    }
    VoidCallback? opener() => open == null ? null : () => open.onOpen(context);
    return _Row(
      id: contributor.id,
      icon: contributor.icon,
      title: contributor.title,
      subtitle: subtitle,
      bytes: usage?.bytes ?? 0,
      measuring: _contributorMeasuring(contributor),
      actionLabel: clear?.buttonLabel ?? open?.buttonLabel,
      onAction: clear != null
          ? (usage != null && usage.bytes > 0 && blocked == null ? () => _clearContributor(contributor, clear) : null)
          : opener(),
      onTap: opener(),
      spokenAction: open?.label,
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final library = ref.watch(libraryControllerProvider);
    final session = ref.watch(sessionRepositoryProvider);
    final resumable = [
      for (final media in _knownMedia(library))
        if (session.getResumeInfo(media.id) != null) media,
    ];
    final groups = <StorageGroup, List<_Row>>{
      StorageGroup.library: _libraryRows(),
      StorageGroup.caches: _cacheRows(),
      StorageGroup.editor: _contributorRows(StorageGroup.editor),
      StorageGroup.privacy: _privacyRows(library, resumable),
    };
    final totals = {
      for (final MapEntry(key: group, value: rows) in groups.entries)
        group: rows.fold(0, (total, row) => total + row.bytes),
    };

    return DanaviewRefreshOnReturn(
      onReturn: _refresh,
      child: MediaToolPage(
        title: 'Storage & history',
        subtitle: 'What Danaview stores on this device',
        onBack: widget.onBack,
        children: [
          StorageSummaryCard(
            totals: {
              for (final MapEntry(key: group, value: rows) in groups.entries)
                if (rows.isNotEmpty) group: totals[group]!,
            },
            measuring: _measuring && _usage == null && _inventory == null,
          ),
          for (final MapEntry(key: group, value: rows) in groups.entries)
            if (rows.isNotEmpty) ...[
              DanaviewLibrarySectionHeader(group.label, key: ValueKey('storage-group-${group.name}')),
              DanaviewLibraryGroup(children: [for (final row in rows) _rowWidget(row)]),
              if (_footnote(group) case final note?) MediaToolFootnote(note),
            ],
        ],
      ),
    );
  }

  String? _footnote(StorageGroup group) {
    final contributed = [
      for (final contributor in _contributors)
        if (contributor.group == group) contributor.subtitle,
    ];
    final own = switch (group) {
      StorageGroup.library => _libraryHint(context),
      StorageGroup.caches => 'Caches are made again when needed; clearing them never touches your files.',
      StorageGroup.editor => null,
      StorageGroup.privacy => 'Resume points are counted for the videos in your history and playlists.',
    };
    final parts = [if (own != null) own, ...contributed];
    return parts.isEmpty ? null : parts.join(' ');
  }

  String _libraryHint(BuildContext context) {
    final library = _filesHome && _inventory?.library != null;
    final intro = library
        ? 'Danaview never deletes library files from here. Use Manage to remove them in the library; '
            'Recently deleted keeps them for 30 days.'
        : "Danaview never deletes videos, so clearing here won't free their space.";
    if (_usage?.deviceVideos == null) return intro;
    switch (Theme.of(context).platform) {
      case TargetPlatform.iOS:
        final device = MediaQuery.sizeOf(context).shortestSide >= 600 ? 'iPad' : 'iPhone';
        return '$intro Videos added in the Files app are in On My $device › Danaview.';
      case TargetPlatform.android:
        return "$intro Videos are kept in the app's private storage; clearing its storage in Android "
            'Settings removes them.';
      default:
        return intro;
    }
  }

  Widget _rowWidget(_Row row) {
    final label = row.actionLabel;
    final enabled = row.onAction != null && !_busy;
    final Widget? trailing = row.measuring
        ? const Padding(padding: EdgeInsets.all(DanaviewSpacing.sm), child: DanaviewSpinner(size: 18))
        : label == null
            ? null
            : KeyedSubtree(
                key: ValueKey('storage-row-${row.id}-action'),
                child: DanaviewButton.text(
                  label: label,
                  onPressed: enabled ? row.onAction : null,
                  semanticLabel: '$label ${row.title}',
                ),
              );
    return DanaviewLibraryRow(
      key: ValueKey('storage-row-${row.id}'),
      leading: DanaviewIconTile(row.icon, size: 40),
      title: row.title,
      subtitle: row.subtitle,
      subtitleMaxLines: 3,
      trailing: trailing,
      onTap: row.onTap == null || _busy ? null : row.onTap,
      semanticLabel: row.onTap == null ? null : '${row.title}. ${row.subtitle}. ${row.spokenAction ?? ''}',
    );
  }
}

/// The total ("Danaview uses 4.5 GB on this device") and a bar split by group: neutral greys, with
/// the one red accent on the largest group.
class StorageSummaryCard extends StatelessWidget {
  const StorageSummaryCard({super.key, required this.totals, this.measuring = false});

  /// Bytes per group shown on the screen.
  final Map<StorageGroup, int> totals;

  /// Nothing measured yet.
  final bool measuring;

  /// The greys of the other groups, in group order.
  static const List<Color> greys = [DanaviewColors.textSecondary, DanaviewColors.chevron, DanaviewColors.separator];

  /// The colour of each group with bytes: [DanaviewColors.primary] for the largest, greys for the rest.
  static Map<StorageGroup, Color> coloursOf(Map<StorageGroup, int> totals) {
    final used = [
      for (final MapEntry(:key, :value) in totals.entries)
        if (value > 0) key,
    ];
    if (used.isEmpty) return const {};
    final largest = used.reduce((a, b) => totals[b]! > totals[a]! ? b : a);
    var grey = 0;
    return {
      for (final group in used) group: group == largest ? DanaviewColors.primary : greys[grey++ % greys.length],
    };
  }

  @override
  Widget build(BuildContext context) {
    final total = totals.values.fold(0, (sum, bytes) => sum + bytes);
    final colours = coloursOf(totals);
    final headline = measuring ? 'Adding up what Danaview stores…' : 'Danaview uses ${formatDataSize(total)} on this device';
    return DanaviewSurface(
      key: const ValueKey('storage-summary'),
      shadow: DanaviewShadow.subtle,
      padding: const EdgeInsets.all(DanaviewSpacing.lg),
      child: Semantics(
        container: true,
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(headline, style: DanaviewTextStyles.title),
            if (colours.isNotEmpty) ...[
              const SizedBox(height: DanaviewSpacing.md),
              ExcludeSemantics(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: SizedBox(
                    height: 8,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (i, MapEntry(key: group, value: colour)) in colours.entries.indexed) ...[
                          if (i > 0) const SizedBox(width: 2),
                          Expanded(
                            // At least a sliver for a tiny group, so every coloured legend entry is on the bar.
                            flex: total == 0 ? 1 : (totals[group]! * 1000 ~/ total).clamp(8, 1000),
                            child: ColoredBox(key: ValueKey('storage-bar-${group.name}'), color: colour),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: DanaviewSpacing.md),
              Wrap(
                spacing: DanaviewSpacing.lg,
                runSpacing: DanaviewSpacing.sm,
                children: [
                  for (final MapEntry(key: group, value: colour) in colours.entries)
                    Row(
                      key: ValueKey('storage-legend-${group.name}'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(color: colour, shape: BoxShape.circle),
                          child: const SizedBox.square(dimension: 8),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '${group.label} ${formatDataSize(totals[group]!)}',
                            style: DanaviewTextStyles.footnote.copyWith(color: DanaviewColors.textSecondary),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// `1 file`, `1,234 files`.
String _countOf(int count, String noun) => count == 1 ? '1 $noun' : '${formatThousands(count)} ${noun}s';

/// `1.2 GB`, or `At least 1.2 GB` when part of the folder couldn't be read.
String _size(FolderUsage usage) {
  final size = formatDataSize(usage.bytes);
  return usage.complete ? size : 'At least $size';
}

/// A contributor's clean-up reported that something still uses its data.
class _ClearBlocked implements Exception {
  const _ClearBlocked(this.reason);

  final String reason;
}
