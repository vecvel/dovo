// OWNER: AIS-26
//
// Helpers of the presets tests: an app-level presets file over MemoryStoreFs (FilePresetStore, as
// EditorBootstrap wires it), AIS-17's transcript rig with that store, the captions panel's Style
// section open, and the sheet opened from its "Presets…" button.

import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor/src/app/editor_providers.dart';
import 'package:dovo_editor/src/editor/contracts/contracts.dart';
import 'package:dovo_editor/src/editor/panels/presets/presets_sheet.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_core/testing.dart';
import 'package:dovo_render/plan.dart';

import '../../support/support.dart';
import '../rich_text/rich_text_rig.dart';

export '../rich_text/rich_text_rig.dart';

/// App roots of the in-memory file system.
const StoreRoots presetRoots = StoreRoots(support: '/mem/support', cache: '/mem/cache', documents: '/mem/documents');

/// An app's support directory in memory: every [store] reads and writes the same presets file.
final class PresetsWorld {
  /// Creates the world.
  PresetsWorld() {
    for (final d in [presetRoots.support, presetRoots.cache, presetRoots.documents]) {
      memory.mkdirs(d);
    }
  }

  /// The file system.
  final MemoryStoreFs memory = MemoryStoreFs(clock: () => DateTime.utc(2026, 11, 22, 9));

  int _seed = 7;

  /// A new store instance over the same file (as after an app restart).
  FilePresetStore store() => FilePresetStore(
        roots: presetRoots,
        fs: memory,
        deleter: OwnedFileDeleter(presetRoots, fs: memory, assertOnViolation: false),
        clock: () => DateTime.utc(2026, 11, 22, 9, _seed),
        random: Random(_seed++),
      );

  /// Whether the presets file exists.
  bool get hasFile => memory.peek(FilePresetStore.pathOf(presetRoots)) != null;
}

/// The root override that wires [store] (EditorBootstrap's job in the app).
List<Override> presetOverrides(PresetStore store) => [subtitlePresetStoreProvider.overrideWithValue(store)];

/// The Style section of lane T.
const SubtitlesInspector styleRoute = SubtitlesInspector(track: Tr.t, section: SubtitlesPanelSection.style);

/// Pumps the transcript rig with [store] (none: unwired) and the Style section of lane T open.
Future<TranscriptRig> pumpPresetsRig(WidgetTester tester, {PresetStore? store, EditorSurface surface = const EditorSurface(Size(1280, 900))}) async {
  final rig = await TranscriptRig.pump(tester, surface: surface, open: styleRoute, overrides: store == null ? const [] : presetOverrides(store));
  await rig.real(() async {});
  return rig;
}

/// Opens the presets sheet from the Style section's "Presets…" and settles.
Future<void> openSheet(TranscriptRig rig) async {
  await tapKey(rig.tester, PresetsKeys.open);
  await rig.real(() async {});
  await rig.tester.pumpAndSettle();
}

/// Runs [body] with real async (store I/O), then settles.
Future<void> settle(TranscriptRig rig, [Future<void> Function()? body]) async {
  await rig.real(body ?? () async {});
  await rig.tester.pumpAndSettle();
}

/// [project] after [commands] (each must change it).
EditProject applied(EditProject project, List<EditCommand> commands) {
  final edit = EditSession(project, ids: SeededIdGenerator(5));
  for (final c in commands) {
    final out = edit.apply(c);
    if (!out.changed) throw StateError('$c -> $out');
  }
  return edit.committedProject;
}

/// The subtitle data of lane [track] in [project].
SubtitleTrackData laneData(EditProject project, [TrackId track = Tr.t]) => project.tracks.firstWhere((t) => t.id == track).subtitle!;

/// An imported font id that no library has.
const String missingFontId = 'usr_0123456789abcdef';
