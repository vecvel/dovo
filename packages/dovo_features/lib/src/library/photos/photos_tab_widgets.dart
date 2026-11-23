// OWNER: HOM-10
//
// Pieces of the Photos tab (ARCH v1.2 §1.4, V2-103, V2-108; Q-N8): the album selection, the
// floating zoom pill, the "Show my photo library" opt-in row with its access states, the pinned
// date-group header and the square photo cell. Kit components only, Figtree through the kit theme, dark surfaces, targets
// ≥ 44 px, semantics labels on every control; every text is one line with an ellipsis or wraps
// inside a scrollable, so nothing overflows at 280–1280 px and text scale 0.85–1.35.

import 'dart:async';

import 'package:dovo_library_native/dovo_library_native.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:dovo_library/dovo_library.dart' show MediaItem;

import '../badges/media_badge_overlay.dart';
import '../selection/selection_gestures.dart';
import '../selection/selection_model.dart';
import '../sources/system_photos_source.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart';
import 'photo_date_groups.dart';
import 'photo_grid_item.dart';
import 'photo_masonry_layout.dart';
import 'photos_tab_providers.dart';

/// Shows [album] in the Photos tab (the Sort and filter sheet's Album chips): remembers it and, for
/// a system album (or leaving one), points the system library's listing at it.
void selectPhotoAlbum(WidgetRef ref, PhotoAlbumSelection album) {
  final previous = ref.read(effectivePhotoAlbumProvider);
  ref.read(photosTabMemoryProvider.notifier).setAlbum(album);
  if (album is SystemAlbumSelection || previous is SystemAlbumSelection) {
    final albumId = album is SystemAlbumSelection ? album.albumId : null;
    unawaited(ref.read(systemPhotosControllerProvider.notifier).setFilter(SystemPhotoFilter.photos, albumId: albumId));
  }
}

/// The floating zoom buttons of the Photos tab (owner 2026-11-22): two separate round buttons,
/// zoom out and zoom in (an accessible alternative to pinching), each a 44 pt circle in
/// `surfaceElevated` at 92 % with the hairline, the top highlight and a soft shadow.
class PhotoZoomPill extends StatelessWidget {
  /// The buttons for [density]; [onChanged] gets the new level.
  const PhotoZoomPill({super.key, required this.density, required this.onChanged});

  /// The buttons' height (one 44 pt target).
  static const double height = DovoSpacing.minTapTarget;

  /// The current level.
  final int density;

  /// Called with the new level.
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final densest = photoGridDensityTargets.length - 1;
    Widget circle(Widget button) => DecoratedBox(
          decoration: DovoDepth.card(
            color: DovoColors.surfaceElevated.withValues(alpha: 0.92),
            borderRadius: DovoRadius.capsuleAll,
            shadows: DovoShadows.soft,
          ),
          child: SizedBox.square(dimension: height, child: Center(child: button)),
        );
    return Row(
      key: const ValueKey('photos-zoom-pill'),
      mainAxisSize: MainAxisSize.min,
      children: [
        circle(DovoIconButton(
          key: const ValueKey('photos-density-smaller'),
          icon: DovoIcons.zoomOut,
          tooltip: 'Smaller photos',
          semanticLabel: 'Show smaller photos',
          onPressed: density < densest ? () => onChanged(density + 1) : null,
        )),
        const SizedBox(width: DovoSpacing.sm),
        circle(DovoIconButton(
          key: const ValueKey('photos-density-larger'),
          icon: DovoIcons.zoomIn,
          tooltip: 'Larger photos',
          semanticLabel: 'Show larger photos',
          onPressed: density > 0 ? () => onChanged(density - 1) : null,
        )),
      ],
    );
  }
}

/// The pinned header of one date group: opaque black, the group's label, and a 0.5 pt divider at
/// its bottom while it is pinned over the photos.
class PhotoMonthHeaderDelegate extends SliverPersistentHeaderDelegate {
  /// The header of [group], [extent] tall.
  PhotoMonthHeaderDelegate({required this.group, required this.extent});

  /// The group.
  final PhotoDateGroup group;

  /// The header height ([PhotoDateHeader.extentFor]).
  final double extent;

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    final pinned = overlapsContent || shrinkOffset > 0;
    return DecoratedBox(
      key: ValueKey('photos-header-${group.label}'),
      decoration: BoxDecoration(
        color: DovoColors.background,
        border: Border(
          bottom: BorderSide(
            color: pinned ? DovoColors.borderBright : DovoColors.background,
            width: DovoBorders.width,
          ),
        ),
      ),
      child: PhotoDateHeader(group: group),
    );
  }

  @override
  bool shouldRebuild(PhotoMonthHeaderDelegate oldDelegate) =>
      oldDelegate.group != group || oldDelegate.extent != extent;
}

/// "Show my photo library" (Q-N8) and, once on, what access allows.
class PhotoLibraryOptInRow extends ConsumerWidget {
  /// The row; [onChanged] turns the library on or off.
  const PhotoLibraryOptInRow({super.key, required this.onChanged});

  /// Called with the new opt-in.
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(photosLibraryOptInProvider);
    final system = ref.watch(systemPhotosControllerProvider);
    final asked = on && system.available && system.opened;
    final blocked = asked &&
        (system.authorization == PhotoLibraryAuthorization.denied ||
            system.authorization == PhotoLibraryAuthorization.restricted);
    final limited = asked && system.limited;
    final subtitle = !on
        ? 'Only photos in Dovo folders are shown. Turn this on to see your device library too.'
        : blocked
            ? 'Photo access is off. Allow it in Settings to see your library.'
            : limited
                ? 'Showing the photos you selected.'
                : 'Your device photos are shown with your Dovo photos.';
    // No top padding: the page's homeTabTopInset alone places it, like every tab's first content;
    // the page gutter on the sides, like the Documents tab's cards (owner 2026-11-22).
    return LayoutBuilder(builder: (context, constraints) {
      final gutter = DovoSpacing.pageInsets(constraints.maxWidth).left;
      return Padding(
        padding: EdgeInsets.fromLTRB(gutter, 0, gutter, DovoSpacing.xs),
        child: DecoratedBox(
          decoration: DovoDepth.card(borderRadius: DovoRadius.controlAll),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            DovoSwitchRow(
              key: const ValueKey('photos-show-library'),
              title: 'Show my photo library',
              subtitle: subtitle,
              value: on,
              leading: const DovoIconTile(DovoIcons.photos),
              onChanged: onChanged,
            ),
            if (blocked || limited)
              Padding(
                padding: const EdgeInsets.fromLTRB(DovoSpacing.md, 0, DovoSpacing.md, DovoSpacing.sm),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: blocked
                      ? DovoButton.secondary(
                          key: const ValueKey('photos-open-settings'),
                          label: 'Open Settings',
                          semanticLabel: 'Open Settings to allow photo access',
                          onPressed: () => ref.read(systemPhotosControllerProvider.notifier).openSettings(),
                        )
                      : DovoButton.ghost(
                          key: const ValueKey('photos-manage-selection'),
                          label: 'Manage selection',
                          semanticLabel: 'Manage the selected photos',
                          onPressed: () => ref.read(systemPhotosControllerProvider.notifier).manageLimitedSelection(),
                        ),
                ),
              ),
          ]),
        ),
      );
    });
  }
}

/// The header of one date group.
class PhotoDateHeader extends StatelessWidget {
  /// The header of [group].
  const PhotoDateHeader({super.key, required this.group});

  /// The group.
  final PhotoDateGroup group;

  /// The header height at [textScaler]: one line of the headline style plus padding, ≥ 44.
  static double extentFor(TextScaler textScaler) {
    final line = textScaler.scale(DovoTextStyles.headline.fontSize!) * 1.4;
    final h = line + 2 * DovoSpacing.md;
    return h < DovoSpacing.minTapTarget ? DovoSpacing.minTapTarget : h.ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final count = group.count == 1 ? '1 photo' : '${group.count} photos';
    return Semantics(
      header: true,
      label: '${group.label}, $count',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            group.label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: DovoTextStyles.headline.copyWith(height: 1.2),
          ),
        ),
      ),
    );
  }
}

/// The semantics label of a cell.
String photoCellLabel(PhotoGridItem photo) {
  final d = photo.date.toLocal();
  final date = '${d.day} ${photoMonthName(d.month)} ${d.year}';
  final base = photo.name.isEmpty ? 'Photo, $date' : 'Photo ${photo.name}, $date';
  final badges = photo.badges.semanticsLabel;
  return badges.isEmpty ? base : '$base, $badges';
}

/// One photo of the grid: its thumbnail (HOM-04), centre-cropped to the cell.
class PhotoGridCell extends ConsumerWidget {
  /// The cell of [photo], [cellWidth] wide; [item] is the photo as a Home selection item.
  const PhotoGridCell({super.key, required this.photo, required this.cellWidth, this.onTap, this.onLongPress, this.item});

  /// The photo.
  final PhotoGridItem photo;

  /// The column width (picks the thumbnail size class).
  final double cellWidth;

  /// Opens it.
  final VoidCallback? onTap;

  /// Long press (selection, HOM-12).
  final VoidCallback? onLongPress;

  /// The photo as a Home selection item; null keeps the cell out of the selection marks.
  final MediaItem? item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    final sizeClass = cellWidth * dpr <= ThumbSizeClass.s.pixels ? ThumbSizeClass.s : ThumbSizeClass.m;
    final item = this.item;
    final selection = item == null
        ? (active: false, order: null)
        : ref.watch(homeSelectionProvider.select((s) => (active: s.isActive, order: s.orderOf(item))));
    final picked = selection.order != null;
    final label = photoCellLabel(photo);
    return DovoPressable(
      onTap: onTap,
      onLongPress: onLongPress,
      semanticLabel: picked ? '$label, selected ${selection.order}' : label,
      // Square corners (DESIGN_SYSTEM §10.4): the grid is edge to edge with 2 pt gaps.
      borderRadius: BorderRadius.zero,
      child: ClipRect(
        child: Stack(fit: StackFit.expand, children: [
          LibraryThumbnail(
            itemId: photo.id.value,
            source: photo.thumbSource,
            modifiedAt: photo.modifiedAt,
            sizeClass: sizeClass,
            placeholder: const DovoIcon(DovoIcons.photo, size: 20, color: DovoColors.textMuted),
          ),
          if (photo.isFavourite)
            const PositionedDirectional(
              start: 4,
              bottom: 4,
              child: DovoIcon(DovoIcons.favouriteFilled, size: 14, color: DovoColors.warning),
            ),
          MediaBadgeOverlay(badges: photo.badges, excludeSemantics: true),
          // Selection (owner 2026-11-23): a dim and a red frame inside the cell once picked, and the
          // pick mark at the top end while the Home is selecting.
          if (picked)
            const DecoratedBox(
              decoration: BoxDecoration(
                color: Color(0x33000000),
                border: Border.fromBorderSide(BorderSide(color: DovoColors.primary, width: 3)),
              ),
            ),
          if (selection.active)
            PositionedDirectional(top: 6, end: 6, child: SelectionCheckMark(order: selection.order, size: 22)),
        ]),
      ),
    );
  }
}
