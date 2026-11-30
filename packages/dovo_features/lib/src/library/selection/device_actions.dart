// The device group of the multi-select bar (owner 2026-11-23): photos and videos shown straight
// from the device's library (PhotoKit `ph:`, MediaStore `ms:`) are not Dovo files, so the file
// group offers them nothing. This group gives them "Import to Dovo" (a copy of each original goes
// through the import pipeline into the Library root) and "Share" (a temporary copy of each original goes to
// the share sheet). Originals only in iCloud, or ones the platform refuses, are skipped and counted.
// Nothing here logs names, ids or paths (rule 30).

import 'dart:io';

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_library_native/dovo_library_native.dart' show SystemPhotoCopy;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../file_actions/file_action_providers.dart';
import '../import/import_providers.dart';
import '../sources/system_photos_source.dart';
import 'selection_actions.dart';

/// The id of the device group.
const String deviceSelectionGroupId = 'device';

/// True for an item of the device's own library (not a Dovo file).
bool isDeviceLibraryItem(MediaItem item) {
  final id = item.id.value;
  return id.startsWith('ph:') || id.startsWith('ms:');
}

/// Import to Dovo and Share for the device-library items of the selection; null when it has none.
SelectionActionGroup? deviceSelectionGroup(SelectionActionContext context) {
  final device = context.selection.items.where(isDeviceLibraryItem).toList();
  if (device.isEmpty) return null;
  return SelectionActionGroup(
    id: deviceSelectionGroupId,
    title: 'From your device',
    order: 5,
    actions: [
      SelectionAction(
        id: 'device-import',
        label: device.length == 1 ? 'Import to Dovo' : 'Import ${device.length} to Dovo',
        icon: DovoIcons.import,
        onInvoke: _import,
      ),
      SelectionAction(id: 'device-share', label: 'Share', icon: DovoIcons.share, onInvoke: _share),
    ],
  );
}

/// Copies of the device items of [inv]'s selection in a new temporary folder.
Future<List<({MediaItem item, SystemPhotoCopy copy})>> _copies(SelectionInvocation inv, String folder) async {
  final system = inv.ref.read(systemPhotoLibraryProvider);
  if (system == null) return const [];
  final dir = await Directory.systemTemp.createTemp(folder);
  final out = <({MediaItem item, SystemPhotoCopy copy})>[];
  for (final item in inv.selection.items.where(isDeviceLibraryItem)) {
    try {
      out.add((item: item, copy: await system.copyAsset(item.id.value.substring(3), dir.path)));
    } on Object {
      // Only in iCloud, or refused: counted as skipped.
    }
  }
  return out;
}

Future<void> _import(SelectionInvocation inv) async {
  final context = inv.context;
  final imports = inv.ref.read(importServiceProvider);
  final total = inv.selection.items.where(isDeviceLibraryItem).length;
  inv.clearSelection();
  if (imports == null) return;
  DovoToast.show(context, total == 1 ? 'Importing 1 item…' : 'Importing $total items…', icon: DovoIcons.import);
  final copies = await _copies(inv, 'dovo_device_import_');
  var done = 0;
  for (final c in copies) {
    final result = await imports.result(imports.enqueue(
      ImportSource.file(c.copy.path, displayName: c.item.name, mime: c.copy.mimeType, uti: c.copy.uti, stagedCopy: true),
      duplicates: DuplicatePolicy.skip,
    ));
    if (result.state == ImportItemState.done) done++;
  }
  if (!context.mounted) return;
  final skipped = total - done;
  DovoToast.show(
    context,
    skipped == 0
        ? (done == 1 ? 'Imported 1 item into Dovo' : 'Imported $done items into Dovo')
        : 'Imported $done of $total (already in Dovo or not on this device)',
    kind: skipped == 0 ? DovoToastKind.success : DovoToastKind.info,
    icon: DovoIcons.checkCircle,
  );
}

Future<void> _share(SelectionInvocation inv) async {
  final context = inv.context;
  final port = inv.ref.read(fileOutPortProvider);
  inv.clearSelection();
  if (port == null) return;
  final copies = await _copies(inv, 'dovo_device_share_');
  if (copies.isEmpty) {
    if (context.mounted) DovoToast.show(context, 'These items are not on this device', icon: DovoIcons.info);
    return;
  }
  await port.share([
    for (final c in copies) OutFile(path: c.copy.path, displayName: c.item.name, mime: c.copy.mimeType, uti: c.copy.uti),
  ]);
}
