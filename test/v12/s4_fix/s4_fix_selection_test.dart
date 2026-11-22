// OWNER: S4-FIX
//
// FIX-S4Q-2 (S4-Q's E2E finding): the rows of the Documents tab and the cards of the All tab take
// part in the Home selection (HOM-12's SelectionDragRegion), as the app composes them
// (DanaviewApp over `filesHomeOverrides` and an in-process HOM-17 library): a long press on a PDF
// or another document starts selection mode on it, dragging without lifting extends the range, a
// tap toggles while selecting (and opens nothing), a selected row says so; the selection runs
// across the Documents tab and the All page (the search's "Show: All"), so "Merge into PDF" in the selection bar takes PDFs and photos in pick order,
// and is not offered once a Word file is in the selection. Linked-folder rows stay out.

// The root package reaches the library through danaview_features in its fixtures.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:io';

import 'package:danaview/app.dart';
import 'package:danaview/wiring/files_home_wiring.dart';
import 'package:danaview_documents/danaview_documents.dart' show DocumentViewer;
import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/flags.dart';
import 'package:danaview_features/src/library/file_actions/file_action_providers.dart' show mergeIntoPdfHandlerProvider;
import 'package:danaview_features/src/library/search/home_search_state.dart' show homeSearchOpenProvider;
import 'package:danaview_features/src/library/selection/selection_model.dart' show homeSelectionProvider;
import 'package:danaview_library/danaview_library.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';

/// Added oldest first, so the Documents tab lists them newest first: Report, Letter, Contract.
const _contract = 'Contract.pdf';
const _letter = 'Letter.docx';
const _report = 'Report.pdf';
const _photo = 'Beach.jpg';

final class _App {
  _App(this.tester, this.env, this.container, this.lib, this.entries, this.tmp, this.merged);

  final WidgetTester tester;
  final LibraryTestEnv env;
  final ProviderContainer container;
  final FixtureLibrary lib;
  final Map<String, FileEntry> entries;
  final Directory tmp;

  /// The items every "Merge into PDF" received, by name.
  final List<List<String>> merged;

  Finder row(String name) => find.byKey(ValueKey('library-entry-${entries[name]!.id.value}'));

  /// The semantics labels inside the row of [name].
  List<String> spoken(String name) => [
        for (final e in find.descendant(of: row(name), matching: find.byWidgetPredicate((_) => true)).evaluate())
          if (e.renderObject?.debugSemantics case final node? when node.label.isNotEmpty) node.label.trim(),
      ];

  List<String> get selected => [for (final i in container.read(homeSelectionProvider).items) i.name];

  Future<void> settle({int frames = 8}) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await pumpFrames(tester, count: frames);
  }

  Future<void> tab(HomeTab tab) async {
    await tester.ensureVisible(find.byKey(homeTabKey(tab)));
    await tester.pump();
    await tester.tap(find.byKey(homeTabKey(tab)));
    await settle();
  }

  /// The All page: every file, shown while the Home's search is open with an empty query.
  Future<void> showAll() async {
    container.read(homeSearchOpenProvider.notifier).state = true;
    await settle(frames: 12);
    expect(find.byKey(const PageStorageKey('library-all-tab')), findsOneWidget, reason: 'the All page');
  }

  Future<void> show(Finder f) async {
    await tester.ensureVisible(f);
    await settle(frames: 4);
  }

  Future<void> longPress(String name) async {
    await show(row(name));
    await tester.longPress(row(name));
    await settle();
  }

  Future<void> tap(String name) async {
    await show(row(name));
    await tester.tap(row(name));
    await settle();
  }

  /// A long press on [from] that drags to [to] before lifting.
  Future<void> dragSelect(String from, String to) async {
    await show(row(from));
    final g = await tester.startGesture(tester.getCenter(row(from)));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 60));
    await g.moveTo(tester.getCenter(row(to)), timeStamp: kLongPressTimeout + const Duration(milliseconds: 120));
    await tester.pump();
    await g.up();
    await settle();
  }

  Finder get mergeAction => find.byKey(const ValueKey('selection-action-file-merge-pdf'));

  Future<void> dispose() async {
    container.read(homeSelectionProvider.notifier).clear();
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester, count: 4);
    container.dispose();
    await lib.close(tester);
    await env.dispose();
    await tester.runAsync(() async => tmp.deleteSync(recursive: true));
  }
}

Future<_App> _pumpApp(WidgetTester tester) async {
  FeatureFlags.debugFilesHomeOverride = true;
  addTearDown(FeatureFlags.debugReset);
  final env = await LibraryTestEnv.create();
  final lib = await FixtureLibrary.open(tester);
  final tmp = (await tester.runAsync(() async => Directory.systemTemp.createTempSync('s4fix_selection_')))!;
  final entries = <String, FileEntry>{};
  for (final name in [_photo, _contract, _letter, _report]) {
    entries[name] = await lib.add(tester, name, meta: name.endsWith('.pdf') ? const EntryMeta(pageCount: 3) : null, bytes: 2000);
    lib.now = lib.now.add(const Duration(minutes: 1));
  }
  final runtime = (await tester.runAsync(() => filesHomeOverrides(
        prefs: env.prefs,
        platform: TargetPlatform.android,
        directories: FilesHomeDirectories(support: tmp.path, cache: tmp.path),
        openStore: (_, __) async => lib.store,
        openThumbnails: (_) async => throw const FileSystemException('no thumbnails in tests'),
        observeLifecycle: false,
      )))!;
  final merged = <List<String>>[];
  final container = ProviderContainer(overrides: [
    ...env.overrides,
    ...runtime.overrides,
    // The S4 merge handler (HOM-28) as a recorder: the bar offers Merge into PDF once it exists.
    mergeIntoPdfHandlerProvider.overrideWithValue((context, items) async => merged.add([for (final i in items) i.name])),
  ]);
  await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const DanaviewApp()));
  await pumpFrames(tester);
  return _App(tester, env, container, lib, entries, tmp, merged);
}

void main() {
  tearDown(() {
    FeatureFlags.debugReset();
    debugDefaultTargetPlatformOverride = null;
  });

  for (final size in const [Size(390, 844), Size(1280, 800)]) {
    final label = '${size.width.toInt()} px';

    testWidgets('Documents: a long press selects a PDF, a tap toggles, nothing opens ($label)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      useSurface(tester, TestSurface(size, 1.0));
      final app = await _pumpApp(tester);
      await app.tab(HomeTab.documents);

      await app.longPress(_report);
      expect(app.selected, [_report]);
      expect(find.byType(DocumentViewer), findsNothing, reason: 'a long press opens nothing');
      final semantics = tester.ensureSemantics();
      await app.settle();
      expect(app.spoken(_report), contains(contains(', selected 1')), reason: 'the row says it is selected');
      expect(app.spoken(_contract), isNot(contains(contains('selected'))));
      semantics.dispose();

      // While selecting, a tap toggles (a document and a PDF) and opens nothing.
      await app.tap(_contract);
      await app.tap(_letter);
      expect(app.selected, [_report, _contract, _letter]);
      await app.tap(_letter);
      expect(app.selected, [_report, _contract]);
      expect(find.byType(DocumentViewer), findsNothing);

      // A long press on a selected row deselects it.
      await app.longPress(_report);
      expect(app.selected, [_contract]);
      await app.dispose();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('Documents: a long press dragged over the rows selects the range ($label)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      useSurface(tester, TestSurface(size, 1.0));
      final app = await _pumpApp(tester);
      await app.tab(HomeTab.documents);
      await app.dragSelect(_report, _contract);
      expect(app.selected, [_report, _letter, _contract], reason: 'anchor first, then in drag order');
      await app.dispose();
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('Merge into PDF across tabs and types: PDFs and a photo, in pick order ($label)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      useSurface(tester, TestSurface(size, 1.0));
      final app = await _pumpApp(tester);

      // One PDF selected: no merge yet.
      await app.tab(HomeTab.documents);
      await app.longPress(_report);
      await app.tap(_contract);
      expect(app.mergeAction, findsOneWidget, reason: 'two PDFs');

      // The All page continues the same selection: its cards are selectable too.
      await app.showAll();
      await app.tap(_photo);
      expect(app.selected, [_report, _contract, _photo]);
      expect(find.byType(DocumentViewer), findsNothing);
      await app.show(app.mergeAction);
      await tester.tap(app.mergeAction);
      await app.settle();
      expect(app.merged, [
        [_report, _contract, _photo],
      ]);

      // A Word file is neither a PDF nor a photo: no Merge into PDF.
      app.container.read(homeSelectionProvider.notifier).clear();
      await app.settle();
      await app.showAll();
      await app.longPress(_report);
      await app.tap(_photo);
      expect(app.mergeAction, findsOneWidget);
      await app.tap(_letter);
      expect(app.selected, [_report, _photo, _letter]);
      expect(app.mergeAction, findsNothing);
      await app.dispose();
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('All page: a long press on a card starts the selection', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    useSurface(tester, const TestSurface(Size(390, 844), 1.0));
    final app = await _pumpApp(tester);
    await app.showAll();
    await app.longPress(_report);
    expect(app.selected, [_report]);
    await app.longPress(_photo);
    expect(app.selected, [_report, _photo]);
    expect(app.mergeAction, findsOneWidget);
    await app.dispose();
    debugDefaultTargetPlatformOverride = null;
  });
}
