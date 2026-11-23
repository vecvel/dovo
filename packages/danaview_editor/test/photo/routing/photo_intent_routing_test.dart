// OWNER: VED-01
//
// EditorLauncher's 1.2.0 intents (ARCH v1.2 §6.1, D-130, V2-315), one widget test per intent:
// openPhoto and openPhotoBatch open Still Photo Mode with DANAVIEW_PHOTO_EDITOR on and fall back to
// "Add to new project" (v1.1: a project from the items, opened in the timeline) with it off or for a
// video; newMontage (chronological) and openProject always open the timeline; launch() dispatches
// every intent, including the v1.1 player Edit; the device gate, empty lists and a busy launcher.
// The v1.1 launcher tests (test/app/launcher/) are unchanged.

import 'dart:async';

import 'package:material_ui/material_ui.dart' show Scaffold;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/danaview_editor.dart';
import 'package:danaview_editor/src/app/flags_v12.dart';
import 'package:danaview_editor/src/editor/flows/import_media_sheet.dart';
import 'package:danaview_editor/src/editor/photo/photo_editor_screen.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';
import 'package:danaview_editor_engine_api/testing.dart';

import '../../support/support.dart';

const _photo = EditorMediaRef(pathOrUri: 'content://media/photo/1', displayName: 'IMG_4210.HEIC', width: 4032, height: 3024);
const _photo2 = EditorMediaRef(pathOrUri: 'content://media/photo/2', displayName: 'IMG_4211.HEIC', width: 3024, height: 4032);
const _video = EditorMediaRef(pathOrUri: 'content://media/video/3', displayName: 'Clip.mp4', kind: EditorMediaKind.video);

class _Routes {
  final List<(ProjectId, TimeUs)> timeline = [];
  final List<PhotoEditorSession> still = [];
  Completer<void>? _photoRoute;

  Future<void> openEditor(ProjectId id, TimeUs at) async => timeline.add((id, at));

  Future<void> openPhoto(PhotoEditorSession session) {
    still.add(session);
    return (_photoRoute = Completer<void>()).future;
  }

  void closePhoto() => _photoRoute?.complete();
}

class _Player implements PlayerHandoff {
  final List<String> calls = [];

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> resume() async => calls.add('resume');

  @override
  void showToast(String message) => calls.add('toast');

  @override
  Future<void> suspend({required bool release}) async => calls.add('suspend');
}

class _Run {
  _Run(this.h, this.launcher, this.routes);

  final EditorTestHarness h;
  final EditorLauncher launcher;
  final _Routes routes;
  late BuildContext context;
  EditorLaunchOutcome? outcome;

  FakeProjectRepository get repository => h.repository;
}

Future<_Run> _pump(
  WidgetTester tester, {
  required bool photoEditor,
  EditorCapabilities caps = fakeDefaultCapabilities,
  bool copies = false,
  EditorSurface surface = SurfaceMatrix.phone,
}) async {
  final engine = FakeEditorEngine(caps: caps);
  final space = ImportSpaceCheck(freeBytes: () async => null, needsCopy: (_) async => copies);
  final h = EditorTestHarness(engine: engine, overrides: [importSpaceCheckProvider.overrideWithValue(space)]);
  final launcher = EditorLauncher(
    engine: engine,
    repository: h.repository,
    capabilities: engine.capabilities,
    spaceCheck: () => space,
    photoEditor: photoEditor,
  );
  final run = _Run(h, launcher, _Routes());
  await h.pumpApp(
    tester,
    Scaffold(
      body: Builder(builder: (context) {
        run.context = context;
        return const SizedBox.expand();
      }),
    ),
    surface: surface,
  );
  return run;
}

Future<void> _settle(WidgetTester tester, {int frames = 6}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _start(WidgetTester tester, _Run run, Future<EditorLaunchOutcome> Function() launch) async {
  unawaited(launch().then((o) => run.outcome = o));
  await _settle(tester);
}

List<String> _pickUris(NewProjectSpec spec) => [for (final p in (spec as FromMediaProjectSpec).picks) p.uri];

void main() {
  group('modeFor (D-130)', () {
    test('photo intents open Still Photo Mode only with the flag on and only for photos', () {
      expect(EditorLauncher.modeFor(const OpenPhotoIntent(_photo), photoEditor: true), EditorMode.still);
      expect(EditorLauncher.modeFor(const OpenPhotoIntent(_photo), photoEditor: false), EditorMode.timeline);
      expect(EditorLauncher.modeFor(const OpenPhotoIntent(_video), photoEditor: true), EditorMode.timeline);
      expect(EditorLauncher.modeFor(const OpenPhotoBatchIntent([_photo, _photo2]), photoEditor: true), EditorMode.still);
      expect(EditorLauncher.modeFor(const OpenPhotoBatchIntent([_photo, _photo2]), photoEditor: false), EditorMode.timeline);
      expect(EditorLauncher.modeFor(const OpenPhotoBatchIntent([_photo, _video]), photoEditor: true), EditorMode.timeline);
      expect(EditorLauncher.modeFor(const OpenPhotoBatchIntent([]), photoEditor: true), EditorMode.timeline);
    });

    test('every other intent opens the timeline, flag on or off', () {
      final player = _Player();
      for (final on in [true, false]) {
        expect(EditorLauncher.modeFor(const NewMontageIntent([_photo, _video]), photoEditor: on), EditorMode.timeline);
        expect(EditorLauncher.modeFor(const NewMontageIntent([_photo]), photoEditor: on), EditorMode.timeline);
        expect(EditorLauncher.modeFor(const OpenProjectIntent(ProjectId('p1')), photoEditor: on), EditorMode.timeline);
        expect(
          EditorLauncher.modeFor(
            EditAtPositionIntent(const EditorLaunchRequest(pathOrUri: '/v.mp4', title: 'V', position: Duration.zero), player: player),
            photoEditor: on,
          ),
          EditorMode.timeline,
        );
      }
    });

    test('the default follows the effective DANAVIEW_PHOTO_EDITOR', () {
      addTearDown(EditorFlagsV12.debugReset);
      EditorFlagsV12.debugPhotoEditorOverride = true;
      expect(EditorLauncher.modeFor(const OpenPhotoIntent(_photo)), EditorMode.still);
      EditorFlagsV12.debugPhotoEditorOverride = false;
      expect(EditorLauncher.modeFor(const OpenPhotoIntent(_photo)), EditorMode.timeline);
    });
  });

  group('openPhoto', () {
    testWidgets('flag on: opens Still Photo Mode on the photo; no project, no timeline', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(run.routes.still, hasLength(1));
      expect(run.routes.still.single.photo, _photo);
      expect(run.routes.still.single.isBatch, isFalse);
      expect(run.outcome, isNull, reason: 'completes when the photo screen closes');
      run.routes.closePhoto();
      await _settle(tester);
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.timeline, isEmpty);
      expect(run.repository.createdSpecs, isEmpty);
    });

    testWidgets('flag on, default opener: pushes PhotoEditorScreen and completes when Back pops it', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor));
      expect(find.byType(PhotoEditorScreen), findsOneWidget);
      expect(find.text('IMG_4210.HEIC'), findsOneWidget);
      expect(find.text('4032 × 3024'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('photo.back')));
      await _settle(tester, frames: 4);
      expect(find.byType(PhotoEditorScreen), findsNothing);
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.timeline, isEmpty);
    });

    testWidgets('flag off: "Add to new project" (v1.1): a project from the photo, opened in the timeline', (tester) async {
      final run = await _pump(tester, photoEditor: false);
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.still, isEmpty);
      expect(find.byType(PhotoEditorScreen), findsNothing);
      final spec = run.repository.createdSpecs.single as FromMediaProjectSpec;
      expect(spec.name, 'IMG_4210');
      expect(_pickUris(spec), [_photo.pathOrUri]);
      expect(spec.picks.single.origin, MediaOrigin.library);
      expect(run.routes.timeline.single.$2, 0);
      expect(run.repository.projects.containsKey(run.routes.timeline.single.$1), isTrue);
    });

    testWidgets('a video handed to openPhoto goes to the timeline even with the flag on', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openPhoto(_video, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.still, isEmpty);
      expect(run.routes.timeline, hasLength(1));
      expect((run.repository.createdSpecs.single as FromMediaProjectSpec).name, 'Clip');
    });

    testWidgets('flag off with a managed copy: the import sheet makes the project', (tester) async {
      final run = await _pump(tester, photoEditor: false, copies: true);
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor));
      await _settle(tester, frames: 10);
      // The import sheet runs createProjectImportJob and closes once everything was added.
      expect(run.repository.createdSpecs, hasLength(1));
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.timeline, hasLength(1));
    });

    testWidgets('an unsupported device explains it with the photo title and opens nothing', (tester) async {
      final run = await _pump(tester, photoEditor: true, caps: const EditorCapabilities(supported: false, unsupportedReason: UnsupportedReasons.insufficientMemory));
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(find.text(PhotoLaunchStrings.unsupportedDeviceTitle), findsOneWidget);
      await tester.tap(find.text('OK'));
      await _settle(tester);
      expect(run.outcome, EditorLaunchOutcome.deviceUnsupported);
      expect(run.routes.still, isEmpty);
      expect(run.routes.timeline, isEmpty);
      expect(run.repository.createdSpecs, isEmpty);
    });
  });

  group('openPhotoBatch', () {
    testWidgets('flag on: one Still Photo Mode session over every photo, in order', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(
        tester,
        run,
        () => run.launcher.openPhotoBatch([_photo, _photo2], run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto),
      );
      final session = run.routes.still.single;
      expect(session.photos, [_photo, _photo2]);
      expect(session.index, 0);
      expect(session.isBatch, isTrue);
      run.routes.closePhoto();
      await _settle(tester);
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.repository.createdSpecs, isEmpty);
    });

    testWidgets('flag off: all photos into one new project, opened in the timeline', (tester) async {
      final run = await _pump(tester, photoEditor: false);
      await _start(
        tester,
        run,
        () => run.launcher.openPhotoBatch([_photo, _photo2], run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto),
      );
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.still, isEmpty);
      final spec = run.repository.createdSpecs.single as FromMediaProjectSpec;
      expect(_pickUris(spec), [_photo.pathOrUri, _photo2.pathOrUri]);
      expect(spec.name, PhotoLaunchStrings.montageName);
      expect(run.routes.timeline, hasLength(1));
    });

    testWidgets('an empty batch does nothing', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openPhotoBatch(const [], run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(run.outcome, EditorLaunchOutcome.cancelled);
      expect(run.routes.still, isEmpty);
      expect(run.routes.timeline, isEmpty);
    });
  });

  group('newMontage', () {
    testWidgets('photos and videos in chronological order in a new project, always the timeline', (tester) async {
      for (final on in [true, false]) {
        final run = await _pump(tester, photoEditor: on);
        final a = EditorMediaRef(pathOrUri: 'content://a', displayName: 'a.jpg', takenAt: DateTime(2026, 5, 3));
        final b = EditorMediaRef(pathOrUri: 'content://b', displayName: 'b.mp4', kind: EditorMediaKind.video, takenAt: DateTime(2026, 5, 1));
        const c = EditorMediaRef(pathOrUri: 'content://c', displayName: 'c.jpg');
        final d = EditorMediaRef(pathOrUri: 'content://d', displayName: 'd.jpg', takenAt: DateTime(2026, 5, 1));
        await _start(tester, run, () => run.launcher.newMontage([a, c, b, d], run.context, openEditor: run.routes.openEditor));
        expect(run.outcome, EditorLaunchOutcome.opened);
        final spec = run.repository.createdSpecs.single as FromMediaProjectSpec;
        expect(_pickUris(spec), ['content://b', 'content://d', 'content://a', 'content://c'], reason: 'by date, stable; undated last');
        expect(spec.name, PhotoLaunchStrings.montageName);
        expect(run.routes.timeline.single.$2, 0);
        expect(find.byType(PhotoEditorScreen), findsNothing);
      }
    });

    testWidgets('an empty montage does nothing', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.newMontage(const [], run.context, openEditor: run.routes.openEditor));
      expect(run.outcome, EditorLaunchOutcome.cancelled);
      expect(run.repository.createdSpecs, isEmpty);
    });
  });

  group('openProject and launch()', () {
    testWidgets('openProject opens the timeline at the position, creating nothing', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openProject(const ProjectId('p1'), openEditor: run.routes.openEditor, at: 2000000));
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(run.routes.timeline, [(const ProjectId('p1'), 2000000)]);
      expect(run.repository.createdSpecs, isEmpty);
    });

    testWidgets('launch dispatches each intent to its screen', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      Future<EditorLaunchOutcome> go(EditorIntent intent) =>
          run.launcher.launch(intent, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto);

      await _start(tester, run, () => go(const OpenPhotoIntent(_photo)));
      run.routes.closePhoto();
      await _settle(tester);
      expect(run.routes.still.last.photos, [_photo]);

      await _start(tester, run, () => go(const OpenPhotoBatchIntent([_photo, _photo2])));
      run.routes.closePhoto();
      await _settle(tester);
      expect(run.routes.still.last.photos, [_photo, _photo2]);
      expect(run.routes.timeline, isEmpty);

      await _start(tester, run, () => go(const NewMontageIntent([_photo, _video])));
      expect(run.routes.timeline, hasLength(1));

      await _start(tester, run, () => go(const OpenProjectIntent(ProjectId('p9'), at: 5)));
      expect(run.routes.timeline.last, (const ProjectId('p9'), 5));
      expect(run.routes.still, hasLength(2));
    });

    testWidgets('launch runs the v1.1 player Edit for EditAtPositionIntent', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      final player = _Player();
      await _start(
        tester,
        run,
        () => run.launcher.launch(
          EditAtPositionIntent(const EditorLaunchRequest(pathOrUri: 'content://media/video/9', title: 'Holiday', position: Duration.zero), player: player),
          run.context,
          openEditor: run.routes.openEditor,
          openPhotoEditor: run.routes.openPhoto,
        ),
      );
      expect(run.outcome, EditorLaunchOutcome.opened);
      expect(player.calls.first, 'pause');
      expect(player.calls, containsAllInOrder(['pause', 'suspend', 'resume']));
      expect(run.routes.timeline, hasLength(1));
      expect(run.routes.still, isEmpty);
    });

    testWidgets('a second launch while one runs is refused as busy', (tester) async {
      final run = await _pump(tester, photoEditor: true);
      await _start(tester, run, () => run.launcher.openPhoto(_photo, run.context, openEditor: run.routes.openEditor, openPhotoEditor: run.routes.openPhoto));
      expect(run.launcher.isRunning, isTrue);
      final second = await run.launcher.newMontage(const [_photo], run.context, openEditor: run.routes.openEditor);
      expect(second, EditorLaunchOutcome.busy);
      run.routes.closePhoto();
      await _settle(tester);
      expect(run.launcher.isRunning, isFalse);
    });
  });

  test('EditorMediaRef and PhotoEditorSession never print names or paths (rule 30)', () {
    expect(_photo.toString(), isNot(contains('IMG_4210')));
    expect(_photo.toString(), isNot(contains('content://')));
    final session = PhotoEditorSession(photos: const [_photo, _photo2], index: 1);
    expect(session.toString(), 'PhotoEditorSession(2 of 2)');
    expect(session.photo, _photo2);
    expect(session.at(0).photo, _photo);
    expect(EditorLauncher.baseNameOf('IMG_4210.HEIC'), 'IMG_4210');
    expect(EditorLauncher.baseNameOf('.hidden'), '.hidden');
    expect(EditorLauncher.baseNameOf('noext'), 'noext');
  });
}
