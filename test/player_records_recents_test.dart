// Recents lists a Dovo library video however it was played: its row, Continue watching, a video
// playlist or the queue all open it through the player, which records the open.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:io';

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/organise/organise_providers.dart' show recordLibraryOpenProvider;
import 'package:dovo_library/core.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'library_test_utils.dart';

void main() {
  late Directory root;
  late LibraryStore store;
  late FileEntry entry;
  late LibraryTestEnv env;
  late FakePlaybackEngine engine;
  late ProviderContainer container;
  final opened = <EntryId>[];

  setUp(() async {
    root = Directory.systemTemp.createTempSync('dovo_player_recents_');
    store = await LibraryStore.open(root: root.path, background: false);
    entry = await store.write((w, now) {
      final job = w.beginImport(now: now);
      (w.fs.openPart(job.id)..writeFromSync([0, 1, 2])).closeSync();
      return w.commitImport(job.id, const ImportedFileInfo(displayName: 'Sintel.mkv', kind: FileKind.video), now: now);
    });
    env = await LibraryTestEnv.create();
    engine = FakePlaybackEngine();
    await engine.initialize();
    opened.clear();
    container = ProviderContainer(overrides: mergeTestOverrides([
      ...env.overrides,
      playbackEngineProvider.overrideWithValue(engine),
      libraryStoreProvider.overrideWithValue(store),
      recordLibraryOpenProvider.overrideWithValue((id) async => opened.add(id)),
    ]));
  });

  tearDown(() async {
    container.dispose();
    await engine.dispose();
    await env.dispose();
    await store.close();
    root.deleteSync(recursive: true);
  });

  test('playing a library video from anywhere marks it opened in Recents; other files do not', () async {
    final path = store.paths.entryFile(entry.id, entry.displayName);
    await container.read(queueControllerProvider.notifier).playFrom([localRef(path)]);
    await Future<void>.delayed(Duration.zero);
    expect(opened, [entry.id]);

    await container.read(queueControllerProvider.notifier).playFrom([localRef('/videos/elsewhere.mkv')]);
    await Future<void>.delayed(Duration.zero);
    expect(opened, [entry.id], reason: 'a file outside the library has no Recents row');
  });
}
