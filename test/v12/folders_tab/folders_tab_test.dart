// OWNER: HOM-18
//
// BUILD_PLAN HOM-18, Folders tab half (ARCH v1.2 V2-115, §5.4; HOM plan §5.2, §8.1, D-98b):
// * Dovo folders: create, rename, move, nest and browse (breadcrumbs), file rename / move /
//   delete; every operation goes through the HOM-17 store and shows in the next frame;
// * Recently deleted: rows show the right days left with a fake clock; Restore; Empty now;
// * Linked folders: the 1.1 rows unchanged (they open the 1.1 browser); linked-folder files offer
//   no rename, move or delete;
// * without a store only the linked group shows;
// * the matrix 280–1280 px × text scale 0.85–1.35 with no overflow, ≥ 44 px targets and labels.

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'package:dovo_features/src/library/folders/folder_actions.dart';
import 'package:dovo_features/src/library/folders/folder_widgets.dart';
import 'package:dovo_features/src/library/tabs/folders_tab.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';
import '../../tooltip_finder.dart';

Finder _folderRow(FolderId id) => find.byKey(ValueKey('dovo-folder-${id.value}'));

Future<void> _menu(WidgetTester tester, Finder row, String item) async {
  await tester.tap(find.descendant(of: row, matching: find.tooltip('More')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(item).last);
  await tester.pumpAndSettle();
}

/// A file's [item] from its More actions… sheet (the item menu keeps Rename and Move there).
Future<void> _moreAction(WidgetTester tester, Finder row, String item) async {
  await _menu(tester, row, 'More actions…');
  await tester.tap(find.text(item).last);
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String text, String confirm) async {
  await tester.enterText(find.byType(EditableText), text);
  await tester.pump();
  await tester.tap(find.text(confirm).last);
  await tester.pumpAndSettle();
}

Future<(LibraryTestEnv, FixtureLibrary, List<String>)> _pump(WidgetTester tester, {Size size = const Size(1280, 1600), double scale = 1.0}) async {
  useSurface(tester, TestSurface(size, scale));
  final env = await LibraryTestEnv.create();
  final lib = await FixtureLibrary.open(tester);
  final opened = <String>[];
  await tester.pumpWidget(filtersApp(env, FoldersTab(onOpenFolder: opened.add), lib: lib, textScale: scale));
  await pumpFrames(tester);
  return (env, lib, opened);
}

Future<void> _done(WidgetTester tester, LibraryTestEnv env, FixtureLibrary lib) async {
  await lib.close(tester);
  await env.dispose();
}

void main() {
  testWidgets('create, rename and nest folders; breadcrumbs browse back', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final reader = lib.store.reader;
    expect(find.text('Dovo folders'), findsOneWidget);
    expect(find.text('Linked folders'), findsOneWidget);
    // Fresh library starts with no hardcoded folders.
    expect(reader.childFolders(null), isEmpty);

    await tester.tap(find.byKey(const ValueKey('folders-new-root')));
    await tester.pumpAndSettle();
    await _type(tester, 'Trips', 'Create');
    final trips = reader.childFolders(null).singleWhere((f) => f.name == 'Trips');
    expect(_folderRow(trips.id), findsOneWidget);

    await _menu(tester, _folderRow(trips.id), 'Rename…');
    await _type(tester, 'Travel', 'Rename');
    expect(reader.folder(trips.id)!.name, 'Travel');
    expect(find.descendant(of: _folderRow(trips.id), matching: find.text('Travel')), findsOneWidget);

    await tester.tap(_folderRow(trips.id));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('folder-breadcrumbs')), findsOneWidget);
    expect(find.text('This folder is empty'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('folders-new-here')));
    await tester.pumpAndSettle();
    await _type(tester, 'Japan', 'Create');
    final japan = reader.childFolders(trips.id).single;
    expect(japan.name, 'Japan');
    await tester.tap(_folderRow(japan.id));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('folders-new-here')));
    await tester.pumpAndSettle();
    await _type(tester, 'Kyoto', 'Create');
    expect(reader.pathOf(reader.childFolders(japan.id).single.id).map((f) => f.name), ['Travel', 'Japan', 'Kyoto']);

    // Breadcrumbs: Folders › Travel › Japan.
    final crumbs = find.byKey(const ValueKey('folder-breadcrumbs'));
    expect(find.descendant(of: crumbs, matching: find.text('Japan')), findsOneWidget);
    await tester.tap(find.descendant(of: crumbs, matching: find.text('Travel')));
    await tester.pumpAndSettle();
    expect(_folderRow(japan.id), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('folders-up')));
    await tester.pumpAndSettle();
    expect(find.text('Linked folders'), findsOneWidget);
    expect(await lib.store.checkInvariants(), isEmpty);
    await _done(tester, env, lib);
  });

  testWidgets('a store write shows in the next frame', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final id = await lib.folder(tester, 'Scans');
    await tester.pump();
    expect(_folderRow(id), findsOneWidget);
    await lib.run(tester, (s) => s.write((w, now) => w.renameFolder(id, 'Receipts', now: now)));
    await tester.pump();
    expect(find.descendant(of: _folderRow(id), matching: find.text('Receipts')), findsOneWidget);
    await lib.run(tester, (s) => s.write((w, now) => w.trashFolder(id, now: now)));
    await tester.pump();
    expect(_folderRow(id), findsNothing);
    expect(find.descendant(of: find.byKey(const ValueKey('recently-deleted-row')), matching: find.textContaining('1 item')), findsOneWidget);
    await _done(tester, env, lib);
  });

  testWidgets('move a folder into another; its own subtree is not offered', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final a = await lib.folder(tester, 'Alpha');
    final b = await lib.folder(tester, 'Beta');
    final child = await lib.folder(tester, 'Beta child', parent: b);
    await tester.pump();

    await _menu(tester, _folderRow(b), 'Move to…');
    expect(find.byKey(ValueKey('folder-pick-${a.value}')), findsOneWidget);
    expect(find.byKey(ValueKey('folder-pick-${b.value}')), findsNothing);
    expect(find.byKey(ValueKey('folder-pick-${child.value}')), findsNothing);
    expect(find.byKey(const ValueKey('folder-pick-top')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('folder-pick-${a.value}')));
    await tester.pumpAndSettle();
    expect(lib.store.reader.folder(b)!.parentId, a);
    expect(_folderRow(b), findsNothing);

    // And back to the top level.
    await tester.tap(_folderRow(a));
    await tester.pumpAndSettle();
    await _menu(tester, _folderRow(b), 'Move to…');
    await tester.tap(find.byKey(const ValueKey('folder-pick-top')));
    await tester.pumpAndSettle();
    expect(lib.store.reader.folder(b)!.parentId, isNull);
    expect(lib.store.reader.folder(child)!.parentId, b);
    expect(await lib.store.checkInvariants(), isEmpty);
    await _done(tester, env, lib);
  });

  testWidgets('files in a folder rename, move and delete through the store', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final docs = await lib.folder(tester, 'Docs');
    final other = await lib.folder(tester, 'Other');
    final file = await lib.add(tester, 'Plan.pdf', folder: docs);
    final photo = await lib.add(tester, 'Shot.jpg', folder: docs);
    await tester.pump();
    await tester.tap(_folderRow(docs));
    await tester.pumpAndSettle();
    expect(find.text('2 files'), findsOneWidget);
    final row = find.byKey(ValueKey('library-entry-${file.id.value}'));

    await _moreAction(tester, row, 'Rename');
    await _type(tester, 'Roadmap.pdf', 'Rename');
    expect(lib.store.reader.entry(file.id)!.displayName, 'Roadmap.pdf');
    expect(find.descendant(of: row, matching: find.text('Roadmap.pdf')), findsOneWidget);

    await _moreAction(tester, row, 'Move to…');
    // The file actions' folder picker: the Library root and New folder come with the folders.
    expect(find.byKey(const ValueKey('file-folder-library')), findsOneWidget);
    expect(find.byKey(const ValueKey('file-folder-new')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('file-folder-${other.value}')));
    await tester.pumpAndSettle();
    expect(lib.store.reader.entry(file.id)!.folderId, other);
    expect(row, findsNothing);

    final photoRow = find.byKey(ValueKey('library-entry-${photo.id.value}'));
    await _menu(tester, photoRow, 'Delete');
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(lib.store.reader.entry(photo.id)!.isTrashed, isTrue);
    expect(photoRow, findsNothing);
    expect(find.text('This folder is empty'), findsOneWidget);
    await _done(tester, env, lib);
  });

  testWidgets('multi-select moves and deletes subfolders and files together', (tester) async {
    useSurface(tester, const TestSurface(Size(1280, 1600), 1.0));
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    final root = await lib.folder(tester, 'Projects');
    final dest = await lib.folder(tester, 'Archive');
    final subA = await lib.folder(tester, 'Sub A', parent: root);
    final subAChild = await lib.folder(tester, 'Deep', parent: subA);
    final subB = await lib.folder(tester, 'Sub B', parent: root);
    final doc = await lib.add(tester, 'Spec.pdf', folder: root);

    await tester.pumpWidget(
      filtersApp(
        env,
        FoldersTab(
          onOpenFolder: (_) {},
          mediaOf: (e) => DocumentItem(
            id: e.id,
            uri: lib.store.paths.entryFile(e.id, e.displayName),
            name: e.displayName,
            modifiedAt: e.modifiedAt,
            mimeType: 'application/pdf',
            docKind: DocumentKind.pdf,
          ),
        ),
        lib: lib,
      ),
    );
    await pumpFrames(tester);

    await tester.tap(_folderRow(root));
    await tester.pumpAndSettle();

    // Long-press Sub A to start multi-select, then tap Sub B and Spec.pdf.
    await tester.longPress(_folderRow(subA));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('folders-selection-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('folders-selection-count')), findsOneWidget);
    await tester.tap(_folderRow(subB));
    await tester.tap(find.byKey(ValueKey('library-entry-${doc.id.value}')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byKey(const ValueKey('folders-selection-bar')), matching: find.text('3 selected')),
      findsOneWidget,
    );

    // Move all 3 into Archive; selected folders and their subtrees are excluded from the picker.
    await tester.tap(find.byKey(const ValueKey('folders-selection-move')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('folder-pick-${subA.value}')), findsNothing);
    expect(find.byKey(ValueKey('folder-pick-${subAChild.value}')), findsNothing);
    expect(find.byKey(ValueKey('folder-pick-${subB.value}')), findsNothing);
    await tester.tap(find.byKey(ValueKey('folder-pick-${dest.value}')));
    await tester.pumpAndSettle();

    expect(lib.store.reader.folder(subA)!.parentId, dest);
    expect(lib.store.reader.folder(subB)!.parentId, dest);
    expect(lib.store.reader.entry(doc.id)!.folderId, dest);
    expect(find.byKey(const ValueKey('folders-selection-bar')), findsNothing);

    // Navigate into Archive, multi-select both subfolders and Delete together.
    await tester.tap(find.byKey(const ValueKey('folders-up')));
    await tester.pumpAndSettle();
    await tester.tap(_folderRow(dest));
    await tester.pumpAndSettle();
    await tester.longPress(_folderRow(subA));
    await tester.pumpAndSettle();
    await tester.tap(_folderRow(subB));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('folders-selection-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();

    expect(lib.store.reader.folder(subA)!.isTrashed, isTrue);
    expect(lib.store.reader.folder(subB)!.isTrashed, isTrue);
    expect(lib.store.reader.entry(doc.id)!.isTrashed, isFalse);
    expect(await lib.store.checkInvariants(), isEmpty);
    await _done(tester, env, lib);
  });

  testWidgets('Recently deleted: days left with a fake clock, Restore, Empty now', (tester) async {
    final start = DateTime.utc(2026, 10, 1, 12);
    useSurface(tester, const TestSurface(Size(1280, 1600), 1.0));
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester, start: start);
    final trips = await lib.folder(tester, 'Trips');
    final inTrips = await lib.add(tester, 'Map.pdf', folder: trips, bytes: 2048);
    final loose = await lib.add(tester, 'Receipt.jpg');
    final old = await lib.add(tester, 'Old.txt');
    await lib.run(tester, (s) => s.write((w, now) => w.trashEntries([old.id], now: now)));
    lib.now = start.add(const Duration(days: 10, hours: 1));
    await lib.run(tester, (s) => s.write((w, now) => w.trashFolder(trips, now: now)));
    lib.now = start.add(const Duration(days: 20));
    await lib.run(tester, (s) => s.write((w, now) => w.trashEntries([loose.id], now: now)));
    lib.now = start.add(const Duration(days: 29, hours: 12));

    await tester.pumpWidget(filtersApp(env, FoldersTab(onOpenFolder: (_) {}), lib: lib));
    await pumpFrames(tester);
    expect(find.descendant(of: find.byKey(const ValueKey('recently-deleted-row')), matching: find.textContaining('3 items')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('recently-deleted-row')));
    await tester.pumpAndSettle();

    Finder trashed(ItemId id) => find.byKey(ValueKey('trashed-${id.value}'));
    // Deleted at day 0: half a day left → 1. Day 10 + 1 h: 10 d 13 h → 11. Day 20: 20 d 12 h → 21.
    expect(find.descendant(of: trashed(old.id), matching: find.textContaining('1 day left')), findsOneWidget);
    expect(find.descendant(of: trashed(trips), matching: find.textContaining('11 days left')), findsOneWidget);
    expect(find.descendant(of: trashed(trips), matching: find.textContaining('1 file')), findsOneWidget);
    expect(find.descendant(of: trashed(loose.id), matching: find.textContaining('21 days left')), findsOneWidget);
    expect(trashed(inTrips.id), findsNothing, reason: 'trashed with its folder: one row');
    expect(daysLeftLabel(30), '30 days left');
    expect(daysLeftLabel(0), 'Removed today');

    // Restore the folder: it and its file come back.
    await tester.tap(find.descendant(of: trashed(trips), matching: find.text('Restore')));
    await tester.pumpAndSettle();
    expect(lib.store.reader.folder(trips)!.isTrashed, isFalse);
    expect(lib.store.reader.entry(inTrips.id)!.isTrashed, isFalse);
    expect(trashed(trips), findsNothing);

    // Empty now asks, then removes the rest for good.
    await tester.tap(find.byKey(const ValueKey('recently-deleted-empty-now')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Empty now').last);
    await tester.pumpAndSettle();
    expect(lib.store.reader.recentlyDeleted(), isEmpty);
    expect(lib.store.reader.entry(old.id), isNull);
    expect(lib.store.reader.entry(loose.id), isNull);
    expect(find.text('Recently deleted is empty'), findsOneWidget);
    expect(find.byKey(const ValueKey('recently-deleted-empty-now')), findsNothing);
    await _done(tester, env, lib);
  });

  testWidgets('a fresh delete shows 30 days left', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final id = await lib.folder(tester, 'Gone');
    await tester.pump();
    await _menu(tester, _folderRow(id), 'Delete');
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(lib.store.reader.folder(id)!.isTrashed, isTrue);
    await tester.tap(find.byKey(const ValueKey('recently-deleted-row')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(ValueKey('trashed-${id.value}')), matching: find.textContaining('30 days left')), findsOneWidget);
    await _done(tester, env, lib);
  });

  testWidgets('an open folder deleted elsewhere drops back to the root', (tester) async {
    final (env, lib, _) = await _pump(tester);
    final id = await lib.folder(tester, 'Temp');
    await tester.pump();
    await tester.tap(_folderRow(id));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('folder-breadcrumbs')), findsOneWidget);
    await lib.run(tester, (s) => s.write((w, now) => w.trashFolder(id, now: now)));
    await tester.pump();
    expect(find.byKey(const ValueKey('folder-breadcrumbs')), findsNothing);
    expect(find.text('Dovo folders'), findsOneWidget);
    await _done(tester, env, lib);
  });

  testWidgets('linked folders: the 1.1 rows, opening the 1.1 browser, no file-changing actions', (tester) async {
    useSurface(tester, const TestSurface(Size(1280, 1600), 1.0));
    final env = await LibraryTestEnv.create();
    final media = createMediaTree();
    addTearDown(() => media.deleteSync(recursive: true));
    await env.library.addFolder(media.path);
    final lib = await FixtureLibrary.open(tester);
    final opened = <String>[];
    await tester.pumpWidget(filtersApp(env, FoldersTab(onOpenFolder: opened.add), lib: lib));
    await pumpFrames(tester);
    final group = find.byKey(const ValueKey('linked-folders-group'));
    final path = find.descendant(of: group, matching: find.text(media.path));
    expect(path, findsOneWidget);
    await tester.tap(path);
    await pumpFrames(tester);
    expect(opened, [media.path]);

    await tester.tap(find.descendant(of: group, matching: find.tooltip('More')).first);
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
    expect(find.text('Play all'), findsOneWidget);
    expect(find.text('Remove from library'), findsOneWidget);
    expect(find.text('Rename…'), findsNothing);
    expect(find.text('Move to…'), findsNothing);
    expect(find.text('Delete'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await _done(tester, env, lib);
  });

  testWidgets('without a store only the linked group shows', (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0));
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(filtersApp(env, FoldersTab(onOpenFolder: (_) {})));
    await pumpFrames(tester);
    expect(find.text('Dovo folders'), findsNothing);
    expect(find.text('Linked folders'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await env.dispose();
  });

  test('name checks', () {
    expect(validateLibraryName(''), isNotNull);
    expect(validateLibraryName('  '), isNotNull);
    expect(validateLibraryName('a/b'), isNotNull);
    expect(validateLibraryName('..'), isNotNull);
    expect(validateLibraryName('x' * 256), isNotNull);
    expect(validateLibraryName('Trips 2026'), isNull);
    for (final e in LibraryWriteError.values) {
      expect(libraryWriteErrorMessage(e), isNotEmpty);
    }
  });

  group('layout matrix', () {
    for (final (width, scale) in filtersMatrix) {
      testWidgets('Folders tab at ${width.toInt()} px × $scale', (tester) async {
        useSurface(tester, TestSurface(Size(width, 900), scale));
        final env = await LibraryTestEnv.create();
        final media = createMediaTree();
        addTearDown(() => media.deleteSync(recursive: true));
        await env.library.addFolder(media.path);
        final lib = await FixtureLibrary.open(tester);
        final deep = await lib.folder(tester, 'A Folder Name That Is Far Too Long To Fit On Any Phone Screen At All');
        final inner = await lib.folder(tester, 'Another Extremely Long Nested Folder Name For Breadcrumbs', parent: deep);
        await lib.seedFixture(tester, folder: inner);
        await lib.run(tester, (s) => s.write((w, now) => w.trashEntries([s.reader.entriesPage(const EntryQuery()).first.id], now: now)));
        await tester.pumpWidget(filtersApp(env, FoldersTab(onOpenFolder: (_) {}), lib: lib, textScale: scale));
        await pumpFrames(tester);
        Future<void> check(String where) async {
          expect(tester.takeException(), isNull, reason: where);
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline), reason: where);
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline), reason: where);
        }

        await check('root');
        await tester.tap(_folderRow(deep));
        await pumpFrames(tester);
        await tester.tap(_folderRow(inner));
        await pumpFrames(tester);
        await check('nested');
        await tester.tap(find.byKey(const ValueKey('folders-up')));
        await pumpFrames(tester);
        await tester.tap(find.byKey(const ValueKey('folders-up')));
        await pumpFrames(tester);
        await tester.scrollUntilVisible(find.byKey(const ValueKey('recently-deleted-row')), 100);
        await tester.tap(find.byKey(const ValueKey('recently-deleted-row')));
        await pumpFrames(tester);
        await check('recently deleted');
        await _done(tester, env, lib);
      });
    }
  });
}
