import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart' show LibraryStorage;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import 'add_to_video_playlist_sheet.dart';
import 'library_actions.dart';
import 'library_format.dart';
import 'library_providers.dart';
import 'library_widgets.dart';

/// One level of a folder: subfolders first, then videos, with play-all and shuffle.
class DovoFolderScreen extends ConsumerStatefulWidget {
  const DovoFolderScreen({
    super.key,
    required this.path,
    required this.onBack,
    required this.onOpenFolder,
    required this.onOpenPlayer,
    this.onJumpToFolder,
  });

  final String path;
  final VoidCallback onBack;

  /// Opens a subfolder on top of this screen.
  final ValueChanged<String> onOpenFolder;
  final VoidCallback onOpenPlayer;

  /// Opens an ancestor picked from the breadcrumb; defaults to [onOpenFolder].
  final ValueChanged<String>? onJumpToFolder;

  @override
  ConsumerState<DovoFolderScreen> createState() => _DovoFolderScreenState();
}

typedef _Crumb = ({String label, String path});

class _DovoFolderScreenState extends ConsumerState<DovoFolderScreen> {
  void _reload() => ref.invalidate(folderListingProvider(widget.path));

  void _play(List<MediaRef> items, {int startIndex = 0, bool shuffle = false}) {
    if (items.isEmpty) return;
    dovoPlayItems(ref, items, startIndex: startIndex, shuffle: shuffle);
    widget.onOpenPlayer();
  }

  /// With nothing queued there is nothing to play after or append to, so it just plays.
  bool _playIfIdle(MediaRef media) {
    if (ref.read(queueControllerProvider).hasCurrent) return false;
    _play([media]);
    return true;
  }

  Future<void> _playNext(MediaRef media) async {
    if (_playIfIdle(media)) return;
    await ref.read(queueControllerProvider.notifier).playNext(media);
    if (mounted) showDovoSuccess(context, 'Playing next');
  }

  Future<void> _addToQueue(MediaRef media) async {
    if (_playIfIdle(media)) return;
    await ref.read(queueControllerProvider.notifier).addToQueue([media]);
    if (mounted) showDovoSuccess(context, 'Added to queue');
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(libraryControllerProvider.select((s) => s.recent));
    final listingAsync = ref.watch(folderListingProvider(widget.path));
    final roots = ref.watch(libraryControllerProvider.select((s) => s.roots));
    final root = _rootFor(widget.path, roots);
    final isRoot = root != null && _samePath(root.path, widget.path);
    final listing = listingAsync.value;

    return DovoRefreshOnReturn(
      onReturn: _reload,
      child: Scaffold(
        backgroundColor: DovoColors.background,
        body: DovoLibraryFrame(
          topBar: DovoLibraryTopBar(
            title: isRoot ? root.label : listing?.name ?? _basename(widget.path),
            subtitle: listing == null || listing.hasError || listing.isEmpty ? 'Videos in this folder' : _summary(listing),
            onBack: widget.onBack,
            actions: [
              DovoIconButton(icon: DovoIcons.refresh, tooltip: 'Refresh', onPressed: _reload),
            ],
          ),
          body: listingAsync.when(
            // States that don't scroll sit below the frame's header (the body runs up under it).
            loading: () => const SafeArea(bottom: false, child: Center(child: DovoSpinner(size: 28))),
            error: (error, _) => SafeArea(
              bottom: false,
              child: DovoEmptyState(
                icon: DovoIcons.error,
                iconColor: DovoColors.errorLight,
                title: "Couldn't open this folder",
                message: dovoErrorMessage(error),
                actions: [_tryAgainButton()],
              ),
            ),
            data: (listing) => _body(context, listing, root, isDevice: isRoot && root.isDevice),
          ),
        ),
      ),
    );
  }

  Widget _tryAgainButton() =>
      DovoButton.secondary(label: 'Try again', icon: DovoIcons.refresh, onPressed: _reload);

  Widget _body(BuildContext context, DirectoryListing listing, LibraryFolder? root, {required bool isDevice}) {
    if (listing.hasError) {
      return SafeArea(
        bottom: false,
        child: DovoEmptyState(
          icon: DovoIcons.folderOff,
          iconColor: DovoColors.errorLight,
          title: "Can't open this folder",
          message: listing.error,
          actions: [_tryAgainButton()],
        ),
      );
    }
    if (listing.isEmpty) {
      return SafeArea(
        bottom: false,
        child: DovoEmptyState(
          icon: isDevice ? DovoIcons.device : DovoIcons.folderOpen,
          title: isDevice ? 'No videos on this device yet' : 'No videos here',
          message: _emptyMessage(context, isDevice: isDevice),
          actions: [
            DovoButton.secondary(label: 'Refresh', icon: DovoIcons.refresh, onPressed: _reload),
          ],
        ),
      );
    }

    final media = listing.media;
    final folders = listing.folders;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final columns = dovoLibraryGridColumns(constraints.maxWidth - insets.horizontal);
        final crumbs =
            DovoBreakpoints.isCompactWidth(constraints.maxWidth) ? const <_Crumb>[] : _crumbs(widget.path, root);
        return CustomScrollView(
          slivers: [
            // The frame's header overlays the list's top.
            const DovoFrameTopInsetSliver(),
            SliverPadding(
              padding: insets.copyWith(top: dovoInnerTopInset),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (crumbs.length > 1) ...[
                      _Breadcrumbs(
                        crumbs: crumbs,
                        rootIcon: root?.isDevice == true ? DovoIcons.device : DovoIcons.folderVideo,
                        onTap: widget.onJumpToFolder ?? widget.onOpenFolder,
                      ),
                      const SizedBox(height: DovoSpacing.md),
                    ],
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 440),
                        child: DovoButtonBar(
                          children: [
                            DovoButton.primary(
                              label: 'Play all',
                              icon: DovoIcons.play,
                              onPressed: media.isEmpty ? null : () => _play(media),
                            ),
                            DovoButton.secondary(
                              label: 'Shuffle',
                              icon: DovoIcons.shuffle,
                              onPressed: media.isEmpty ? null : () => _play(media, shuffle: true),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (folders.isNotEmpty) ...[
              SliverPadding(
                padding: insets,
                sliver: const SliverToBoxAdapter(child: DovoLibrarySectionHeader('Folders', topSpacing: 20)),
              ),
              SliverPadding(
                padding: insets,
                sliver: columns > 1
                    ? dovoLibrarySliverGrid(columns: columns, itemCount: folders.length, itemBuilder: (context, index) => _folderRow(folders[index]))
                    : SliverList.builder(
                        itemCount: folders.length,
                        // Each row but the first draws the divider above it, under its text.
                        itemBuilder: (context, index) => DovoGroupScope(
                          corners: DovoRadius.controlAll,
                          inCard: false,
                          divided: index > 0,
                          child: _folderRow(folders[index]),
                        ),
                      ),
              ),
            ],
            if (media.isNotEmpty) ...[
              SliverPadding(
                padding: insets,
                sliver: const SliverToBoxAdapter(child: DovoLibrarySectionHeader('Videos', topSpacing: 20)),
              ),
              SliverPadding(
                padding: insets,
                sliver: columns > 1
                    ? dovoLibrarySliverGrid(columns: columns, itemCount: media.length, itemBuilder: (context, index) => _mediaRow(media, index))
                    : SliverList.builder(
                        itemCount: media.length,
                        // Each row but the first draws the divider above it, under its text.
                        itemBuilder: (context, index) => DovoGroupScope(
                          corners: DovoRadius.controlAll,
                          inCard: false,
                          divided: index > 0,
                          child: _mediaRow(media, index),
                        ),
                      ),
              ),
            ],
            SliverToBoxAdapter(child: SizedBox(height: bottomInset + DovoSpacing.xxl)),
          ],
        );
      },
    );
  }

  Widget _folderRow(LibraryFolderEntry folder) {
    final count = folder.mediaCount;
    return DovoLibraryRow(
      leading: const DovoIconTile(DovoIcons.folder),
      title: folder.name,
      titleMaxLines: 2,
      subtitle: count == null ? null : (count == 0 ? 'No videos' : formatCount(count, 'video')),
      onTap: () => widget.onOpenFolder(folder.path),
      trailing: const DovoRowChevron(),
    );
  }

  Widget _mediaRow(List<MediaRef> media, int index) {
    final item = media[index];
    return Consumer(
      builder: (context, ref, _) {
        final stored = ref.read(libraryControllerProvider.notifier).resumeInfoFor(item);
        final resume = watchMediaResume(ref, item, stored: stored);
        return DovoLibraryRow(
          leading: const DovoIconTile(DovoIcons.video),
          title: item.title,
          titleMaxLines: 2,
          badge: episodeLabel(item),
          subtitle: mediaSubtitle(item, resume, exists: true, fallback: fileExtensionLabel(item.pathOrUri)),
          onTap: () => _play(media, startIndex: index),
          trailing: DovoMediaMoreButton(
            progress: resume?.progressWithFallback(item.duration),
            entries: [
              DovoMenuItem(
                label: 'Play',
                icon: DovoIcons.play,
                onTap: () => _play(media, startIndex: index),
              ),
              DovoMenuItem(
                label: 'Play next',
                icon: DovoIcons.playNext,
                onTap: () => _playNext(item),
              ),
              DovoMenuItem(
                label: 'Add to queue',
                icon: DovoIcons.addToQueue,
                onTap: () => _addToQueue(item),
              ),
              const DovoMenuDivider(),
              DovoMenuItem(
                label: 'Add to Video Playlist…',
                icon: DovoIcons.videoPlaylistAdd,
                onTap: () => showDovoAddToVideoPlaylistSheet(context, [item]),
              ),
            ],
          ),
        );
      },
    );
  }

  String _emptyMessage(BuildContext context, {required bool isDevice}) {
    if (!isDevice) return 'This folder has no videos or subfolders.';
    if (Theme.of(context).platform == TargetPlatform.iOS) {
      final location = LibraryStorage.iosFilesLocation(tablet: LibraryStorage.isTabletWidth(MediaQuery.sizeOf(context).shortestSide));
      return 'In the Files app, copy videos to $location. '
          'On a Mac, you can also drag them into Dovo with Finder file sharing.';
    }
    return 'Videos you open with Open file are kept here, ready to play again.';
  }
}

String _summary(DirectoryListing listing) {
  final parts = [
    if (listing.folders.isNotEmpty) formatCount(listing.folders.length, 'folder'),
    if (listing.media.isNotEmpty) formatCount(listing.media.length, 'video'),
  ];
  return parts.join(' · ');
}

String _trimSeparators(String path) {
  final trimmed = path.replaceFirst(RegExp(r'[/\\]+$'), '');
  return trimmed.isEmpty || trimmed.endsWith(':') ? path : trimmed;
}

bool _samePath(String a, String b) => _trimSeparators(a) == _trimSeparators(b);

String _basename(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

bool _isWithin(String path, String root) {
  final base = _trimSeparators(root);
  if (_samePath(path, base)) return true;
  if (base.endsWith('/') || base.endsWith('\\')) return path.startsWith(base);
  return path.startsWith('$base/') || path.startsWith('$base\\');
}

/// The innermost library root that contains [path].
LibraryFolder? _rootFor(String path, List<LibraryFolder> roots) {
  LibraryFolder? best;
  for (final root in roots) {
    if (!_isWithin(path, root.path)) continue;
    if (best == null || _trimSeparators(root.path).length > _trimSeparators(best.path).length) best = root;
  }
  return best;
}

/// Root label first, then each folder below it down to [path].
List<_Crumb> _crumbs(String path, LibraryFolder? root) {
  if (root == null) return const [];
  final base = _trimSeparators(root.path);
  final rest = path.length > base.length ? path.substring(base.length) : '';
  final separator = rest.contains('\\') && !rest.contains('/') ? '\\' : '/';
  final crumbs = <_Crumb>[(label: root.label, path: base)];
  var current = base;
  for (final segment in rest.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty)) {
    current = current.endsWith(separator) ? '$current$segment' : '$current$separator$segment';
    crumbs.add((label: segment, path: current));
  }
  return crumbs;
}

class _Breadcrumbs extends StatelessWidget {
  const _Breadcrumbs({required this.crumbs, required this.rootIcon, required this.onTap});

  final List<_Crumb> crumbs;
  final IconData rootIcon;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    // Reversed so a long trail starts scrolled to the current folder; the min width keeps a short one start-aligned.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Row(
            children: [
              for (var i = 0; i < crumbs.length; i++) ...[
                if (i > 0)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 2),
                    child: DovoIcon(DovoIcons.chevronRight, size: 16, color: DovoColors.textMuted),
                  ),
                if (i == crumbs.length - 1)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 260),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Text(
                        crumbs[i].label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DovoTextStyles.label,
                      ),
                    ),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 200),
                    child: DovoButton.ghost(
                      label: crumbs[i].label,
                      icon: i == 0 ? rootIcon : null,
                      size: DovoButtonSize.sm,
                      onPressed: () => onTap(crumbs[i].path),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
