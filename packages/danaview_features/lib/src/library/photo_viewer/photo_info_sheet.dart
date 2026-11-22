// OWNER: HOM-11
//
// The photo viewer's info sheet (ARCH v1.2 V2-106, §1.4; BUILD_PLAN HOM-11): a kit sheet listing
// [photoInfoRows] as label/value pairs. Values wrap (never clip) and the sheet scrolls, so nothing
// overflows at 280–1280 px and text scale 0.85–1.35; each row is one semantics node reading
// "Label: value". It stays live: it watches [photoInfoProvider], so a favourite or rename made
// meanwhile shows at once.
// EXTENDED: MI-01 (More details opens Media info with the photo: its own file for Danaview and
// desktop photos, a temporary read-only copy of the original for system-library photos, made in
// Media info's staging folder, which is emptied before each copy. No network: an original only in
// iCloud can't be copied and the sheet says so).

import 'dart:async';
import 'dart:io';

import 'package:danaview_library_native/danaview_library_native.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../tools/danaview_media_info_screen.dart' show openMediaInfo;
import '../files/library_store_providers.dart';
import '../photos/photo_grid_item.dart';
import '../sources/system_photos_source.dart';
import 'photo_info.dart';
import 'photo_viewer_entry.dart';

/// Opens Media info with [item]: its file, or for a system-library photo a temporary copy of the
/// original. Shows a toast when the photo can't be read (an original only in iCloud).
Future<void> openPhotoInMediaInfo(BuildContext context, WidgetRef ref, PhotoGridItem item) async {
  final path = resolvePhotoViewerEntry(item, store: ref.read(libraryStoreProvider)).filePath;
  if (path != null) return openMediaInfo(context, path);
  final system = ref.read(systemPhotoLibraryProvider);
  final id = item.id.value;
  final localId = id.startsWith('ph:') || id.startsWith('ms:') ? id.substring(3) : id;
  String? copied;
  if (system != null) {
    final staging = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}danaview_media_info_photo');
    try {
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      staging.createSync(recursive: true);
      copied = (await system.copyAsset(localId, staging.path)).path;
    } on LibraryNativeException {
      copied = null;
    } on FileSystemException {
      copied = null;
    }
  }
  if (!context.mounted) return;
  if (copied == null) {
    DanaviewToast.show(
      context,
      'This photo can’t be read on this device. If it’s in iCloud, download it in Photos first.',
      kind: DanaviewToastKind.error,
      icon: DanaviewIcons.error,
    );
    return;
  }
  return openMediaInfo(context, copied);
}

/// Shows the info sheet of [item].
Future<void> showPhotoInfoSheet(BuildContext context, PhotoGridItem item) => showDanaviewSheet<void>(
      context,
      title: 'File info',
      builder: (context) => PhotoInfoPanel(item: item),
    );

/// The rows of the info sheet (also usable inline, e.g. a side panel on wide screens).
class PhotoInfoPanel extends ConsumerWidget {
  /// The panel of [item].
  const PhotoInfoPanel({super.key, required this.item});

  /// The photo.
  final PhotoGridItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(photoInfoProvider(item));
    return info.when(
      loading: () => const Padding(
        key: ValueKey('photo-info-loading'),
        padding: EdgeInsets.all(DanaviewSpacing.xl),
        child: Center(child: DanaviewSpinner()),
      ),
      error: (_, __) => const Padding(
        key: ValueKey('photo-info-error'),
        padding: EdgeInsets.all(DanaviewSpacing.lg),
        child: Text('This photo’s details can’t be read.', style: TextStyle(color: DanaviewColors.textSecondary)),
      ),
      data: (info) {
        final rows = photoInfoRows(info);
        return SingleChildScrollView(
          key: const ValueKey('photo-info-rows'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final row in rows) _InfoRow(row: row),
              Padding(
                padding: const EdgeInsets.only(top: DanaviewSpacing.md),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: DanaviewButton.secondary(
                    key: const ValueKey('photo-info-more-details'),
                    label: 'More details',
                    icon: DanaviewIcons.mediaInfo,
                    size: DanaviewButtonSize.sm,
                    onPressed: () => unawaited(openPhotoInMediaInfo(context, ref, item)),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.row});

  final PhotoInfoRow row;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return MergeSemantics(
      key: ValueKey('photo-info-${row.id}'),
      child: Semantics(
        label: '${row.label}: ${row.value}',
        excludeSemantics: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.sm),
          child: LayoutBuilder(builder: (context, constraints) {
            final label = Text(
              row.label,
              style: (text.bodySmall ?? const TextStyle()).copyWith(color: DanaviewColors.textSecondary),
            );
            final value = Text(
              row.value,
              softWrap: true,
              style: (text.bodyMedium ?? const TextStyle()).copyWith(color: DanaviewColors.textPrimary),
            );
            // Side by side when there is room, stacked on narrow screens and large text.
            if (constraints.maxWidth < 360) {
              return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [label, const SizedBox(height: 2), value]);
            }
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 128, child: label),
              const SizedBox(width: DanaviewSpacing.md),
              Expanded(child: value),
            ]);
          }),
        ),
      ),
    );
  }
}
