// After an import, Home shows it (owner 2026-12-03): a video appears in the Overview's Videos
// section before anything is played, and the empty card shows exactly when no section has
// anything to show, so Home is never blank.
import 'package:dovo_features/files_home.dart';
import 'package:dovo_features/src/library/home/home_content.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';

const _every = (videos: true, photosTray: true, documents: true, favourites: true, recents: true, projects: true, folders: true);
const _noVideos = (videos: false, photosTray: true, documents: true, favourites: true, recents: true, projects: true, folders: true);

void main() {
  testWidgets('an imported video shows in the Videos section and plays from it', (tester) async {
    useSurface(tester, librarySurfaces[1]);
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    FileEntry? opened;
    await tester.pumpWidget(filtersApp(env, HomeVideosSection(onOpenEntry: (e) => opened = e), lib: lib));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('home-videos-hidden')), findsOneWidget, reason: 'no videos: no section');

    final clip = await lib.add(tester, 'Holiday.mp4');
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('home-videos')), findsOneWidget);
    expect(find.text('Videos'), findsOneWidget);
    expect(find.text('Holiday.mp4'), findsOneWidget);
    await tester.tap(find.text('Holiday.mp4'));
    await pumpFrames(tester);
    expect(opened?.id, clip.id);
    expect(tester.takeException(), isNull);
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Home has content only when a section would show it', (tester) async {
    useSurface(tester, librarySurfaces[1]);
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    late bool every, noVideos;
    await tester.pumpWidget(filtersApp(
      env,
      Consumer(builder: (context, ref, _) {
        every = ref.watch(homeOverviewHasContentProvider(_every));
        noVideos = ref.watch(homeOverviewHasContentProvider(_noVideos));
        return const SizedBox.shrink();
      }),
      lib: lib,
    ));
    await pumpFrames(tester);
    expect((every, noVideos), (false, false), reason: 'an empty library');

    // An audio file has no Home section: Home keeps its empty card rather than going blank.
    await lib.add(tester, 'Song.mp3');
    await pumpFrames(tester);
    expect((every, noVideos), (false, false), reason: 'audio only');

    // A video shows in the Videos section, where the app supplies it.
    await lib.add(tester, 'Holiday.mp4');
    await pumpFrames(tester);
    expect((every, noVideos), (true, false), reason: 'a video');
    await lib.close(tester);
    await env.dispose();
  });
}
