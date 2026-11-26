// OWNER: HOM-17
//
// Settings › Library storage (ARCH v1.2 §5.2, V2-115, V2-V1): how much the Dovo folders hold,
// how much waits in Recently deleted (it still counts, V2-08), and what backups carry. On iOS and
// macOS the library is in device and iCloud backups; on Android the plain note says cloud Auto
// Backup stops at 25 MB per app, so a larger library moves only with a direct device-to-device
// transfer (HOM plan §8.1). The app root hands [buildLibraryStorageSettingsSection] to
// `SettingsSections.libraryStorage` with DOVO_FILES_HOME on.

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../library/files/library_store_providers.dart';
import '../../library/library_format.dart';
import '../../library/library_widgets.dart';
import '../../tools/media_tool_format.dart';

/// For `SettingsSections(libraryStorage: buildLibraryStorageSettingsSection)`.
Widget buildLibraryStorageSettingsSection(BuildContext context) => const LibraryStorageSettingsSection();

/// The Library storage header, the two size rows and the backup note.
class LibraryStorageSettingsSection extends ConsumerWidget {
  const LibraryStorageSettingsSection({super.key});

  static const String header = 'Library storage';
  static const String foldersTitle = 'Dovo folders';
  static const String trashTitle = 'Recently deleted';
  static const String trashSubtitle = 'Kept for 30 days, still uses space';
  static const String appleNote =
      'Dovo folders stay on this device and are included in your device and iCloud backups.';
  // Owner decision 2026-10-22: library/ is out of Google's cloud backup (one app over its 25 MB
  // quota loses its whole cloud backup, player data included) and stays in device transfer.
  static const String androidNote = "Files you import into Dovo folders aren't in Google's cloud backup. "
      'To move them to a new phone, use a phone-to-phone transfer or save them out first.';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usage = ref.watch(libraryStorageUsageProvider) ?? LibraryStorageUsage.empty;
    final android = Theme.of(context).platform == TargetPlatform.android;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const DovoLibrarySectionHeader(header),
        DovoLibraryGroup(
          children: [
            _SizeRow(
              key: const ValueKey('library-storage-folders'),
              icon: DovoIcons.folder,
              title: foldersTitle,
              subtitle: formatCount(usage.liveCount, 'file'),
              bytes: usage.liveBytes,
            ),
            _SizeRow(
              key: const ValueKey('library-storage-trash'),
              icon: DovoIcons.delete,
              title: trashTitle,
              subtitle: usage.trashedCount == 0 ? trashSubtitle : '${formatCount(usage.trashedCount, 'file')} · $trashSubtitle',
              bytes: usage.trashedBytes,
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(DovoSpacing.xs, DovoSpacing.sm, DovoSpacing.xs, 0),
          child: Text(android ? androidNote : appleNote, style: DovoTextStyles.caption),
        ),
      ],
    );
  }
}

class _SizeRow extends StatelessWidget {
  const _SizeRow({super.key, required this.icon, required this.title, required this.subtitle, required this.bytes});

  final IconData icon;
  final String title;
  final String subtitle;
  final int bytes;

  @override
  Widget build(BuildContext context) {
    final size = formatDataSize(bytes);
    return Semantics(
      container: true,
      label: '$title, $size, $subtitle',
      excludeSemantics: true,
      child: DovoLibraryRow(
        leading: DovoIconTile(icon, size: 40),
        title: title,
        subtitle: subtitle,
        subtitleMaxLines: 2,
        // The row leaves 4 pt for trailing buttons (which pad themselves); the size gets the other
        // 8 so it sits as far from the right edge as the icon tile does from the left.
        trailing: Padding(
          padding: const EdgeInsetsDirectional.only(end: DovoSpacing.sm),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 96),
            child: Text(
              size,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: DovoTextStyles.caption.copyWith(color: DovoColors.textPrimary),
            ),
          ),
        ),
      ),
    );
  }
}
