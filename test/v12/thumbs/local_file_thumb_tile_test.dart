// LocalFileThumbTile (the Share on Wi-Fi sheet's shared files, the Home's Now playing card): a
// Dovo library file shows its entry's thumbnail, another local file one under the Recents rows' id,
// over the icon tile while it loads; a file saved again is keyed anew once the tile is shown again;
// a link or a missing file shows only the icon tile and asks for nothing.
// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:dovo_features/src/library/files/library_store_providers.dart' show libraryStoreProvider;
import 'package:dovo_features/src/library/thumbs/library_thumbnail.dart';
import 'package:dovo_features/src/library/thumbs/local_file_thumb_tile.dart';
import 'package:dovo_features/src/library/thumbs/thumb_key.dart';
import 'package:dovo_features/src/library/thumbs/thumbnail_providers.dart';
import 'package:dovo_features/src/library/thumbs/thumbnail_service.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_library/native.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

import 'thumb_fakes.dart';

Widget _host(Widget child, ThumbnailService svc, {LibraryStore? store}) => ProviderScope(
      overrides: [
        thumbnailServiceProvider.overrideWithValue(svc),
        if (store != null) libraryStoreProvider.overrideWithValue(store),
      ],
      child: MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(size: Size(390, 844), devicePixelRatio: 3),
          child: Align(alignment: Alignment.topLeft, child: child),
        ),
      ),
    );

void main() {
  late Directory dir;
  late File video;
  late FakeGenerator gen;
  late MemoryThumbDisk disk;
  late ThumbnailService svc;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('dovo_thumb_tile_');
    video = File('${dir.path}/clip.mp4')..writeAsBytesSync([0, 1, 2]);
    disk = MemoryThumbDisk();
    gen = FakeGenerator(disk: disk);
    svc = ThumbnailService(disk: disk, generator: gen, decoder: FakeDecoder(PixelTracker(), disk: disk), format: NativeThumbnailFormat.jpeg);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  testWidgets('a local video shows its frame under the Recents id, the icon tile while it loads', (tester) async {
    gen.gated = true;
    await tester.pumpWidget(_host(LocalFileThumbTile(pathOrUri: video.uri.toString(), icon: DovoIcons.video, size: 40), svc));
    await tester.pump();
    expect(gen.started, [video.path], reason: 'a file:// URI is read as its path');
    final thumb = tester.widget<LibraryThumbnail>(find.byType(LibraryThumbnail));
    expect(thumb.itemId, 'recent:${video.path}');
    expect(thumb.modifiedAt, video.lastModifiedSync());
    expect(find.byType(DovoIconTile), findsOneWidget, reason: 'the icon tile shows while the frame loads');
    expect(tester.getSize(find.byType(LocalFileThumbTile)), const Size(40, 40));
  });

  testWidgets('a frame the Recents row already loaded is reused', (tester) async {
    final modified = video.lastModifiedSync();
    (await svc
            .load(ThumbRequest(itemId: 'recent:${video.path}', source: video.path, modifiedAt: modified, sizeClass: ThumbSizeClass.s))
            .result)!
        .dispose();
    await tester.pumpWidget(_host(LocalFileThumbTile(pathOrUri: video.path, icon: DovoIcons.video, size: 40), svc));
    await tester.pump();
    expect(gen.started, [video.path], reason: 'the frame the Recents row loaded is reused, not made again');
  });

  testWidgets('a file saved again gets a new key when the tile is shown again, not on every rebuild', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    Widget host() => ProviderScope(
          overrides: [thumbnailServiceProvider.overrideWithValue(svc)],
          child: MaterialApp(
            navigatorKey: navKey,
            home: Align(
              alignment: Alignment.topLeft,
              child: LocalFileThumbTile(pathOrUri: video.path, icon: DovoIcons.video, size: 40),
            ),
          ),
        );
    DateTime keyed() => tester.widget<LibraryThumbnail>(find.byType(LibraryThumbnail)).modifiedAt;
    final first = DateTime(2026, 12, 6, 10);
    final saved = DateTime(2026, 12, 6, 11);
    video.setLastModifiedSync(first);
    await tester.pumpWidget(host());
    await tester.pump();
    expect(keyed(), first);

    // Saved again in place while the tile is on screen: a rebuild alone doesn't read the file.
    video.setLastModifiedSync(saved);
    await tester.pumpWidget(host());
    expect(keyed(), first);

    // Another screen covers it and closes: shown again, the new time keys a new thumbnail.
    navKey.currentState!.push(PageRouteBuilder<void>(pageBuilder: (_, __, ___) => const SizedBox()));
    await tester.pumpAndSettle();
    navKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(keyed(), saved);

    // Back in front from another app reads it again too.
    final later = DateTime(2026, 12, 6, 12);
    video.setLastModifiedSync(later);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(keyed(), later);
  });

  testWidgets('a Dovo library file shows the thumbnail its Videos row has, under the entry id', (tester) async {
    late LibraryStore store;
    late FileEntry entry;
    await tester.runAsync(() async {
      store = await LibraryStore.open(root: '${dir.path}/lib', background: false);
      entry = await store.write((w, now) {
        final job = w.beginImport(now: now);
        (w.fs.openPart(job.id)..writeFromSync([0, 1, 2])).closeSync();
        return w.commitImport(job.id, const ImportedFileInfo(displayName: 'Sintel.mkv', kind: FileKind.video), now: now);
      });
    });
    final path = store.paths.entryFile(entry.id, entry.displayName);
    await tester.pumpWidget(_host(LocalFileThumbTile(pathOrUri: path, icon: DovoIcons.video, size: 40), svc, store: store));
    await tester.pump();
    final thumb = tester.widget<LibraryThumbnail>(find.byType(LibraryThumbnail));
    expect(thumb.itemId, entry.id.value);
    expect(thumb.modifiedAt, entry.modifiedAt);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(store.close);
  });

  testWidgets('a link or a missing file shows the icon tile and asks for nothing', (tester) async {
    await tester.pumpWidget(_host(
      Column(children: [
        const LocalFileThumbTile(pathOrUri: 'https://example.com/a.mp4', icon: DovoIcons.web, size: 40),
        LocalFileThumbTile(pathOrUri: '${dir.path}/gone.mp4', icon: DovoIcons.video, size: 40),
      ]),
      svc,
    ));
    await tester.pump();
    expect(find.byType(LibraryThumbnail), findsNothing);
    expect(find.byType(DovoIconTile), findsNWidgets(2));
    expect(gen.started, isEmpty);
  });
}
