// Every ⋯ menu of an item offers the same actions in the same order (owner 2026-12-03): a video
// on the Videos tab and on the Home's Videos section shows playback, the file's actions and Delete;
// a document shows Open in place of playback.
import 'package:dovo_features/files_home.dart';
import 'package:dovo_features/src/library/filters/entry_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../../tooltip_finder.dart';
import '../filters/filters_support.dart';

const _video = [
  'Play', 'Play next', 'Add to queue', 'Add to Video Playlist…', //
  'Add to favourites', 'File info', 'More actions…', 'Delete',
];
const _document = ['Open', 'Add to favourites', 'File info', 'More actions…', 'Delete'];

LibraryEntryActions _actions() => LibraryEntryActions(onOpen: (_) {}, onDelete: (_) {}, onMore: (_) {}, onOpenPlayer: () {});

/// Opens the ⋯ of the first item under [within] and returns the menu's labels in screen order.
Future<List<String>> _menuLabels(WidgetTester tester, Finder within, List<String> expected) async {
  await tester.tap(find.descendant(of: within, matching: find.tooltip('More')).first);
  await pumpFrames(tester, count: 4);
  final found = [
    for (final label in expected)
      if (find.text(label).evaluate().isNotEmpty) (label, tester.getTopLeft(find.text(label).last).dy),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final (label, _) in found) label];
}

void main() {
  testWidgets('a video offers the same menu on the Videos tab and on the Home', (tester) async {
    useSurface(tester, librarySurfaces[1]);
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    final clip = await lib.add(tester, 'Holiday.mp4');
    final actions = _actions();

    await tester.pumpWidget(filtersApp(env, Center(child: SizedBox(width: 220, child: LibraryVideoTile(entry: clip, actions: actions))), lib: lib));
    await pumpFrames(tester);
    final tab = await _menuLabels(tester, find.byType(LibraryVideoTile), _video);

    await tester.pumpWidget(filtersApp(env, HomeVideosSection(onOpenEntry: (_) {}, actions: actions), lib: lib));
    await pumpFrames(tester);
    final home = await _menuLabels(tester, find.byType(HomeVideosSection), _video);

    expect(tab, _video, reason: 'the Videos tab tile');
    expect(home, tab, reason: 'the Home card matches the tab');
    expect(tester.takeException(), isNull);
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('a document offers Open, its file actions and Delete on the Home', (tester) async {
    useSurface(tester, librarySurfaces[1]);
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    await lib.add(tester, 'Report.pdf');
    await tester.pumpWidget(filtersApp(env, HomeDocumentsSection(onOpenEntry: (_) {}, actions: _actions()), lib: lib));
    await pumpFrames(tester);
    expect(await _menuLabels(tester, find.byType(HomeDocumentsSection), _document), _document);
    expect(find.text('Play next'), findsNothing, reason: 'a document does not play');
    expect(tester.takeException(), isNull);
    await lib.close(tester);
    await env.dispose();
  });
}
