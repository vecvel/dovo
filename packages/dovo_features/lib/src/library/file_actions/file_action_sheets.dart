// OWNER: HOM-22
// EXTENDED: HOM-28 (a PDF's menu lists "Organise pages" and "Merge with…" when the page tools are
// wired.)
// EXTENDED: HOM-30 (a PDF's menu lists "Sign…" when a sign handler is wired.)
// EXTENDED: MI-01 (the File info sheet of a file with a local path ends with "More details", which
// opens Media info with that file.)
//
// The sheets of the file actions (ARCH v1.2 §1.4, V2-118; HOM plan §8.3), kit components only:
// the single-file menu (long-press menus and viewer toolbars call [showFileActionsMenu]), the
// Dovo folder picker of Copy to… and Move to…, and the File info sheet (type, size, dates,
// page count, dimensions or duration, where it came from).

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../tools/dovo_media_info_screen.dart' show openMediaInfo;
import 'file_action_providers.dart';
import 'file_action_runner.dart';
import 'media_rewrap_port.dart';

/// The single-file actions [item] gets with [port] (null: nothing can leave the app);
/// [pdfTools] adds "Organise pages" and "Merge with…" for a PDF (HOM-28), [canCompress]
/// "Compress…" (HOM-31), [canSign] "Sign…" (HOM-30).
List<FileAction> fileMenuActions(MediaItem item, FileOutPort? port,
    {bool pdfTools = false, bool canCompress = false, bool canSign = false, bool canRewrap = false}) {
  final caps = port?.capabilities ?? FileOutCapabilities.none;
  return fileActionsFor(
    FileActionTarget.of(item),
    canShare: caps.canShare,
    canOpenIn: caps.canOpenIn,
    canSaveOut: caps.primarySaveTarget != null,
    canSaveToPhotos: caps.canSaveToPhotos,
    canPdfTools: pdfTools,
    canCompress: canCompress,
    canSign: canSign,
    canRewrap: canRewrap,
  );
}

/// Shows the file menu of [item] and runs the chosen action. [anchor] places share and open-in
/// popovers on iPad and macOS (defaults to the caller's widget).
Future<void> showFileActionsMenu(BuildContext context, WidgetRef ref, MediaItem item, {OutAnchor? anchor}) async {
  final where = anchor ?? anchorOf(context);
  final chosen = await showDovoSheet<FileAction>(
    context,
    title: item.name,
    builder: (sheetContext) => Consumer(builder: (context, ref, _) {
      final port = ref.watch(fileOutPortProvider);
      final actions = fileMenuActions(
        item,
        port,
        pdfTools: ref.watch(pdfPageToolsHandlerProvider) != null,
        canCompress: ref.watch(compressPdfHandlerProvider) != null,
        canSign: ref.watch(signPdfHandlerProvider) != null,
        canRewrap: ref.watch(mediaRewrapPortProvider) != null,
      );
      final favourite = ref.watch(libraryFileActionsProvider)?.liveEntry(item.id)?.isFavourite ?? false;
      void pick(FileAction action) => Navigator.of(sheetContext).pop(action);
      Widget row(FileAction action) => DovoListTile(
            key: ValueKey(fileActionId(action)),
            dense: true,
            leading: DovoIconTile(
              fileActionIcon(action, favourite: favourite),
              color: action == FileAction.delete ? DovoColors.errorLight : DovoColors.primaryLight,
            ),
            title: fileActionLabel(action, capabilities: port?.capabilities, favourite: favourite),
            destructive: action == FileAction.delete,
            borderRadius: BorderRadius.zero,
            onTap: () => pick(action),
          );
      // The quick actions in one row, the rest in short grouped cards (owner 2026-11-27): a PDF's
      // thirteen actions fit without scrolling and the sheet stays well below the status bar.
      final quick = [for (final a in _quickActions) if (actions.contains(a)) a];
      final groups = [
        for (final group in _actionGroups) [for (final a in group) if (actions.contains(a)) a],
      ].where((g) => g.isNotEmpty).toList();
      return SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (quick.isNotEmpty)
              Row(
                key: const ValueKey('file-actions-quick'),
                children: [
                  for (final action in quick)
                    Expanded(
                      child: _QuickAction(
                        key: ValueKey(fileActionId(action)),
                        icon: fileActionIcon(action, favourite: favourite),
                        label: _quickLabel(action, favourite: favourite),
                        semanticLabel: fileActionLabel(action, capabilities: port?.capabilities, favourite: favourite),
                        onTap: () => pick(action),
                      ),
                    ),
                ],
              ),
            for (final (i, group) in groups.indexed) ...[
              if (i > 0 || quick.isNotEmpty) const SizedBox(height: DovoSpacing.md),
              DovoGroupedList(children: [for (final action in group) row(action)]),
            ],
          ],
        ),
      );
    }),
  );
  if (chosen == null || !context.mounted) return;
  await runFileAction(context, ref, chosen, [item], anchor: where);
}

/// The file menu's quick row: leaving the app and Favourite, as round buttons.
const _quickActions = [FileAction.share, FileAction.openIn, FileAction.saveOut, FileAction.favourite];

/// The file menu's cards under the quick row, in order: the type's tools, the file, Delete.
const _actionGroups = [
  [FileAction.organisePages, FileAction.mergeWith, FileAction.signPdf, FileAction.compressPdf, FileAction.saveToPhotos, FileAction.saveAsMp4],
  [FileAction.rename, FileAction.moveTo, FileAction.copyTo, FileAction.info],
  [FileAction.delete],
];

/// The short label under a quick button.
String _quickLabel(FileAction action, {required bool favourite}) => switch (action) {
      FileAction.share => 'Share',
      FileAction.openIn => 'Open in',
      FileAction.saveOut => 'Save',
      FileAction.favourite => favourite ? 'Favourited' : 'Favourite',
      _ => fileActionLabel(action, favourite: favourite),
    };

/// One quick button: a round icon over a short label.
class _QuickAction extends StatelessWidget {
  const _QuickAction({super.key, required this.icon, required this.label, required this.semanticLabel, required this.onTap});

  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: semanticLabel,
        excludeSemantics: true,
        child: DovoPressable(
          onTap: onTap,
          borderRadius: DovoRadius.mdAll,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: const BoxDecoration(color: DovoColors.surface, shape: BoxShape.circle),
                  alignment: Alignment.center,
                  child: DovoIcon(icon, size: 22, color: DovoColors.textPrimary),
                ),
                const SizedBox(height: DovoSpacing.xs + 2),
                Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
              ],
            ),
          ),
        ),
      );
}

/// Shows the Dovo folders and resolves to the one picked (null when dismissed). [current]
/// marks the folder the items are in (Move to… can't pick it).
Future<FolderChoice?> showFolderPicker(BuildContext context, List<FolderChoice> choices, {required String title, FolderId? current}) =>
    showDovoSheet<FolderChoice>(
      context,
      title: title,
      builder: (sheetContext) => choices.isEmpty
          ? const DovoEmptyState(icon: DovoIcons.folderOff, title: 'No folders yet')
          : ListView(
              key: const ValueKey('file-folder-picker'),
              shrinkWrap: true,
              children: [
                for (final c in choices)
                  Padding(
                    padding: EdgeInsets.only(left: DovoSpacing.md * c.depth.clamp(0, 4)),
                    child: DovoListTile(
                      key: ValueKey('file-folder-${c.id.value}'),
                      leading: const DovoIconTile(DovoIcons.folder),
                      title: c.name,
                      subtitle: c.depth > 0 ? c.path.sublist(0, c.path.length - 1).join(' › ') : null,
                      semanticLabel: c.label,
                      enabled: c.id != current,
                      selected: c.id == current,
                      onTap: c.id == current ? null : () => Navigator.of(sheetContext).pop(c),
                    ),
                  ),
              ],
            ),
    );

String _bytes(int n) {
  if (n < 1024) return '$n B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var v = n / 1024;
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[u]}';
}

String _date(DateTime d) {
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final l = d.toLocal();
  final hh = l.hour.toString().padLeft(2, '0');
  final mm = l.minute.toString().padLeft(2, '0');
  return '${l.day} ${months[l.month - 1]} ${l.year}, $hh:$mm';
}

String _duration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(h > 0 ? 2 : 1, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// The rows of the File info sheet for [info], label first.
List<(String, String)> fileInfoRows(FileInfo info) => [
      ('Type', info.typeLabel),
      if (info.sizeBytes case final size?) ('Size', _bytes(size)),
      if (info.width != null && info.height != null) ('Dimensions', '${info.width} × ${info.height}'),
      if (info.duration case final d? when d > Duration.zero) ('Duration', _duration(d)),
      if (info.frameRate case final fps?) ('Frame rate', '${fps.toStringAsFixed(fps.truncateToDouble() == fps ? 0 : 2)} fps'),
      if (info.pageCount case final pages?) ('Pages', '$pages'),
      if (info.camera case final camera?) ('Camera', camera),
      if (info.takenAt case final taken?) ('Taken', _date(taken)),
      if (info.addedAt case final added?) ('Added', _date(added)),
      ('Modified', _date(info.modifiedAt)),
      if (info.lastOpenedAt case final opened?) ('Last opened', _date(opened)),
      if (info.folderPath.isNotEmpty) ('Folder', info.folderPath.join(' › ')),
      if (info.source case final source?) ('Came from', sourceLabel(source)),
      if (info.readOnly) ('Access', 'Read-only'),
    ];

/// Shows the File info sheet of [item].
Future<void> showFileInfoSheet(BuildContext context, WidgetRef ref, MediaItem item) {
  final actions = ref.read(libraryFileActionsProvider);
  final info = actions?.info(item) ?? LibraryFileActions.itemInfo(item);
  return showDovoSheet<void>(
    context,
    title: 'File info',
    builder: (context) => SingleChildScrollView(
      key: const ValueKey('file-info-sheet'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.sm),
            child: Text(
              info.name,
              style: DovoTextStyles.headline.copyWith(color: DovoColors.foregroundOn(DovoColors.surfaceElevated)),
            ),
          ),
          for (final (label, value) in fileInfoRows(info))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xxs),
              child: Semantics(
                label: '$label: $value',
                excludeSemantics: true,
                child: Wrap(
                  spacing: DovoSpacing.sm,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 96),
                      child: Text(label, style: DovoTextStyles.bodySecondary.copyWith(color: DovoColors.textSecondary)),
                    ),
                    Text(value, style: DovoTextStyles.body.copyWith(color: DovoColors.textPrimary)),
                  ],
                ),
              ),
            ),
          if (localPathOf(item.uri) case final path?)
            Padding(
              padding: const EdgeInsets.only(top: DovoSpacing.md),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: DovoButton.secondary(
                  key: const ValueKey('file-info-more-details'),
                  label: 'More details',
                  icon: DovoIcons.mediaInfo,
                  size: DovoButtonSize.sm,
                  onPressed: () => openMediaInfo(context, path),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

