// The photo tools' side in dovo_features (the tools live in dovo_photo, which may not import
// dovo_features): the port they pick, save and open through, and the library selection bar's
// "Photo tools" group. The app root overrides dovo_photo's port with [editHubQuickToolsPortProvider]
// (lib/wiring/files_home_wiring.dart) and adds [photoToolsSelectionGroup] while a tool is built.
//
// * Picking: the hub's picker sheet (the library's photos, "From Photos" and "From Files", device
//   picks imported into the library first).
// * Saving into Dovo: the import queue, next to the original; out of Dovo: the file-out port (Save
//   to Photos, Save to Files or Downloads, share).
// * Opening saved photos: the photo viewer on them; thumbnails: the library's.
// * The tools the hub runs itself (Rotate photo, Photos to PDF) on photos chosen in a Photo tools
//   sheet: the hub's flows ([runEditHubShellPhotoTool]).
//
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

import 'dart:async';

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart'
    show
        QuickToolAccepts,
        QuickToolId,
        QuickToolInput,
        QuickToolsPort,
        importQuickToolOutputs,
        quickToolsProvider,
        showQuickToolChooser;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/file_actions/file_action_providers.dart' show fileOutPortProvider;
import '../library/files/library_store_providers.dart' show libraryStoreProvider;
import '../library/import/import_providers.dart' show importServiceProvider;
import '../library/photos/photo_viewer_launch.dart' show openPhotoViewer;
import '../library/photos/photos_tab_providers.dart' show readDovoPhotos;
import '../library/selection/selection_actions.dart';
import '../library/thumbs/library_thumbnail.dart' show LibraryThumbnail;
import '../library/thumbs/thumb_key.dart' show ThumbSizeClass;
import 'edit_hub_flows.dart' show pickEditHubQuickToolInputs, runEditHubShellPhotoTool;
import 'edit_hub_providers.dart' show editHubActionsProvider, editHubPhotoToolsProvider;

/// The photo tools' port over the library and the app's file flows; empty without a library.
final editHubQuickToolsPortProvider = Provider<QuickToolsPort>((ref) {
  final store = ref.watch(libraryStoreProvider);
  if (store == null) return const QuickToolsPort();
  final imports = ref.watch(importServiceProvider);
  return QuickToolsPort(
    pick: (context, {required title, required multiple, min = 1, accepts = QuickToolAccepts.photos}) => pickEditHubQuickToolInputs(
      context,
      ref.read(editHubActionsProvider),
      store,
      title: title,
      multiple: multiple,
      min: min,
      accepts: accepts,
    ),
    saveToLibrary: imports == null ? null : (items) => importQuickToolOutputs(imports, items),
    fileOut: ref.watch(fileOutPortProvider),
    openSaved: (context, entries) {
      // In the order the tool made them (tile 1 first), not the library's newest-first order.
      final byId = {for (final p in readDovoPhotos(store)) p.id.value: p};
      final photos = [for (final e in entries) if (byId[e.id.value] case final p?) p];
      return openPhotoViewer(context, photos, 0);
    },
    thumbnail: _thumbnail,
    shellTools: [
      for (final tool in ref.watch(editHubPhotoToolsProvider))
        if (tool.id == QuickToolId.rotate || tool.id == QuickToolId.photosToPdf) tool,
    ],
    runShellTool: (context, tool, inputs) => runEditHubShellPhotoTool(context, tool, [
      for (final input in inputs)
        if (input.entryId case final id?)
          if (store.reader.entry(id) case final entry? when !entry.isTrashed) entry,
    ]),
  );
}, name: 'editHubQuickToolsPortProvider');

Widget _thumbnail(QuickToolInput input, {required double size}) => SizedBox.square(
      dimension: size,
      child: LibraryThumbnail(
        itemId: input.entryId?.value ?? input.path,
        source: input.path,
        modifiedAt: input.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
        sizeClass: ThumbSizeClass.s,
        placeholder: const DovoIcon(DovoIcons.photo, size: 20, color: DovoColors.textSecondary),
      ),
    );

/// The selection bar's "Photo tools" for a selection of Dovo photos: the tools that take that many
/// photos, then the chosen tool's screen on them.
SelectionActionGroup? photoToolsSelectionGroup(SelectionActionContext context) {
  final items = context.selection.items;
  if (items.isEmpty || !items.every((i) => i is PhotoMediaItem && EntryId.tryParse(i.id.value) != null)) return null;
  return SelectionActionGroup(
    id: 'photo-tools',
    title: 'Photo tools',
    order: 20,
    actions: [
      SelectionAction(
        id: 'photo-tools',
        label: 'Photo tools',
        icon: DovoIcons.photoTools,
        onInvoke: (inv) => unawaited(_openTools(inv)),
      ),
    ],
  );
}

Future<void> _openTools(SelectionInvocation inv) async {
  final store = inv.ref.read(libraryStoreProvider);
  if (store == null) return;
  final inputs = [
    for (final item in inv.selection.items)
      if (EntryId.tryParse(item.id.value) case final id?)
        if (store.reader.entry(id) case final entry? when !entry.isTrashed)
          QuickToolInput.ofEntry(entry, store.paths.entryFile(entry.id, entry.displayName)),
  ];
  if (inputs.isEmpty) return;
  await showQuickToolChooser(inv.context, inv.ref.read(quickToolsProvider), inputs);
}
