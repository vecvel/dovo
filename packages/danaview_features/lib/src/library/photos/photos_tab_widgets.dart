// OWNER: HOM-10
//
// Pieces of the Photos tab (ARCH v1.2 §1.4, V2-103, V2-108; Q-N8): the album selection, the
// floating zoom pill, the "Show my photo library" opt-in row with its access states, the pinned
// date-group header and the square photo cell. Kit components only, Figtree through the kit theme, dark surfaces, targets
// ≥ 44 px, semantics labels on every control; every text is one line with an ellipsis or wraps
// inside a scrollable, so nothing overflows at 280–1280 px and text scale 0.85–1.35.

import 'dart:async';

import 'package:danaview_library_native/danaview_library_native.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../badges/media_badge_overlay.dart';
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
  static const double height = DanaviewSpacing.minTapTarget;

  /// The current level.
  final int density;

  /// Called with the new level.
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final densest = photoGridDensityTargets.length - 1;
    Widget circle(Widget button) => DecoratedBox(
          decoration: DanaviewDepth.card(
            color: DanaviewColors.surfaceElevated.withValues(alpha: 0.92),
            borderRadius: DanaviewRadius.capsuleAll,
            shadows: DanaviewShadows.soft,
          ),
          child: SizedBox.square(dimension: height, child: Center(child: button)),
        );
    return Row(
      key: const ValueKey('photos-zoom-pill'),
      mainAxisSize: MainAxisSize.min,
      children: [
        circle(DanaviewIconButton(
          key: const ValueKey('photos-density-smaller'),
          icon: DanaviewIcons.zoomOut,
          tooltip: 'Smaller photos',
          semanticLabel: 'Show smaller photos',
          onPressed: density < densest ? () => onChanged(density + 1) : null,
        )),
        const SizedBox(width: DanaviewSpacing.sm),
        circle(DanaviewIconButton(
          key: const ValueKey('photos-density-larger'),
          icon: DanaviewIcons.zoomIn,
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
        color: DanaviewColors.background,
        border: Border(
          bottom: BorderSide(
            color: pinned ? DanaviewColors.borderBright : DanaviewColors.background,
            width: DanaviewBorders.width,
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
        ? 'Only photos in Danaview folders are shown. Turn this on to see your device library too.'
        : blocked
            ? 'Photo access is off. Allow it in Settings to see your library.'
            : limited
                ? 'Showing the photos you selected.'
                : 'Your device photos are shown with your Danaview photos.';
    // No top padding: the page's homeTabTopInset alone places it, like every tab's first content;
    // the page gutter on the sides, like the Documents tab's cards (owner 2026-11-22).
    return LayoutBuilder(builder: (context, constraints) {
      final gutter = DanaviewSpacing.pageInsets(constraints.maxWidth).left;
      return Padding(
        padding: EdgeInsets.fromLTRB(gutter, 0, gutter, DanaviewSpacing.xs),
        child: DecoratedBox(
          decoration: DanaviewDepth.card(borderRadius: DanaviewRadius.controlAll),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            DanaviewSwitchRow(
              key: const ValueKey('photos-show-library'),
              title: 'Show my photo library',
              subtitle: subtitle,
              value: on,
              leading: const DanaviewIconTile(DanaviewIcons.photos),
              onChanged: onChanged,
            ),
            if (blocked || limited)
              Padding(
                padding: const EdgeInsets.fromLTRB(DanaviewSpacing.md, 0, DanaviewSpacing.md, DanaviewSpacing.sm),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: blocked
                      ? DanaviewButton.secondary(
                          key: const ValueKey('photos-open-settings'),
                          label: 'Open Settings',
                          semanticLabel: 'Open Settings to allow photo access',
                          onPressed: () => ref.read(systemPhotosControllerProvider.notifier).openSettings(),
                        )
                      : DanaviewButton.ghost(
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
    final line = textScaler.scale(DanaviewTextStyles.headline.fontSize!) * 1.4;
    final h = line + 2 * DanaviewSpacing.md;
    return h < DanaviewSpacing.minTapTarget ? DanaviewSpacing.minTapTarget : h.ceilToDouble();
  }

  @override
  Widget build(BuildContext context) {
    final count = group.count == 1 ? '1 photo' : '${group.count} photos';
    return Semantics(
      header: true,
      label: '${group.label}, $count',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.md),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            group.label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: DanaviewTextStyles.headline.copyWith(height: 1.2),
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
class PhotoGridCell extends StatelessWidget {
  /// The cell of [photo], [cellWidth] wide.
  const PhotoGridCell({super.key, required this.photo, required this.cellWidth, this.onTap, this.onLongPress});

  /// The photo.
  final PhotoGridItem photo;

  /// The column width (picks the thumbnail size class).
  final double cellWidth;

  /// Opens it.
  final VoidCallback? onTap;

  /// Long press (selection, HOM-12).
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    final sizeClass = cellWidth * dpr <= ThumbSizeClass.s.pixels ? ThumbSizeClass.s : ThumbSizeClass.m;
    return DanaviewPressable(
      onTap: onTap,
      onLongPress: onLongPress,
      semanticLabel: photoCellLabel(photo),
      // Square corners (DESIGN_SYSTEM §10.4): the grid is edge to edge with 2 pt gaps.
      borderRadius: BorderRadius.zero,
      child: ClipRect(
        child: Stack(fit: StackFit.expand, children: [
          LibraryThumbnail(
            itemId: photo.id.value,
            source: photo.thumbSource,
            modifiedAt: photo.modifiedAt,
            sizeClass: sizeClass,
            placeholder: const DanaviewIcon(DanaviewIcons.photo, size: 20, color: DanaviewColors.textMuted),
          ),
          if (photo.isFavourite)
            const PositionedDirectional(
              start: 4,
              bottom: 4,
              child: DanaviewIcon(DanaviewIcons.favouriteFilled, size: 14, color: DanaviewColors.warning),
            ),
          MediaBadgeOverlay(badges: photo.badges, excludeSemantics: true),
        ]),
      ),
    );
  }
}
