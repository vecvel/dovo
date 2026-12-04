// The banner under the editor's top bar for the downloadable fonts the open project uses
// (ENGINE_TODO §7.5): while they download it says so with the progress; when a download failed
// (offline, server) it says which way the text shows until then (Figtree) and that export waits,
// with Try again. Nothing shows once every font is ready. The downloads themselves start from
// [projectContentFontsProvider] when the editor opens.

import 'dart:async';

import 'package:dovo_render/plan.dart' show ProjectId;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/strings/text_strings.dart';
import '../editor_scope.dart';
import 'content_font_store.dart';

/// The project-fonts download banner (file header).
class FontDownloadBanner extends ConsumerWidget {
  /// Creates the banner for the project of the nearest `EditorScope` (or [projectId]).
  const FontDownloadBanner({super.key, this.projectId});

  /// The project, when not below an `EditorScope`.
  final ProjectId? projectId;

  /// The banner's key.
  static const ValueKey<String> bannerKey = ValueKey<String>('font-download-banner');

  /// The Try again button's key.
  static const ValueKey<String> retryKey = ValueKey<String>('font-download-retry');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = projectId ?? EditorScope.maybeIdOf(context);
    if (id == null) return const SizedBox.shrink();
    final ids = ref.watch(projectContentFontsProvider(id));
    final store = ref.watch(contentFontStoreProvider);
    if (ids.isEmpty || store == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final statuses = [
          for (final f in ids)
            if (!store.statusOf(f).isReady) store.statusOf(f),
        ];
        if (statuses.isEmpty) return const SizedBox.shrink();
        final failed = statuses.where((s) => s.state == ContentFontState.failed).toList();
        final count = statuses.length;
        final String title;
        final String? hint;
        if (failed.isEmpty) {
          title = TextStrings.projectFontsDownloading(count);
          hint = null;
        } else {
          title = TextStrings.projectFontsMissing(failed.length);
          hint = failed.any((s) => s.isOffline) ? TextStrings.projectFontsOfflineHint : TextStrings.projectFontsFailedHint;
        }
        final progress = failed.isEmpty ? statuses.fold<double>(0, (sum, s) => sum + s.progress) / count : null;
        return Padding(
          key: bannerKey,
          padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.sm, vertical: DovoSpacing.xs),
          child: Semantics(
            container: true,
            liveRegion: true,
            label: hint == null ? title : '$title. $hint',
            child: DovoSurface(
              color: DovoColors.surfaceElevated,
              padding: const EdgeInsets.fromLTRB(DovoSpacing.md, DovoSpacing.xs, DovoSpacing.xs, DovoSpacing.xs),
              child: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: DovoSpacing.sm),
                    child: DovoIcon(
                      failed.isEmpty ? DovoIcons.download : DovoIcons.cloudOff,
                      size: 18,
                      color: DovoColors.textSecondary,
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
                      child: ExcludeSemantics(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600, color: DovoColors.textPrimary),
                            ),
                            if (hint != null) ...[
                              const SizedBox(height: 2),
                              Text(
                                hint,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary),
                              ),
                            ],
                            if (progress != null) ...[
                              const SizedBox(height: DovoSpacing.xs),
                              DovoProgressBar(value: progress, height: 2),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (failed.isNotEmpty)
                    DovoButton.text(
                      key: retryKey,
                      label: TextStrings.fontsTryAgain,
                      size: DovoButtonSize.sm,
                      onPressed: () => unawaited(store.ensureAllReady(ids)),
                    )
                  else
                    const SizedBox(width: DovoSpacing.sm),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
