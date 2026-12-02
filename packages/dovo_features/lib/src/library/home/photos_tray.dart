// OWNER: HOM-09
//
// The Photos tray of the Overview (BUILD_PLAN HOM-09; ARCH v1.2 V2-101, V2-102, V2-103; Q-N8): a
// horizontal strip of the newest photos from every Dovo folder and, once the user opted in to
// "Show my photo library" on the Photos tab (Q-N8 default: off), the system photo library (PhotoKit,
// MediaStore) and the desktop Pictures folders. It sits in HOM-05's Overview slot below Continue
// watching and draws nothing when there are no photos.
//
// * Tap opens the photo in the viewer (HOM-11) through [PhotosTray.onOpenPhoto], with the whole
//   newest-first list so the viewer can swipe past the tray's last photo.
// * See all on the header opens the Photos tab: [PhotosTray.onSeeAll] when set, otherwise a
//   [HomeTabRequestNotification] for [HomeTab.photos] bubbles up to the Home shell.
// * The system photos come from the tray's own listing of the whole library
//   ([photosTraySystemPhotosProvider]), so an album picked on the Photos tab does not narrow it.
// * The tray never asks for photo access: it lists the system library only after the opt-in, and
//   then only when the OS already grants read access (checked without prompting); a stored opt-in
//   with access not yet decided leaves the library unlisted until the Photos tab asks (V2-103).

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_library_native/dovo_library_native.dart' show LibraryNativeException, SystemPhotoFilter;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library_widgets.dart';
import '../photos/photo_grid_item.dart';
import '../photos/photos_tab_providers.dart';
import '../photos/photos_tab_widgets.dart' show photoCellLabel;
import '../sources/desktop_photos_source.dart';
import '../sources/system_photos_source.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart' show ThumbSizeClass;
import 'home_tabs.dart';

export 'home_tabs.dart' show HomeTabRequestNotification;

/// How many photos the tray shows at most.
const int photosTrayLimit = 20;

/// Opens [photos] (newest first) at [index] in the viewer (HOM-11).
typedef PhotosTrayOpen = void Function(List<PhotoGridItem> photos, int index);

/// The newest [limit] photos of the whole system library, whatever album the Photos tab lists.
/// It lists only after the opt-in (Q-N8) and once the shared controller holds readable access (the
/// tray never asks for access itself), and lists again when that controller sees the library
/// change (a new snapshot token or reloaded items).
final photosTraySystemPhotosProvider = FutureProvider.autoDispose.family<List<PhotoGridItem>, int>((ref, limit) async {
  if (!ref.watch(photosLibraryOptInProvider)) return const [];
  final library = ref.watch(systemPhotoLibraryProvider);
  final platform = ref.watch(systemPhotosControllerProvider.select((s) => s.platform));
  final readable = ref.watch(systemPhotosControllerProvider.select((s) => s.opened && s.authorization.canRead));
  // Library changes reach the shared controller first (it observes); follow its snapshots.
  ref.watch(systemPhotosControllerProvider.select((s) => s.changeToken));
  ref.watch(systemPhotosControllerProvider.select((s) => s.items));
  if (library == null || platform == null || !readable) return const [];
  try {
    final page = await library.fetchPage(filter: SystemPhotoFilter.photos, limit: limit);
    final items = <PhotoGridItem>[];
    for (final asset in page.assets) {
      try {
        final item = systemMediaItem(asset, platform);
        if (item is PhotoMediaItem) items.add(photoGridItemOf(item, PhotoOrigin.system));
      } on FormatException {
        // A platform id outside the V2-09 rules is skipped, as on the Photos tab.
      }
    }
    return List.unmodifiable(items);
  } on LibraryNativeException {
    return const [];
  }
});

/// The newest photos for a [limit]-tile tray: Dovo photos and, after opt-in (Q-N8), the newest
/// photos of the whole system library and the desktop Pictures folders.
final photosTrayProvider = Provider.autoDispose.family<List<PhotoGridItem>, int>((ref, limit) {
  final dovo = ref.watch(dovoPhotoItemsProvider);
  final system = ref.watch(photosTraySystemPhotosProvider(limit)).value ?? const <PhotoGridItem>[];
  final desktop = ref.watch(desktopPhotoItemsProvider);
  return mergeNewestFirst(mergeNewestFirst(dovo, system), desktop);
});

/// How many square cells fill the visible strip [width] wide (§10.3 #2): 4 on phones, 8 on
/// tablets and desktops.
int photosTrayVisibleCells(double width) => width < 600 ? 4 : 8;

/// The square tile side of the tray for a [width]-wide Overview: [photosTrayVisibleCells] cells
/// and their 3 pt gaps fill the width edge to edge, never under the 64 px that keeps the target
/// well above 44 px.
double photosTrayTileExtent(double width) {
  if (!width.isFinite || width <= 0) return 88;
  final cells = photosTrayVisibleCells(width);
  return math.max(64.0, (width - _tileGap * (cells - 1)) / cells);
}

/// The gap between cells of the strip (§5: 3 between photos in a strip).
const double _tileGap = 3;

/// The Photos tray on the Home tab.
class PhotosTray extends ConsumerStatefulWidget {
  /// The tray; [onOpenPhoto] opens a photo (null makes the tiles inert), [onSeeAll] opens the
  /// Photos tab (null bubbles a [HomeTabRequestNotification]).
  const PhotosTray({super.key, this.onOpenPhoto, this.onSeeAll, this.limit = photosTrayLimit}) : assert(limit > 0);

  /// Opens a photo in the viewer.
  final PhotosTrayOpen? onOpenPhoto;

  /// Opens the Photos tab.
  final VoidCallback? onSeeAll;

  /// How many photos are shown at most.
  final int limit;

  @override
  ConsumerState<PhotosTray> createState() => _PhotosTrayState();
}

class _PhotosTrayState extends ConsumerState<PhotosTray> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(photosLibraryOptInProvider)) _loadLibrary();
    });
  }

  /// Opens the shared system controller (access, observing) and lists the desktop folders if
  /// nothing did yet (the Overview usually shows before the Photos tab). The tray's own system
  /// listing ([photosTraySystemPhotosProvider]) covers the whole library; the Photos tab's album
  /// filter is left as it is.
  void _loadLibrary() {
    final system = ref.read(systemPhotosControllerProvider);
    if (system.available && !system.opened) {
      final controller = ref.read(systemPhotosControllerProvider.notifier);
      unawaited(controller.setFilter(SystemPhotoFilter.photos, albumId: system.albumId).then((_) async {
        // The stored opt-in can disagree with the OS (a backup restored on a new device, reset
        // privacy settings, the app killed during the first prompt): read the access without
        // prompting and open only when it is already readable. Otherwise the system library stays
        // unlisted until the Photos tab's own opt-in asks (V2-103).
        await controller.refreshAuthorization();
        if (!mounted) return;
        final now = ref.read(systemPhotosControllerProvider);
        if (!now.opened && now.authorization.canRead) await controller.open();
      }));
    }
    if (ref.read(desktopRootResolverProvider) != null) {
      final desktop = ref.read(desktopPhotosControllerProvider);
      if (desktop.roots.isEmpty && !desktop.scanning) unawaited(ref.read(desktopPhotosControllerProvider.notifier).refresh());
    }
  }

  void _seeAll(BuildContext context) {
    final onSeeAll = widget.onSeeAll;
    if (onSeeAll != null) {
      onSeeAll();
    } else {
      const HomeTabRequestNotification(HomeTab.photos).dispatch(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final photos = ref.watch(photosTrayProvider(widget.limit));
    if (photos.isEmpty) return const SizedBox.shrink(key: ValueKey('photos-tray-hidden'));
    final shown = math.min(photos.length, widget.limit);
    final open = widget.onOpenPhoto;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        key: const ValueKey('photos-tray'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DovoLibrarySectionHeader(
            'Photos',
            prominent: true,
            action: DovoButton.text(
              key: const ValueKey('photos-tray-see-all'),
              label: 'See all',
              size: DovoButtonSize.sm,
              onPressed: () => _seeAll(context),
            ),
          ),
          LayoutBuilder(builder: (context, constraints) {
            final extent = photosTrayTileExtent(constraints.maxWidth);
            final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
            final sizeClass = extent * dpr <= ThumbSizeClass.s.pixels ? ThumbSizeClass.s : ThumbSizeClass.m;
            // One media-radius container, edge to edge; the strip scrolls inside it.
            return DovoDepth.clip(
              borderRadius: DovoRadius.mediaAll,
              child: SizedBox(
                height: extent,
                child: ListView.separated(
                  key: const PageStorageKey('photos-tray-list'),
                  scrollDirection: Axis.horizontal,
                  itemCount: shown,
                  separatorBuilder: (_, __) => const SizedBox(width: _tileGap),
                  itemBuilder: (context, i) {
                    final photo = photos[i];
                    return _PhotoTrayTile(
                      key: ValueKey('photo-tray-${photo.id.value}'),
                      photo: photo,
                      extent: extent,
                      sizeClass: sizeClass,
                      onTap: open == null ? null : () => open(photos, i),
                    );
                  },
                ),
              ),
            );
          }),
        ],
      ),
    );
  }
}

/// One square photo of the tray.
class _PhotoTrayTile extends StatelessWidget {
  const _PhotoTrayTile({super.key, required this.photo, required this.extent, required this.sizeClass, this.onTap});

  final PhotoGridItem photo;
  final double extent;
  final ThumbSizeClass sizeClass;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: extent,
        child: DovoPressable(
          onTap: onTap,
          semanticLabel: photoCellLabel(photo),
          child: ColoredBox(
            color: DovoColors.mediaPlaceholder,
            child: Stack(fit: StackFit.expand, children: [
              LibraryThumbnail(
                itemId: photo.id.value,
                source: photo.thumbSource,
                modifiedAt: photo.modifiedAt,
                sizeClass: sizeClass,
                placeholder: const DovoIcon(DovoIcons.photo, size: 20, color: DovoColors.textSecondary),
              ),
              if (photo.isFavourite)
                const PositionedDirectional(
                  start: 6,
                  bottom: 6,
                  child: DovoIcon(DovoIcons.favouriteFilled, size: 16, color: DovoColors.warning),
                ),
            ]),
          ),
        ),
      );
}
