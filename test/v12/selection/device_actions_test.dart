// Photos straight from the device's library (PhotoKit `ph:`, MediaStore `ms:`) get "Import to
// Dovo" and "Share" in the selection bar; Dovo files do not (owner 2026-11-23).
import 'package:dovo_features/src/library/home/home_callbacks.dart';
import 'package:dovo_features/src/library/selection/device_actions.dart';
import 'package:dovo_features/src/library/selection/selection_actions.dart';
import 'package:dovo_features/src/library/selection/selection_model.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'selection_fixtures.dart';

PhotoMediaItem _device(String id) => PhotoMediaItem(
      id: ItemId.opaque(id),
      uri: id,
      name: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      modifiedAt: fixtureDate,
      width: 4032,
      height: 3024,
    );

SelectionActionGroup? _group(List<MediaItem> items) => deviceSelectionGroup(
      SelectionActionContext(selection: HomeSelection.of(items), callbacks: const HomeCallbacks(), platform: TargetPlatform.iOS),
    );

void main() {
  test('device library items are told apart from Dovo files', () {
    expect(isDeviceLibraryItem(_device('ph:ABC/L0/001')), isTrue);
    expect(isDeviceLibraryItem(_device('ms:42')), isTrue);
    expect(isDeviceLibraryItem(photo(1)), isFalse);
  });

  test('Import to Dovo and Share for device photos, counting only them', () {
    final g = _group([_device('ph:A'), photo(1), _device('ph:B')])!;
    expect(g.id, deviceSelectionGroupId);
    expect(g.actions.map((a) => a.id), ['device-import', 'device-share']);
    expect(g.actions.first.label, 'Import 2 to Dovo');
    expect(_group([_device('ph:A')])!.actions.first.label, 'Import to Dovo');
  });

  test('no group for a selection of Dovo files only', () {
    expect(_group([photo(1), video(1)]), isNull);
  });
}
