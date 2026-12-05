// The Edit hub (package:dovo_features/edit_hub.dart, wired by lib/wiring/edit_hub_wiring.dart) over an
// in-process fixture library and fake PDF plugin engines:
//
// * the sections follow the editor (Video) and the tools the platform reports (Photo and
//   Document);
// * every Document action opens the PDF picker, then its tool (Merge picks two or more);
// * the Photo actions pick photos, then merge them into a PDF or save a rotated copy;
// * the pickers also take photos and files straight from the device (a fake native picker): the
//   picks are imported into the library (once: a repeated pick reuses the library's copy) and
//   handed to the tool, one for a single picker, all checked for a multiple one;
// * Recent mixes video projects and PDF tool outputs, newest first, ten at most;
// * Video holds the New project card, then the projects newest first (the Videos tab's former
//   Projects row; the Videos tab shows just the videos since 2026-11-22), and See all.

// The root package reaches the library through dovo_features in its fixtures.
// ignore_for_file: depend_on_referenced_packages, implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo/wiring/device_pick_wiring.dart' show devicePickProblem;
import 'package:dovo/wiring/documents_wiring.dart' show pdfCapabilitiesProvider;
import 'package:dovo/wiring/edit_hub_wiring.dart' show editHubOverrides;
import 'package:dovo/wiring/pdf_tools_wiring.dart';
import 'package:dovo_documents/viewers.dart';
import 'package:dovo_features/dovo_features.dart' show HomeProject, HomeProjectCard, HomeTab, homeProjectsProvider;
import 'package:dovo_features/edit_hub.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/testing.dart' show FakeImageEngine;
import 'package:dovo_features/src/library/home/home_tab_strip.dart' show homeTabKey;
import 'package:dovo_features/src/library/file_actions/file_actions.dart' show compressPdfHandlerProvider;
import 'package:dovo_features/src/library/files/library_store_providers.dart' show libraryStoreProvider;
import 'package:dovo_features/src/library/filters/entry_widgets.dart' show LibraryEntryLeading;
import 'package:dovo_features/src/library/home/home_projects.dart' show homeProjectsClockProvider;
import 'package:dovo_features/src/library/import/device_import.dart' show DevicePickKind, DevicePickResult;
import 'package:dovo_features/src/library/import/import_pickers.dart';
import 'package:dovo_features/src/library/import/import_providers.dart' show importPickerProvider, importStagingDirectoryProvider;
import 'package:dovo_library/core.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../../tooltip_finder.dart';
import '../filters/filters_support.dart';

const Set<PdfTool> _allTools = {...PdfTool.values};

final Uint8List _png = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, //
  0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xFF, 0xFF, 0x3F, //
  0x00, 0x05, 0xFE, 0x02, 0xFE, 0xDC, 0xCC, 0x59, 0xE7, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, //
  0x44, 0xAE, 0x42, 0x60, 0x82,
]);

final class _Docs implements PdfDocuments {
  _Docs(this.tools);

  final Set<PdfTool> tools;

  @override
  Future<PdfCapabilities> capabilities() async => PdfCapabilities(platformView: true, tools: tools);

  @override
  Future<PdfProbe> probe(String path) async => const PdfProbe(canOpen: true, pageCount: 3);

  @override
  Future<PdfDocumentInfo> open(String path, {String? password}) async =>
      const PdfDocumentInfo(handle: 1, pageCount: 3, pageSizes: [PdfPageSize(612, 792), PdfPageSize(612, 792), PdfPageSize(612, 792)]);

  @override
  Future<PdfDocumentInfo?> unlock(int handle, String password) async => null;

  @override
  Future<List<PdfOutlineEntry>> outline(int handle) async => const [];

  @override
  Future<PdfPageImage> thumbnail(int handle, int pageIndex, {required int maxWidth, required int maxHeight}) async =>
      PdfPageImage(png: _png, width: 1, height: 1);

  @override
  Future<void> close(int handle) async {}
}

final class _Tools implements PdfPageTools {
  _Tools(this.tools);

  final Set<PdfTool> tools;

  PdfToolJob _never() => PdfToolJobHandle.failed('x', const PdfException(PdfErrorCode.notSupportedOnDevice, 'fake'));

  @override
  Future<Set<PdfTool>> supported() async => tools;

  /// How many inputs each merge got.
  static final List<int> merges = [];

  @override
  PdfToolJob merge(List<PdfToolInput> inputs, {required String outPath}) {
    merges.add(inputs.length);
    return _never();
  }

  @override
  PdfToolJob split(PdfToolInput input, List<PdfPageRange> ranges, {required List<String> outPaths}) => _never();

  @override
  PdfToolJob reorder(PdfToolInput input, List<int> order, {required String outPath}) => _never();

  @override
  PdfToolJob rotate(PdfToolInput input, List<int> pages, {int degrees = 90, required String outPath}) => _never();

  @override
  PdfToolJob deletePages(PdfToolInput input, List<int> pages, {required String outPath}) => _never();

  @override
  PdfToolJob organise(PdfToolInput input, List<PdfPagePlan> plan, {required String outPath}) => _never();
}

/// Present so the hub offers Annotate and Sign; the viewer never reaches it in these tests.
final class _Annotate implements PdfAnnotateEngine {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Signatures extends SignatureStore {
  @override
  Future<List<SavedSignature>> list() async => const [];

  @override
  Future<SavedSignature> add(Uint8List png, {required SignatureKind kind}) => throw UnimplementedError();

  @override
  Future<void> delete(String id) async {}

  @override
  Future<void> deleteAll() async {}
}

/// The system pickers: each pick writes [picks] (name, bytes) into [dir], as the platform stages
/// its copies, and records what it was asked for.
final class _DevicePicker implements ImportPicker {
  _DevicePicker(this.dir);

  final Directory dir;
  List<(String, List<int>)> picks = const [];
  final List<(PhotoPickFilter, int)> photoCalls = [];
  final List<(bool, List<String>)> fileCalls = [];

  @override
  bool get canPickPhotos => true;

  List<ImportSource> _stage(SourceHint hint) => [
        for (final (name, bytes) in picks)
          ImportSource.file((File('${dir.path}/$name')..writeAsBytesSync(bytes)).path, sourceHint: hint),
      ];

  @override
  Future<List<ImportSource>> pickPhotos({PhotoPickFilter filter = PhotoPickFilter.all, int limit = 0}) async {
    photoCalls.add((filter, limit));
    return _stage(SourceHint.photos);
  }

  @override
  Future<List<ImportSource>> pickFiles({bool allowMultiple = true, List<String> utis = const [], List<String> mimeTypes = const []}) async {
    fileCalls.add((allowMultiple, utis));
    return _stage(SourceHint.files);
  }
}

/// Records the names of the routes pushed.
final class _Routes extends NavigatorObserver {
  final List<String?> pushed = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => pushed.add(route.settings.name);
}

void main() {
  group('pure helpers', () {
    test('a PDF tool output is named by its suffix, with or without a name clash number', () {
      expect(editHubOutputKindOf('Report (edited).pdf'), 'Edited PDF');
      expect(editHubOutputKindOf('Report (merged).pdf'), 'Merged PDF');
      expect(editHubOutputKindOf('Report (annotated).PDF'), 'Annotated PDF');
      expect(editHubOutputKindOf('Contract (signed) (2).pdf'), 'Signed PDF');
      expect(editHubOutputKindOf('Big (compressed).pdf'), 'Compressed PDF');
      expect(editHubOutputKindOf('Report.pdf'), isNull);
      expect(editHubOutputKindOf('Report (pages 1–3).pdf'), isNull);
      expect(editHubOutputKindOf('Notes (edited).txt'), isNull);
    });

    test('a device pick that went wrong is said; one that arrived says nothing', () {
      expect(devicePickProblem(const DevicePickResult(), DevicePickKind.photos), isNull);
      expect(devicePickProblem(const DevicePickResult(rejected: 1), DevicePickKind.photos), 'Only photos can be used here.');
      expect(devicePickProblem(const DevicePickResult(rejected: 2), DevicePickKind.pdfs), 'Only PDFs can be used here.');
      expect(devicePickProblem(const DevicePickResult(failed: 1), DevicePickKind.photos), "Couldn't add it to Dovo.");
      expect(devicePickProblem(const DevicePickResult(failed: 2), DevicePickKind.photosAndPdfs), "Couldn't add 2 to Dovo.");
      expect(DevicePickKind.pdfs.fromPhotos, isFalse);
      expect(DevicePickKind.photosAndPdfs.utis, ['com.adobe.pdf', 'public.image']);
    });

    test('Recent keeps the newest ten', () {
      final base = DateTime.utc(2026, 11, 1);
      final projects = [for (var i = 0; i < 12; i++) HomeProject(id: 'p$i', name: 'P$i', updatedAt: base.add(Duration(hours: i)))];
      final recent = editHubRecentEdits(projects: projects);
      expect(recent, hasLength(editHubRecentLimit));
      expect([for (final r in recent) (r as EditHubRecentProject).project.id], [for (var i = 11; i >= 2; i--) 'p$i']);
    });
  });

  group('the hub', () {
    late LibraryTestEnv env;
    late FixtureLibrary lib;
    late Map<String, FileEntry> files;
    late Directory staging;
    late _Routes routes;
    late List<String> compressed;

    Future<void> setUpLibrary(WidgetTester tester) async {
      env = await LibraryTestEnv.create();
      lib = await FixtureLibrary.open(tester);
      files = await lib.seedFixture(tester);
      files['Contract.pdf'] = await lib.add(tester, 'Contract.pdf');
      staging = Directory.systemTemp.createTempSync('edit_hub_staging_');
      routes = _Routes();
      compressed = [];
      addTearDown(() async {
        await lib.close(tester);
        await env.dispose();
        if (staging.existsSync()) staging.deleteSync(recursive: true);
      });
    }

    List<Override> pdfOverrides({Set<PdfTool> tools = _allTools}) => [
          ...pdfToolsOverrides(
            platform: TargetPlatform.iOS,
            engine: PdfToolsEngine(documents: _Docs(tools), tools: _Tools(tools), annotate: _Annotate()),
            signatures: _Signatures(),
          ),
          pdfCapabilitiesProvider.overrideWith((ref) async => PdfCapabilities(platformView: true, tools: tools)),
          if (tools.contains(PdfTool.compress))
            compressPdfHandlerProvider.overrideWithValue((context, item) async => compressed.add(item.name)),
        ];

    Future<ProviderContainer> pump(
      WidgetTester tester, {
      bool showVideo = true,
      List<Override> overrides = const [],
      List<HomeProject> projects = const [],
      ValueChanged<String>? onOpenProject,
      VoidCallback? onNewProject,
      VoidCallback? onSeeAllProjects,
    }) async {
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final container = ProviderContainer(overrides: mergeTestOverrides([
        ...env.overrides,
        libraryStoreProvider.overrideWithValue(lib.store),
        importStagingDirectoryProvider.overrideWithValue(staging.path),
        homeProjectsProvider.overrideWithValue(projects),
        homeProjectsClockProvider.overrideWithValue(() => lib.now),
        ...editHubOverrides(),
        ...overrides,
      ]));
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: DovoTheme.darkTheme.copyWith(platform: TargetPlatform.iOS),
          navigatorObservers: [routes],
          home: EditHubScreen(
            showVideo: showVideo,
            onNewProject: showVideo ? (onNewProject ?? () {}) : null,
            onOpenProject: onOpenProject,
            onSeeAllProjects: showVideo ? (onSeeAllProjects ?? () {}) : null,
          ),
        ),
      ));
      await tester.runAsync(() async {
        await container.read(pdfToolsSupportedProvider.future);
        await container.read(pdfCapabilitiesProvider.future);
      });
      await pumpFrames(tester, count: 3);
      return container;
    }

    Future<void> tapTile(WidgetTester tester, Key key) async {
      await tester.ensureVisible(find.byKey(key));
      await tester.tap(find.byKey(key));
      await pumpFrames(tester, count: 4);
    }

    Future<void> pick(WidgetTester tester, String name) async {
      final row = find.descendant(of: find.byKey(const ValueKey('pdf-merge-picker-list')), matching: find.text(name));
      expect(row, findsOneWidget, reason: name);
      await tester.tap(row);
      await pumpFrames(tester, count: 4);
    }

    testWidgets('the tab root title bar: the logo and "Dovo", no back button', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      expect(find.byKey(EditHubKeys.seeAll), findsNothing, reason: 'no projects, so Recent has no See all');
      // A tab root without a back button: the logo and "Dovo", with "Editor" as the header's
      // spoken name.
      final titleBar = find.byKey(EditHubKeys.titleBar);
      expect(find.descendant(of: titleBar, matching: find.byKey(const ValueKey('root-title-logo'))), findsOneWidget);
      expect(find.descendant(of: titleBar, matching: find.text('Dovo')), findsOneWidget);
      expect(find.text(EditHubScreen.title), findsNothing);
      expect(tester.getSemantics(find.descendant(of: titleBar, matching: find.text('Dovo'))).label,
          startsWith(EditHubScreen.title));
      expect(find.tooltip('Back'), findsNothing);
    });

    testWidgets('Video: the New project card, then Recent lists the projects newest first; New, a row and See all act',
        (tester) async {
      await setUpLibrary(tester);
      final opened = <String>[];
      var created = 0;
      var seeAll = 0;
      await pump(
        tester,
        overrides: pdfOverrides(),
        onOpenProject: opened.add,
        onNewProject: () => created++,
        onSeeAllProjects: () => seeAll++,
        projects: [
          for (var i = 0; i < 3; i++)
            HomeProject(id: 'p$i', name: 'Project $i', updatedAt: lib.now.subtract(Duration(hours: 1 + i * 5))),
        ],
      );
      final video = find.byKey(EditHubKeys.video);
      final recent = find.byKey(EditHubKeys.recent);
      final newCard = find.descendant(of: video, matching: find.byKey(EditHubKeys.newProject));
      expect(newCard, findsOneWidget);
      expect(find.byType(HomeProjectCard), findsNothing, reason: 'no horizontal card row any more');
      await tester.tap(newCard);
      await tester.pump();
      expect(created, 1);
      final list = find.descendant(of: find.byKey(const PageStorageKey('edit-hub-list-home')), matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('edit-hub-recent-project-p2')), 200, scrollable: list);
      await pumpFrames(tester, count: 2);
      final rows = [for (var i = 0; i < 3; i++) find.descendant(of: recent, matching: find.byKey(ValueKey('edit-hub-recent-project-p$i')))];
      for (final r in rows) {
        expect(r, findsOneWidget);
      }
      expect(tester.getTopLeft(rows[0]).dy, lessThan(tester.getTopLeft(rows[1]).dy));
      await tester.ensureVisible(rows[1]);
      await pumpFrames(tester);
      await tester.tap(rows[1]);
      await pumpFrames(tester);
      expect(opened, ['p1']);
      final seeAllButton = find.descendant(of: recent, matching: find.byKey(EditHubKeys.seeAll));
      expect(find.descendant(of: video, matching: find.byKey(EditHubKeys.seeAll)), findsNothing);
      await tester.ensureVisible(seeAllButton);
      await pumpFrames(tester);
      await tester.tap(seeAllButton);
      await tester.pump();
      expect(seeAll, 1);
    });

    testWidgets('Video with no projects yet holds the New project card alone', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      expect(find.descendant(of: find.byKey(EditHubKeys.video), matching: find.byKey(EditHubKeys.newProject)), findsOneWidget);
      expect(find.byType(HomeProjectCard), findsNothing);
    });

    testWidgets('sections: Photo and Document without the editor, every PDF tool on iOS', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, showVideo: false, overrides: pdfOverrides());
      expect(find.byKey(EditHubKeys.video), findsNothing);
      expect(find.byKey(EditHubKeys.photo), findsOneWidget);
      expect(find.byKey(EditHubKeys.document), findsOneWidget);
      // The hub's own photo tools; the photo editor waits for S8 and Convert for DOVO_PHOTO_TOOLS.
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.rotate)), findsOneWidget);
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.photosToPdf)), findsOneWidget);
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.editPhoto)), findsNothing);
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.convert)), findsNothing);
      for (final tool in EditHubDocumentTool.values) {
        expect(find.byKey(tool.key), findsOneWidget, reason: tool.name);
      }
      // Saved signatures are stored data, not a tool: no row, and not on All.
      expect(find.text('Saved signatures'), findsNothing);
      expect(find.byKey(EditHubKeys.signatures), findsNothing);
      // One list of rows (owner 2026-11-27), in tool order, each with its name, what it does and
      // a chevron, the same height.
      final merge = tester.getRect(find.byKey(EditHubDocumentTool.merge.key));
      final organise = tester.getRect(find.byKey(EditHubDocumentTool.organise.key));
      expect(organise.top, greaterThanOrEqualTo(merge.bottom));
      expect(organise.left, merge.left);
      expect(organise.size, merge.size);
      expect(merge.height, greaterThanOrEqualTo(44));
      for (final tool in EditHubDocumentTool.values) {
        final row = tester.widget<DovoListTile>(find.byKey(tool.key));
        expect((row.title, row.subtitle, row.showChevron), (tool.label, tool.subtitle, true), reason: tool.name);
      }
      final rotate = tester.widget<DovoListTile>(find.byKey(editHubPhotoToolKey(QuickToolId.rotate)));
      expect((rotate.title, rotate.subtitle), ('Rotate photo', 'Save a turned copy'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('only the tools the platform reports; no PDF engine hides Document', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, showVideo: false, overrides: pdfOverrides(tools: const {PdfTool.merge, PdfTool.compress}));
      expect(find.byKey(EditHubDocumentTool.merge.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.compress.key), findsOneWidget);
      expect(find.byKey(EditHubDocumentTool.organise.key), findsNothing);
      expect(find.byKey(EditHubDocumentTool.annotate.key), findsNothing);
      expect(find.byKey(EditHubDocumentTool.sign.key), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await pump(tester, showVideo: false);
      expect(find.byKey(EditHubKeys.document), findsNothing);
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.rotate)), findsOneWidget);
      expect(find.byKey(editHubPhotoToolKey(QuickToolId.photosToPdf)), findsNothing, reason: 'no merge without the PDF tools');
    });

    testWidgets('Merge PDFs picks two or more PDFs, then opens the merge screen', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      await tapTile(tester, EditHubDocumentTool.merge.key);
      expect(find.text('Merge PDFs'), findsWidgets, reason: 'the picker sheet');
      expect(find.text('Beach.jpg'), findsNothing, reason: 'PDFs only');
      await pick(tester, 'Report.pdf');
      final add = find.byKey(const ValueKey('pdf-merge-picker-add'));
      expect(tester.widget<DovoButton>(add).onPressed, isNull, reason: 'two at least');
      await pick(tester, 'Contract.pdf');
      await tester.tap(add);
      await pumpFrames(tester, count: 6);
      expect(routes.pushed, contains('pdf-merge'));
      expect(find.text('2 files'), findsOneWidget);
    });

    for (final (tool, check) in [
      (EditHubDocumentTool.organise, 'pdf-organiser'),
      (EditHubDocumentTool.annotate, 'document-viewer'),
      (EditHubDocumentTool.sign, 'document-viewer'),
      (EditHubDocumentTool.compress, 'compress'),
    ]) {
      testWidgets('${tool.label} picks one PDF, then opens the tool', (tester) async {
        await setUpLibrary(tester);
        await pump(tester, overrides: pdfOverrides());
        await tapTile(tester, tool.key);
        expect(find.text('Choose a PDF'), findsOneWidget);
        expect(find.byKey(const ValueKey('pdf-merge-picker-add')), findsNothing, reason: 'a tap picks');
        await pick(tester, 'Report.pdf');
        await pumpFrames(tester, count: 6);
        switch (tool) {
          case EditHubDocumentTool.compress:
            expect(compressed, ['Report.pdf']);
          case EditHubDocumentTool.annotate || EditHubDocumentTool.sign:
            expect(routes.pushed, contains(check));
            expect(
              tester.widget<PdfToolsScope>(find.byType(PdfToolsScope)).startWith,
              tool == EditHubDocumentTool.annotate ? PdfViewerStartTool.annotate : PdfViewerStartTool.sign,
            );
          case EditHubDocumentTool.organise || EditHubDocumentTool.merge:
            expect(routes.pushed, contains(check));
            expect(find.text('Report.pdf · 3 pages'), findsOneWidget);
        }
      });
    }

    testWidgets('Photos to PDF picks photos, then opens the merge screen', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      await tapTile(tester, editHubPhotoToolKey(QuickToolId.photosToPdf));
      expect(find.text('Report.pdf'), findsNothing, reason: 'photos only');
      await pick(tester, 'Beach.jpg');
      await pick(tester, 'Portrait.heic');
      await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
      await pumpFrames(tester, count: 6);
      expect(routes.pushed, contains('pdf-merge'));
      expect(find.text('2 files'), findsOneWidget);
    });

    testWidgets('Photos to PDF takes one photo too: it becomes a PDF at once, no merge screen', (tester) async {
      _Tools.merges.clear();
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      await tapTile(tester, editHubPhotoToolKey(QuickToolId.photosToPdf));
      await pick(tester, 'Beach.jpg');
      expect(find.text('Make PDF'), findsOneWidget, reason: 'one photo reads as making a PDF, not "Merge 1"');
      await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
      for (var i = 0; i < 200 && _Tools.merges.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(routes.pushed, isNot(contains('pdf-merge')));
      expect(_Tools.merges, [1], reason: 'the merge tool made a one-page PDF of it');
      await pumpFrames(tester, count: 8);
    });

    testWidgets('a Photo tools sheet gets Rotate photo and Photos to PDF from the hub, which runs them on the chosen photos',
        (tester) async {
      await setUpLibrary(tester);
      final container = await pump(tester, overrides: [
        ...pdfOverrides(),
        quickToolsPortProvider.overrideWith((ref) => ref.watch(editHubQuickToolsPortProvider)),
      ]);
      final port = container.read(editHubQuickToolsPortProvider);
      expect([for (final t in port.shellTools) t.id], [QuickToolId.rotate, QuickToolId.photosToPdf]);
      final context = tester.element(find.byKey(EditHubKeys.photo));
      QuickToolInput input(String name) => QuickToolInput.ofEntry(files[name]!, lib.store.paths.entryFile(files[name]!.id, name));

      // Several photos: one PDF of them, through the merge screen as from the hub.
      unawaited(port.runShellTool!(context, photosToPdfTool, [input('Beach.jpg'), input('Portrait.heic')]));
      await pumpFrames(tester, count: 8);
      expect(routes.pushed, contains('pdf-merge'));
      expect(find.text('2 files'), findsOneWidget);
      Navigator.of(tester.element(find.text('2 files'))).pop();
      await pumpFrames(tester, count: 8);

      // Rotate photo: the hub's sheet asks which way.
      unawaited(port.runShellTool!(context, rotatePhotoTool, [input('Beach.jpg')]));
      await pumpFrames(tester, count: 8);
      expect(find.text('Rotate and save a copy'), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-hub-rotate-1')), findsOneWidget);
    });

    group('photo tools (DOVO_PHOTO_TOOLS)', () {
      List<Override> toolOverrides() {
        PhotoFlags.debugToolsOverride = true;
        addTearDown(PhotoFlags.debugReset);
        return [
          ...pdfOverrides(),
          imageEngineProvider.overrideWithValue(FakeImageEngine()),
          quickToolsPortProvider.overrideWith((ref) => ref.watch(editHubQuickToolsPortProvider)),
        ];
      }

      testWidgets('Convert photo lists under Photo, picks photos, then opens its screen on them', (tester) async {
        await setUpLibrary(tester);
        await pump(tester, overrides: [
          ...toolOverrides(),
          editHubPhotoToolsProvider.overrideWithValue(const [convertPhotoTool, rotatePhotoTool]),
        ]);
        final convert = find.byKey(editHubPhotoToolKey(QuickToolId.convert));
        expect(convert, findsOneWidget);
        expect(find.descendant(of: find.byKey(EditHubKeys.photo), matching: convert), findsOneWidget);
        expect(tester.getRect(convert).bottom, lessThanOrEqualTo(tester.getRect(find.byKey(editHubPhotoToolKey(QuickToolId.rotate))).top),
            reason: 'catalog order: Convert before Rotate');
        expect(find.byKey(const ValueKey('edit-hub-photo-group-convert')), findsNothing, reason: 'one group: no group labels');
        await tapTile(tester, editHubPhotoToolKey(QuickToolId.convert));
        expect(find.text('Choose photos'), findsOneWidget);
        await pick(tester, 'Beach.jpg');
        await pick(tester, 'Portrait.heic');
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
        await pumpFrames(tester, count: 8);
        expect(find.byKey(QuickToolKeys.run), findsOneWidget);
        expect(find.text('2 photos'), findsOneWidget);
        expect(find.text('Convert 2 photos'), findsOneWidget);
      });

      testWidgets('Open on the result sheet shows only the saved photos, in the order the tool made them', (tester) async {
        await setUpLibrary(tester);
        await lib.add(tester, 'Sunset.png');
        final container = await pump(tester, overrides: toolOverrides());
        final port = container.read(editHubQuickToolsPortProvider);
        final context = tester.element(find.byKey(EditHubKeys.photo));
        unawaited(port.openSaved!(context, [files['Portrait.heic']!, files['Beach.jpg']!]));
        await pumpFrames(tester, count: 8);
        String text(String key) => tester.widget<Text>(find.byKey(ValueKey(key))).data!;
        expect(text('photo-viewer-position'), '1 of 2', reason: 'not every photo in the library');
        expect(text('photo-viewer-name'), 'Portrait.heic');
      });

      testWidgets('the photo tools are one list without group labels; PDF to photos lists under Document', (tester) async {
        await setUpLibrary(tester);
        const border = QuickToolDefinition(id: QuickToolId.border, title: 'Border', description: 'A frame around photos', icon: DovoIcons.border, builder: _toolScreen);
        const pdfToPhotos = QuickToolDefinition(
          id: QuickToolId.pdfToPhotos,
          title: 'PDF to photos',
          description: 'Each page as a photo',
          icon: DovoIcons.pdfToPhotos,
          accepts: QuickToolAccepts.pdfs,
          builder: _toolScreen,
        );
        await pump(tester, overrides: [
          ...toolOverrides(),
          editHubPhotoToolsProvider.overrideWithValue(const [convertPhotoTool, rotatePhotoTool, border, pdfToPhotos]),
        ]);
        expect(find.descendant(of: find.byKey(EditHubKeys.photo), matching: find.byType(DovoGroupedList)), findsOneWidget);
        expect(find.text('Convert and size'), findsNothing);
        expect(find.text('Frames and layouts'), findsNothing);
        expect(find.descendant(of: find.byKey(EditHubKeys.photo), matching: find.byKey(editHubPhotoToolKey(QuickToolId.pdfToPhotos))), findsNothing);
        expect(find.descendant(of: find.byKey(EditHubKeys.document), matching: find.byKey(editHubPhotoToolKey(QuickToolId.pdfToPhotos))), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('Rotate photo picks a photo, asks the turn and runs the save', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, overrides: pdfOverrides());
      await tapTile(tester, editHubPhotoToolKey(QuickToolId.rotate));
      expect(find.text('Choose a photo'), findsOneWidget);
      await pick(tester, 'Beach.jpg');
      expect(find.text('Rotate right'), findsOneWidget);
      expect(find.text('Rotate left'), findsOneWidget);
      expect(find.text('Upside down'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('edit-hub-rotate-1')));
      for (var i = 0; i < 20 && find.textContaining('rotated copy').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      // The fixture's bytes are no real photo: the save reports it, the library is unchanged.
      expect(find.text('The rotated copy couldn’t be made'), findsOneWidget);
      DovoToast.dismiss();
      await pumpFrames(tester, count: 2);
    });

    group('from the device', () {
      late _DevicePicker device;

      List<Override> deviceOverrides() {
        device = _DevicePicker(Directory(staging.path)..createSync(recursive: true));
        return [...pdfOverrides(), importPickerProvider.overrideWithValue(device)];
      }

      /// Lets the import queue run (real I/O) until [done].
      Future<void> until(WidgetTester tester, bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(done(), isTrue);
      }

      List<FileEntry> named(String name) => [for (final e in lib.store.reader.allEntries()) if (e.displayName == name) e];

      testWidgets('Rotate photo: From Photos imports one photo and runs the tool on it', (tester) async {
        await setUpLibrary(tester);
        await pump(tester, overrides: deviceOverrides());
        await tapTile(tester, editHubPhotoToolKey(QuickToolId.rotate));
        expect(find.text('Choose a photo'), findsOneWidget);
        expect(find.text('From Photos'), findsOneWidget);
        expect(find.text('From Files'), findsOneWidget);
        device.picks = [('IMG_0001.heic', List.generate(64, (i) => i))];
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-photos')));
        await until(tester, () => find.text('Rotate right').evaluate().isNotEmpty);
        expect(device.photoCalls, [(PhotoPickFilter.photos, 1)], reason: 'one photo, a Live Photo as its still');
        final imported = named('IMG_0001.heic');
        expect(imported, hasLength(1), reason: 'the pick is in the library now');
        expect(imported.single.kind, FileKind.photo);
      });

      testWidgets('Photos to PDF: several device photos are checked; a repeated pick reuses its library copy', (tester) async {
        await setUpLibrary(tester);
        await pump(tester, overrides: deviceOverrides());
        await tapTile(tester, editHubPhotoToolKey(QuickToolId.photosToPdf));
        device.picks = [('IMG_0002.jpg', List.generate(80, (i) => i)), ('IMG_0003.png', List.generate(90, (i) => 255 - i))];
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-photos')));
        await until(tester, () => find.text('Merge 2').evaluate().isNotEmpty);
        expect(device.photoCalls, [(PhotoPickFilter.photos, 0)], reason: 'several photos');
        final before = lib.store.reader.allEntries().length;

        device.picks = [('IMG_0002 copy.jpg', List.generate(80, (i) => i))];
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-files')));
        await until(tester, () => device.fileCalls.isNotEmpty && find.byKey(const ValueKey('pdf-merge-picker-importing')).evaluate().isEmpty);
        expect(device.fileCalls.single.$2, ['public.image']);
        expect(lib.store.reader.allEntries().length, before, reason: 'already in Dovo: not copied again');
        expect(named('IMG_0002.jpg'), hasLength(1));
        expect(find.text('Merge 2'), findsOneWidget, reason: 'the same photo, listed once');

        await tester.ensureVisible(find.byKey(const ValueKey('pdf-merge-picker-add')));
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
        await pumpFrames(tester, count: 6);
        expect(routes.pushed, contains('pdf-merge'));
        expect(find.text('2 files'), findsOneWidget);
      });

      testWidgets('Merge PDFs offers Files only and takes PDFs from it', (tester) async {
        await setUpLibrary(tester);
        await pump(tester, overrides: deviceOverrides());
        await tapTile(tester, EditHubDocumentTool.merge.key);
        expect(find.text('From Photos'), findsNothing, reason: 'the photo library holds no PDFs');
        expect(find.text('From Files'), findsOneWidget);
        device.picks = [('Scan.pdf', List.generate(120, (i) => i % 7))];
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-files')));
        await until(tester, () => find.text('Merge 1').evaluate().isNotEmpty);
        expect(device.fileCalls.single.$1, isTrue, reason: 'several files');
        expect(device.fileCalls.single.$2, ['com.adobe.pdf']);
        await pick(tester, 'Report.pdf');
        await tester.ensureVisible(find.byKey(const ValueKey('pdf-merge-picker-add')));
        await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
        await pumpFrames(tester, count: 6);
        expect(routes.pushed, contains('pdf-merge'));
        expect(find.text('2 files'), findsOneWidget);
      });
    });

    testWidgets('filter tabs like Library: All, Video, Photo, Document show their sections only', (tester) async {
      await setUpLibrary(tester);
      await lib.add(tester, 'Report (merged).pdf');
      await pump(
        tester,
        overrides: pdfOverrides(),
        projects: [HomeProject(id: 'trip', name: 'Trip', updatedAt: lib.now)],
      );
      final strip = find.byKey(EditHubKeys.tabs);
      expect(strip, findsOneWidget);
      for (final label in ['All', 'Video', 'Photo', 'Document']) {
        expect(find.descendant(of: strip, matching: find.text(label)), findsOneWidget, reason: label);
      }
      // A section's title: only All labels its sections; a kind tab shows its own section untitled.
      Finder title(String text) =>
          find.byWidgetPredicate((w) => w is DovoSectionHeader && w.title == text);
      Future<void> pick(HomeTab tab) async {
        await tester.ensureVisible(find.byKey(homeTabKey(tab)));
        await tester.pump();
        await tester.tap(find.byKey(homeTabKey(tab)));
        await pumpFrames(tester, count: 4);
        expect(tester.takeException(), isNull);
        if (tab != HomeTab.home) {
          for (final kind in ['Video', 'Photo', 'Document']) {
            expect(title(kind), findsNothing, reason: '$kind title on the ${tab.name} tab');
          }
        }
      }

      expect(title('Video'), findsOneWidget, reason: 'All titles its sections');
      // The bar line under the tabs runs from screen edge to screen edge (no side margin).
      final edge = tester.getRect(find.byType(DovoBarEdge).first);
      final view = tester.view.physicalSize / tester.view.devicePixelRatio;
      expect(edge.left, 0);
      expect(edge.width, view.width);

      expect(find.byKey(EditHubKeys.video), findsOneWidget);
      await pick(HomeTab.videos);
      expect(find.byKey(EditHubKeys.video), findsOneWidget);
      expect(find.byKey(EditHubKeys.photo), findsNothing);
      expect(find.byKey(EditHubKeys.document), findsNothing);
      await pick(HomeTab.photos);
      expect(find.byKey(EditHubKeys.photo), findsOneWidget);
      expect(find.byKey(EditHubKeys.video), findsNothing);
      expect(find.byKey(EditHubKeys.recent), findsNothing, reason: 'no recent photo edits');
      await pick(HomeTab.documents);
      expect(find.byKey(EditHubKeys.document), findsOneWidget);
      expect(find.byKey(EditHubKeys.video), findsNothing);
      await pick(HomeTab.home);
      expect(find.byKey(EditHubKeys.video), findsOneWidget);
      expect(title('Video'), findsOneWidget);
    });

    testWidgets('the Document tab lists Saved signatures under its tools, with the count', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, showVideo: false, overrides: pdfOverrides());
      expect(find.byKey(EditHubKeys.signatures), findsNothing, reason: 'not on All');
      await tester.tap(find.byKey(homeTabKey(HomeTab.documents)));
      await pumpFrames(tester, count: 4);
      final section = find.byKey(EditHubKeys.signatures);
      expect(section, findsOneWidget);
      expect(find.descendant(of: section, matching: find.text('Signatures')), findsOneWidget);
      final row = find.byKey(EditHubKeys.savedSignatures);
      expect(find.descendant(of: row, matching: find.text('Saved signatures')), findsOneWidget);
      expect(tester.widget<DovoListTile>(find.descendant(of: row, matching: find.byType(DovoListTile))).value, '0');
      // Under the tools, never among them.
      expect(tester.getRect(section).top, greaterThanOrEqualTo(tester.getRect(find.byKey(EditHubKeys.document)).bottom));
      expect(find.descendant(of: find.byKey(EditHubKeys.tools), matching: find.text('Saved signatures')), findsNothing);

      await tester.ensureVisible(row);
      await tester.tap(row);
      await pumpFrames(tester, count: 6);
      expect(find.text('Used by Sign in any PDF'), findsOneWidget, reason: 'the Saved signatures page');
    });

    testWidgets('a search finds Saved signatures as a row, not among the Tools', (tester) async {
      await setUpLibrary(tester);
      await pump(tester, showVideo: false, overrides: pdfOverrides());
      await tester.enterText(find.byKey(EditHubKeys.searchField), 'signature');
      await pumpFrames(tester, count: 3);
      expect(find.byKey(EditHubKeys.resultsSignatures), findsOneWidget);
      expect(find.descendant(of: find.byKey(EditHubKeys.resultsTools), matching: find.text('Saved signatures')), findsNothing);
      expect(find.descendant(of: find.byKey(EditHubKeys.resultsTools), matching: find.byKey(EditHubDocumentTool.sign.key)),
          findsOneWidget);
    });

    test('the Recent rows each tab shows', () {
      final project = EditHubRecentProject(HomeProject(id: 'p', name: 'P', updatedAt: DateTime.utc(2026)));
      final all = <EditHubRecent>[project];
      expect(editHubRecentFor(HomeTab.home, all), all);
      expect(editHubRecentFor(HomeTab.videos, all), all);
      expect(editHubRecentFor(HomeTab.photos, all), isEmpty);
      expect(editHubRecentFor(HomeTab.documents, all), isEmpty);
      expect(editHubTabs(showVideo: false, photoTools: true, documentTools: true), [HomeTab.home, HomeTab.photos, HomeTab.documents]);
      expect(editHubTabLabel(HomeTab.home), 'All');
    });

    testWidgets('Recent mixes projects and PDF outputs, newest first; rows open their items', (tester) async {
      await setUpLibrary(tester);
      final merged = await lib.add(tester, 'Report (merged).pdf');
      lib.now = lib.now.add(const Duration(hours: 2));
      final signed = await lib.add(tester, 'Contract (signed) (2).pdf');
      lib.now = lib.now.add(const Duration(hours: 1));
      final opened = <String>[];
      await pump(
        tester,
        overrides: pdfOverrides(),
        onOpenProject: opened.add,
        projects: [
          HomeProject(id: 'newest', name: 'Trip', updatedAt: lib.now.subtract(const Duration(minutes: 5))),
          HomeProject(id: 'middle', name: 'Party', updatedAt: merged.addedAt.add(const Duration(hours: 1))),
          HomeProject(id: 'oldest', name: 'Old', updatedAt: merged.addedAt.subtract(const Duration(days: 3))),
        ],
      );
      final recent = find.byKey(EditHubKeys.recent);
      final list = find.descendant(of: find.byKey(const PageStorageKey('edit-hub-list-home')), matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('edit-hub-recent-project-oldest')), 200, scrollable: list);
      await pumpFrames(tester, count: 2);
      final rows = [
        const ValueKey('edit-hub-recent-project-newest'),
        ValueKey('edit-hub-recent-file-${signed.id.value}'),
        const ValueKey('edit-hub-recent-project-middle'),
        ValueKey('edit-hub-recent-file-${merged.id.value}'),
        const ValueKey('edit-hub-recent-project-oldest'),
      ];
      for (var i = 1; i < rows.length; i++) {
        expect(tester.getTopLeft(find.byKey(rows[i])).dy, greaterThan(tester.getTopLeft(find.byKey(rows[i - 1])).dy), reason: '$i');
      }
      expect(find.text('Signed PDF · Saved 1 h ago'), findsOneWidget);
      expect(find.byKey(const ValueKey('edit-hub-recent-file-')), findsNothing);
      expect(find.descendant(of: recent, matching: find.text('Report.pdf')), findsNothing, reason: 'originals are not edits');

      // PDF outputs lead with the file's own thumbnail tile, like Library's rows.
      expect(find.descendant(of: find.byKey(rows[1]), matching: find.byType(LibraryEntryLeading)), findsOneWidget);

      await tester.tap(find.byKey(rows.first));
      await pumpFrames(tester, count: 2);
      expect(opened, ['newest']);
      await tester.ensureVisible(find.byKey(rows[1]));
      await tester.tap(find.byKey(rows[1]));
      await pumpFrames(tester, count: 6);
      expect(routes.pushed, contains('document-viewer'));
    });

    testWidgets('REGRESSION: a Recent project row shows its poster; the icon tile only without one', (tester) async {
      // Every project row led with the project icon, even when the project had a poster.
      await setUpLibrary(tester);
      final poster = '${staging.path}/poster.jpg';
      await pump(
        tester,
        overrides: pdfOverrides(),
        projects: [
          HomeProject(id: 'shot', name: 'Trip', updatedAt: lib.now.subtract(const Duration(minutes: 5)), thumbnailPath: poster),
          HomeProject(id: 'new', name: 'Empty', updatedAt: lib.now.subtract(const Duration(hours: 1))),
        ],
      );
      final list = find.descendant(of: find.byKey(const PageStorageKey('edit-hub-list-home')), matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('edit-hub-recent-project-new')), 200, scrollable: list);
      await pumpFrames(tester, count: 2);
      final shot = find.byKey(const ValueKey('edit-hub-recent-project-shot'));
      final image = tester.widget<Image>(find.descendant(of: shot, matching: find.byType(Image)));
      final file = (image.image as ResizeImage).imageProvider as FileImage;
      expect(file.file.path, poster);
      expect(find.descendant(of: shot, matching: find.byType(DovoIconTile)), findsNothing);
      final empty = find.byKey(const ValueKey('edit-hub-recent-project-new'));
      expect(find.descendant(of: empty, matching: find.byType(DovoIconTile)), findsOneWidget);
      expect(find.descendant(of: empty, matching: find.byType(Image)), findsNothing);
    });
  });
}

/// A stand-in tool screen (the hub only lists the tool).
Widget _toolScreen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) => const SizedBox();
