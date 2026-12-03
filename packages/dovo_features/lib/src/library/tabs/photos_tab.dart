// OWNER: HOM-10
//
// The Photos tab (ARCH v1.2 V2-102, V2-103, V2-108; HOM plan §5.2, D-87, D-93; Q-N8; BUILD_PLAN
// HOM-10): a virtualised grid of every photo grouped by date (Today, Yesterday, This month, then
// months); the album, Favourites, Year and the order are set in the Home's Sort and filter sheet.
// Dovo folders are shown by default; the "Show my photo library" row opts in to the system
// library (PhotoKit, MediaStore) and, on desktop, the Pictures folders — access is asked only then.
// Pinch (or a trackpad pinch, Ctrl/Cmd + plus/minus, or the floating zoom pill at the bottom
// right) changes the number of columns while keeping the first visible photo in place. The tab
// remembers density, album and scroll offset for the app's lifetime, so switching tabs and coming
// back lands on the same photo.
//
// DESIGN_SYSTEM §10.4: a full-width square grid with 2 pt gaps and square-cornered cells (3 / 5 / 8
// columns by width at the default density, [photoGridSquareColumns]). Each date group is one
// SliverMainAxisGroup: its opaque header pins at the top of the tab (with a hairline under it
// while pinned) and the next group's header pushes it away, so exactly one header is pinned at a
// time and nothing scrolls half-visible above it (owner request 2026-11-22).

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_library_native/dovo_library_native.dart' show SystemPhotoFilter;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../filters/home_tab_options.dart';
import '../home/home_empty.dart';
import '../home/home_tab_host.dart' show homeTabTopInset;
import '../home/home_tabs.dart';
import '../library_widgets.dart' show DovoFrameTopInsetSliver, DovoLibraryFrameScope;
import '../photos/photo_date_groups.dart' show PhotoDateGroup;
import '../photos/photo_grid_item.dart';
import '../photos/photo_masonry_layout.dart';
import '../photos/photos_tab_providers.dart';
import '../photos/photos_tab_widgets.dart';
import '../sources/desktop_photos_source.dart';
import '../sources/system_photos_source.dart';

export '../photos/photo_grid_item.dart' show PhotoGridItem, PhotoOrigin;

/// Opens [photos] at [index] (the viewer, HOM-11).
typedef PhotosTabOpen = void Function(List<PhotoGridItem> photos, int index);

/// The Photos tab.
class PhotosTab extends ConsumerStatefulWidget {
  /// The tab; [onOpenPhoto] opens a photo, [onLongPressPhoto] starts a selection (HOM-12).
  const PhotosTab({super.key, this.onOpenPhoto, this.onLongPressPhoto, this.mediaOf});

  /// Opens a photo in the viewer.
  final PhotosTabOpen? onOpenPhoto;

  /// Long press on a photo.
  final ValueChanged<PhotoGridItem>? onLongPressPhoto;

  /// The photo as a Home selection item, so its cell shows when it is selected; null for none.
  final MediaItem? Function(PhotoGridItem photo)? mediaOf;

  @override
  ConsumerState<PhotosTab> createState() => _PhotosTabState();
}

/// The gap between cells (and rows) of the grid; the grid has no side inset.
const double photoGridGap = 2;

/// Pinch ratio that steps one density level.
const double _pinchStep = 1.25;

/// The floating zoom pill's distance from the tab's right edge and from its bottom (above the
/// tab bar and the safe area).
const double photoZoomPillMargin = DovoSpacing.lg;

class _PhotosTabState extends ConsumerState<PhotosTab> {
  late final ScrollController _scroll;
  final FocusNode _focus = FocusNode(debugLabel: 'Photos tab');
  final GlobalKey _firstGroup = GlobalKey(debugLabel: 'Photos first group');
  final Map<int, Offset> _pointers = {};
  double? _pinchBaseline;
  double _panZoomBaseline = 1;

  /// The metrics of the last laid-out grid (the density change keeps its first photo in view).
  PhotoGroupedGridMetrics? _metrics;

  @override
  void initState() {
    super.initState();
    final memory = ref.read(photosTabMemoryProvider.notifier);
    _scroll = ScrollController(initialScrollOffset: memory.scrollOffset, keepScrollOffset: false);
    _scroll.addListener(_onScrolled);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(photosLibraryOptInProvider)) _showLibrary();
    });
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScrolled);
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onScrolled() {
    if (!_scroll.hasClients) return;
    ref.read(photosTabMemoryProvider.notifier).scrollOffset = _scroll.offset;
    _maybeLoadMore();
  }

  /// Starts listing the system library (asks for access the first time, V2-103) and the desktop
  /// Pictures folders.
  void _showLibrary() {
    final system = ref.read(systemPhotosControllerProvider.notifier);
    final album = ref.read(effectivePhotoAlbumProvider);
    final state = ref.read(systemPhotosControllerProvider);
    if (state.available) {
      unawaited(system
          .setFilter(SystemPhotoFilter.photos, albumId: album is SystemAlbumSelection ? album.albumId : null)
          .then((_) => state.opened ? null : system.open()));
    }
    if (ref.read(desktopRootResolverProvider) != null) unawaited(ref.read(desktopPhotosControllerProvider.notifier).refresh());
  }

  Future<void> _setOptIn(bool on) async {
    await ref.read(photosLibraryOptInProvider.notifier).set(on);
    if (!mounted) return;
    if (on) _showLibrary();
  }

  void _maybeLoadMore() {
    final state = ref.read(systemPhotosControllerProvider);
    if (!ref.read(photosLibraryOptInProvider) || !state.opened || state.loading || state.complete) return;
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (!position.hasContentDimensions) return;
    if (position.extentAfter < position.viewportDimension * 2) unawaited(ref.read(systemPhotosControllerProvider.notifier).loadMore());
  }

  /// Steps the density by [delta] levels, keeping the first visible photo at the top.
  void _changeDensity(int delta) {
    final memory = ref.read(photosTabMemoryProvider.notifier);
    final current = ref.read(photosTabMemoryProvider).density;
    final next = (current + delta).clamp(0, photoGridDensityTargets.length - 1);
    if (next == current) return;
    final anchor = _firstVisiblePhoto();
    memory.setDensity(next);
    if (anchor == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final metrics = _metrics;
      final start = _gridStart();
      if (!mounted || metrics == null || start == null || !_scroll.hasClients || anchor >= metrics.photoCount) return;
      // The photo's row right under the pinned header of its group.
      final target = start + metrics.photoTop(anchor) - metrics.headerExtent - _pinnedTop;
      _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent));
    });
  }

  /// The scroll offset where the first date group starts, or null before it is laid out.
  double? _gridStart() {
    final render = _firstGroup.currentContext?.findRenderObject();
    return render is RenderSliver && render.geometry != null ? render.constraints.precedingScrollExtent : null;
  }

  /// The first photo below the pinned header, or null.
  int? _firstVisiblePhoto() {
    final metrics = _metrics;
    final start = _gridStart();
    if (metrics == null || start == null || metrics.photoCount == 0 || !_scroll.hasClients) return null;
    return metrics.photoAt(math.max(0.0, _scroll.offset + _pinnedTop - start) + metrics.headerExtent);
  }

  /// How much of the grid's top the frame's header (or the status bar) covers right now: the
  /// pinned month headers sit under it.
  double get _pinnedTop => _frame?.pinnedTop.value ?? 0;
  DovoLibraryFrameScope? _frame;

  // Pinch from raw pointers, so the scroll view keeps every one-finger drag.
  double _span() {
    final points = _pointers.values.take(2).toList();
    return (points[0] - points[1]).distance;
  }

  void _onPointerDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length == 2) _pinchBaseline = _span();
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    final base = _pinchBaseline;
    if (_pointers.length < 2 || base == null || base <= 0) return;
    final ratio = _span() / base;
    if (ratio >= _pinchStep) {
      _changeDensity(-1);
      _pinchBaseline = _span();
    } else if (ratio <= 1 / _pinchStep) {
      _changeDensity(1);
      _pinchBaseline = _span();
    }
  }

  void _onPointerEnd(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length < 2) _pinchBaseline = null;
  }

  void _onPanZoomStart(PointerPanZoomStartEvent e) => _panZoomBaseline = 1;

  void _onPanZoomUpdate(PointerPanZoomUpdateEvent e) {
    final ratio = e.scale / _panZoomBaseline;
    if (ratio >= _pinchStep) {
      _changeDensity(-1);
      _panZoomBaseline = e.scale;
    } else if (ratio <= 1 / _pinchStep) {
      _changeDensity(1);
      _panZoomBaseline = e.scale;
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = ref.watch(photosGridModelProvider);
    final density = ref.watch(photosTabMemoryProvider.select((v) => v.density));
    final album = ref.watch(effectivePhotoAlbumProvider);
    final libraryAvailable = ref.watch(photosSystemLibraryAvailableProvider);
    final optIn = ref.watch(photosLibraryOptInProvider);
    // A page landing near the end of a short grid asks for the next one.
    ref.listen(systemPhotosControllerProvider.select((s) => s.items.length), (_, __) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeLoadMore();
      });
    });
    // A new album, filter or order starts the grid at the top.
    void toTop(Object? previous, Object? next) {
      if (previous != next && _scroll.hasClients) _scroll.jumpTo(0);
    }
    ref.listen(effectivePhotoAlbumProvider, toTop);
    ref.listen(homeTabOptionsProvider(HomeTab.photos), toTop);
    final header = PhotoDateHeader.extentFor(MediaQuery.textScalerOf(context));
    _frame = DovoLibraryFrameScope.maybeOf(context);
    final open = widget.onOpenPhoto;
    final longPress = widget.onLongPressPhoto;
    // The tab bar (or the selection bar) and the safe area below the tab.
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    final grid = LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final columns = photoGridSquareColumns(width, density, spacing: photoGridGap);
      final metrics = _metrics = PhotoGroupedGridMetrics(
        groups: model.groups,
        columns: columns,
        width: width,
        headerExtent: header,
      );
      return Semantics(
        customSemanticsActions: {
          if (density > 0) const CustomSemanticsAction(label: 'Show larger photos'): () => _changeDensity(-1),
          if (density < photoGridDensityTargets.length - 1)
            const CustomSemanticsAction(label: 'Show smaller photos'): () => _changeDensity(1),
        },
        child: CustomScrollView(
          key: const ValueKey('photos-grid'),
          controller: _scroll,
          slivers: [
            // The first content sits homeTabTopInset below the tab strip, like every tab's; the
            // month headers pin under the frame's header and never above the status bar.
            const DovoFrameTopInsetSliver(extra: homeTabTopInset),
            if (libraryAvailable) SliverToBoxAdapter(child: PhotoLibraryOptInRow(onChanged: _setOptIn)),
            if (model.isEmpty)
              // In the page gutter like every tab's empty card; a small gap under the opt-in row.
              SliverToBoxAdapter(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final gutter = DovoSpacing.pageInsets(constraints.maxWidth).left;
                    return Padding(
                      padding: EdgeInsets.fromLTRB(gutter, libraryAvailable ? DovoSpacing.sm : 0, gutter, 0),
                      child: LibraryEmptyCard(
                        key: const ValueKey('photos-empty'),
                        kind: LibraryEmptyKind.photos,
                        title: album is AllPhotosSelection ? 'No photos yet' : 'No photos here',
                        message: album is AllPhotosSelection
                            ? (libraryAvailable && !optIn
                                ? 'Import or show device photos.'
                                : 'Photos you import show up here.')
                            : 'Add photos to this album.',
                      ),
                    );
                  },
                ),
              )
            else
              for (final (index, group) in model.groups.indexed)
                // A group without photos never renders (no header without photos under it).
                if (group.count > 0)
                  SliverMainAxisGroup(
                    key: index == 0 ? _firstGroup : ValueKey('photos-group-$index'),
                    slivers: [
                      SliverPersistentHeader(
                        pinned: true,
                        delegate: PhotoMonthHeaderDelegate(group: group, extent: header),
                      ),
                      SliverGrid(
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: columns,
                          mainAxisSpacing: photoGridGap,
                          crossAxisSpacing: photoGridGap,
                        ),
                        delegate: SliverChildBuilderDelegate(
                          (context, i) {
                            final p = group.start + i;
                            final photo = model.photos[p];
                            return PhotoGridCell(
                              key: ValueKey(photo.id.value),
                              photo: photo,
                              cellWidth: metrics.cell,
                              onTap: open == null ? null : () => open(model.photos, p),
                              onLongPress: longPress == null ? null : () => longPress(photo),
                              item: widget.mediaOf?.call(photo),
                            );
                          },
                          childCount: group.count,
                          addAutomaticKeepAlives: false,
                        ),
                      ),
                    ],
                  ),
            // The last row clears the floating zoom pill and the tab bar.
            SliverToBoxAdapter(
              child: SizedBox(height: bottomInset + 2 * photoZoomPillMargin + PhotoZoomPill.height),
            ),
          ],
        ),
      );
    });

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.equal, control: true): () => _changeDensity(-1),
        const SingleActivator(LogicalKeyboardKey.equal, meta: true): () => _changeDensity(-1),
        const SingleActivator(LogicalKeyboardKey.minus, control: true): () => _changeDensity(1),
        const SingleActivator(LogicalKeyboardKey.minus, meta: true): () => _changeDensity(1),
      },
      child: Focus(
        key: const ValueKey('photos-tab-focus'),
        focusNode: _focus,
        child: ColoredBox(
          color: DovoColors.background,
          child: Stack(children: [
            Positioned.fill(
              child: Listener(
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _onPointerEnd,
                onPointerCancel: _onPointerEnd,
                onPointerPanZoomStart: _onPanZoomStart,
                onPointerPanZoomUpdate: _onPanZoomUpdate,
                child: grid,
              ),
            ),
            // The zoom pill floats over the grid at the bottom right and stays put while it scrolls;
            // with no photos there is nothing to zoom, so it is hidden.
            if (!model.isEmpty)
              PositionedDirectional(
              end: photoZoomPillMargin,
              bottom: bottomInset + photoZoomPillMargin,
              child: PhotoZoomPill(density: density, onChanged: (level) => _changeDensity(level - density)),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The geometry of the grouped square grid (each group: its header, then rows of square cells
/// [photoGridGap] apart), for keeping a photo in view across a density change.
final class PhotoGroupedGridMetrics {
  /// The metrics of [groups] in [columns] columns across [width] under [headerExtent] headers.
  PhotoGroupedGridMetrics({
    required List<PhotoDateGroup> groups,
    required this.columns,
    required double width,
    required this.headerExtent,
  })  : cell = math.max(0.0, (width - (columns - 1) * photoGridGap) / columns),
        _groups = [for (final g in groups) if (g.count > 0) g] {
    var top = 0.0;
    for (final g in _groups) {
      _tops.add(top);
      final rows = (g.count / columns).ceil();
      top += headerExtent + rows * cell + math.max(0, rows - 1) * photoGridGap;
    }
    extent = top;
  }

  final List<PhotoDateGroup> _groups;
  final List<double> _tops = [];

  /// Columns.
  final int columns;

  /// The header height.
  final double headerExtent;

  /// The cell side.
  final double cell;

  /// The height of every group together.
  late final double extent;

  /// Photos in the grid.
  int get photoCount => _groups.isEmpty ? 0 : _groups.last.end;

  /// The top of photo [index] (from the first group's top).
  double photoTop(int index) {
    for (var g = _groups.length - 1; g >= 0; g--) {
      final group = _groups[g];
      if (index >= group.start) {
        final row = (index - group.start) ~/ columns;
        return _tops[g] + headerExtent + row * (cell + photoGridGap);
      }
    }
    return 0;
  }

  /// The first photo of the row at [offset] (from the first group's top), or null without photos.
  int? photoAt(double offset) {
    if (_groups.isEmpty) return null;
    var g = 0;
    while (g + 1 < _groups.length && _tops[g + 1] <= offset) {
      g++;
    }
    final group = _groups[g];
    final rows = (group.count / columns).ceil();
    final row = ((offset - _tops[g] - headerExtent) / (cell + photoGridGap)).floor().clamp(0, rows - 1);
    return group.start + row * columns;
  }
}
