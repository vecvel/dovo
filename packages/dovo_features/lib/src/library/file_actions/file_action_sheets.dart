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

import 'dart:async';

import 'package:dovo_library/core.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../share/wifi_share_entries.dart' show wifiShareOffered;
import '../../share/wifi_share_items.dart' show wifiShareKindOf;
import '../../share/wifi_share_sheets.dart' show WifiShareLabels, shareOnWifi;
import '../../more/tools/dovo_media_info_screen.dart' show openMediaInfo;
import 'file_action_providers.dart';
import 'file_action_runner.dart';

/// The single-file actions [item] gets with [port] (null: nothing can leave the app);
/// [pdfTools] adds "Organise pages" and "Merge with…" for a PDF (HOM-28), [canCompress]
/// "Compress…" (HOM-31), [canSign] "Sign…" (HOM-30), [canPdfToPhotos] "Save pages as photos".
List<FileAction> fileMenuActions(MediaItem item, FileOutPort? port,
    {bool pdfTools = false, bool canCompress = false, bool canSign = false, bool canPdfToPhotos = false, bool canRewrap = false}) {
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
    canPdfToPhotos: canPdfToPhotos,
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
        canPdfToPhotos: ref.watch(pdfToPhotosHandlerProvider) != null,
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
      // Grouped cards (owner 2026-11-27): sharing and Favourite, the type's tools, the file, Delete.
      // The sheet scrolls when the cards are taller than its cap.
      final canWifiShare = wifiShareOffered(ref) && wifiShareKindOf(item) != null;
      final groups = [
        for (final group in _actionGroups)
          [
            for (final a in group)
              if (actions.contains(a)) a
          ],
      ].where((g) => g.isNotEmpty).toList();
      Widget wifiShareRow() => DovoListTile(
            key: const ValueKey('file-action-wifi-share'),
            dense: true,
            leading: const DovoIconTile(DovoIcons.network, color: DovoColors.primaryLight),
            title: WifiShareLabels.share,
            borderRadius: BorderRadius.zero,
            onTap: () {
              Navigator.of(sheetContext).pop();
              unawaited(shareOnWifi(context, ref, [item]));
            },
          );
      return SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, group) in groups.indexed) ...[
              if (i > 0) const SizedBox(height: DovoSpacing.md),
              DovoGroupedList(
                children: [
                  for (final action in group) row(action),
                  if (i == 0 && canWifiShare) wifiShareRow(),
                ],
              ),
            ],
            if (groups.isEmpty && canWifiShare) DovoGroupedList(children: [wifiShareRow()]),
          ],
        ),
      );
    }),
  );
  if (chosen == null || !context.mounted) return;
  await runFileAction(context, ref, chosen, [item], anchor: where);
}

/// The file menu's cards, in order: sharing and Favourite, the type's tools, the file, Delete.
const _actionGroups = [
  [FileAction.share, FileAction.openIn, FileAction.saveOut, FileAction.favourite],
  [
    FileAction.organisePages,
    FileAction.mergeWith,
    FileAction.signPdf,
    FileAction.compressPdf,
    FileAction.pdfToPhotos,
    FileAction.saveToPhotos,
    FileAction.saveAsMp4
  ],
  [FileAction.rename, FileAction.moveTo, FileAction.copyTo, FileAction.info],
  [FileAction.delete],
];

/// Shows the Library root and live Dovo folders and resolves to the one picked (null when
/// dismissed). When [hasCurrent] is true (or [current] is non-null), marks the destination the
/// items are already in (Move to… can't pick it). When [onCreateFolder] is provided, offers a
/// "New folder" row and rebuilds the list with the returned choices.
Future<FolderChoice?> showFolderPicker(
  BuildContext context,
  List<FolderChoice> choices, {
  required String title,
  FolderId? current,
  bool? hasCurrent,
  Future<List<FolderChoice>?> Function(BuildContext sheetContext)? onCreateFolder,
}) =>
    showDovoSheet<FolderChoice>(
      context,
      title: title,
      builder: (_) => _FolderPickerSheet(
        initialChoices: choices,
        hasCurrent: hasCurrent ?? current != null,
        current: current,
        onCreateFolder: onCreateFolder,
      ),
    );

class _FolderPickerSheet extends StatefulWidget {
  const _FolderPickerSheet({
    required this.initialChoices,
    required this.hasCurrent,
    this.current,
    this.onCreateFolder,
  });

  final List<FolderChoice> initialChoices;
  final bool hasCurrent;
  final FolderId? current;
  final Future<List<FolderChoice>?> Function(BuildContext sheetContext)? onCreateFolder;

  @override
  State<_FolderPickerSheet> createState() => _FolderPickerSheetState();
}

class _FolderPickerSheetState extends State<_FolderPickerSheet> {
  late List<FolderChoice> _choices = List.of(widget.initialChoices);

  Future<void> _createFolder() async {
    final create = widget.onCreateFolder;
    if (create == null) return;
    final updated = await create(context);
    if (updated != null && mounted) {
      setState(() => _choices = List.of(updated));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_choices.isEmpty && widget.onCreateFolder == null) {
      return const DovoEmptyState(icon: DovoIcons.folderOff, title: 'No folders yet');
    }
    return Column(
      key: const ValueKey('file-folder-picker'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.onCreateFolder != null) ...[
          DovoGroupedList(
            children: [
              DovoListTile(
                key: const ValueKey('file-folder-new'),
                leading: const DovoIconTile(DovoIcons.folderAdd),
                title: 'New folder',
                semanticLabel: 'Create new folder',
                onTap: _createFolder,
              ),
            ],
          ),
          if (_choices.isNotEmpty) const SizedBox(height: DovoSpacing.md),
        ],
        if (_choices.isNotEmpty)
          DovoGroupedList(
            children: [
              for (final c in _choices)
                Padding(
                  padding: EdgeInsets.only(left: DovoSpacing.md * c.depth.clamp(0, 4)),
                  child: DovoListTile(
                    key: ValueKey('file-folder-${c.id?.value ?? 'library'}'),
                    leading: const DovoIconTile(DovoIcons.folder),
                    title: c.name,
                    subtitle: c.depth > 0 ? c.path.sublist(0, c.path.length - 1).join(' › ') : null,
                    semanticLabel: c.label,
                    enabled: !(widget.hasCurrent && c.id == widget.current),
                    selected: widget.hasCurrent && c.id == widget.current,
                    onTap: widget.hasCurrent && c.id == widget.current ? null : () => Navigator.of(context).pop(c),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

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
      if (info.frameRate case final fps?)
        ('Frame rate', '${fps.toStringAsFixed(fps.truncateToDouble() == fps ? 0 : 2)} fps'),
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
