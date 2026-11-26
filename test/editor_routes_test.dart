// OWNER: INT-02
//
// The editor's app routes and entry points (ARCH §17.1, D-17, D-31): `/projects`,
// `/editor/:projectId?t=`, `/settings/editor`, the Home edit button, the Settings "Video editor" row
// and the Settings › Storage contributors, gated by platform and the DOVO_EDITOR flag.

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:dovo/app.dart';
import 'package:dovo/edit_hub/edit_hub_screen.dart';
import 'package:dovo/router/app_router.dart';
import 'package:dovo/wiring/projects_wiring.dart' show homeProjectsOverrides;
import 'package:dovo_editor/dovo_editor.dart';
import 'package:dovo_editor_core/store.dart' show EmptyProjectSpec, StoreRoots;
import 'package:dovo_editor_core/testing.dart' show MemoryStoreFs;
import 'package:dovo_editor_engine_api/testing.dart' show FakeEditorEngine;
import 'package:dovo_features/dovo_features.dart';
// ignore: implementation_imports
import 'package:dovo_features/src/flags.dart' show FeatureFlags;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_test_utils.dart';
import 'tooltip_finder.dart';

const _roots = StoreRoots(support: '/fake/support', cache: '/fake/cache', documents: '/fake/documents');
const _editorTooltip = 'Video editor';

/// The app on [platform] with the editor flag [flag], wired like `main.dart` does.
Future<_App> _pumpApp(WidgetTester tester, {required TargetPlatform platform, required bool flag}) async {
  debugDefaultTargetPlatformOverride = platform;
  EditorFlags.debugEditorOverride = flag;
  useSurface(tester, const TestSurface(Size(390, 844), 1.0));
  final env = await LibraryTestEnv.create();
  final engine = FakeEditorEngine();
  final editor = await EditorBootstrap.create(
    engine: EditorAvailability.platform is EditorSupported ? engine : null,
    roots: _roots,
    prefs: EditorPrefs.memory(),
    fs: MemoryStoreFs(),
    startGc: false,
    listenToLifecycle: false,
    onOpenProjects: openProjects,
  );
  // The Home's and the Edit hub's project cards read the editor's store, as main.dart wires them.
  final container = ProviderContainer(overrides: [...env.overrides, ...editor, if (flag) ...homeProjectsOverrides()]);
  await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const DovoApp()));
  await pumpFrames(tester);
  return _App(tester, env, container, engine);
}

class _App {
  _App(this.tester, this.env, this.container, this.engine);

  final WidgetTester tester;
  final LibraryTestEnv env;
  final ProviderContainer container;
  final FakeEditorEngine engine;

  GoRouter get router => GoRouter.of(tester.element(find.byType(Navigator).first));

  String get location => router.state.uri.toString();

  Future<void> go(String location) async {
    router.go(location);
    await pumpFrames(tester, count: 10);
  }

  Future<void> dispose() async {
    DovoToast.dismiss();
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester, count: 40);
    await container.read(editorRuntimeProvider)?.dispose();
    container.dispose();
    await env.dispose();
    debugDefaultTargetPlatformOverride = null;
    EditorFlags.debugEditorOverride = null;
  }
}

void main() {
  group('platform gate', () {
    test('supported only on iOS/Android with DOVO_EDITOR; hidden on desktop and web', () {
      for (final platform in TargetPlatform.values) {
        for (final flag in [true, false]) {
          final support = EditorAvailability.resolve(platform: platform, editorFlag: flag);
          final mobile = platform == TargetPlatform.iOS || platform == TargetPlatform.android;
          expect(support.showsEntryPoints, mobile && flag, reason: '$platform flag=$flag');
          if (!mobile) expect(support, const EditorHidden(EditorHiddenReason.platform));
          if (mobile && !flag) expect(support, const EditorHidden(EditorHiddenReason.flagOff));
        }
      }
      expect(EditorAvailability.resolve(platform: TargetPlatform.iOS, editorFlag: true, isWeb: true).showsEntryPoints, isFalse);
    });

    test('editor locations encode the id and the playhead', () {
      expect(editorLocation(const ProjectId('pr_abc')), '/editor/pr_abc');
      expect(editorLocation(const ProjectId('pr_abc'), initialPlayhead: 1500000), '/editor/pr_abc?t=1500000');
      expect(editorLocation(const ProjectId('a/b')), '/editor/a%2Fb');
    });
  });

  group('macOS (D-17)', () {
    testWidgets('no edit button, no Video editor row, no storage contributor; editor routes redirect to /', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.macOS, flag: true);
      try {
        expect(find.byType(DovoHomeScreen), findsOneWidget);
        expect(find.tooltip(_editorTooltip), findsNothing);
        expect(app.container.read(storageContributorsProvider), isEmpty);
        expect(app.container.read(editorRuntimeProvider), isNull);
        expect(app.engine.log.calls, isEmpty);

        await app.go('/settings');
        expect(find.byType(DovoSettingsScreen), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-video-editor')), findsNothing);
        expect(find.text('Video editor'), findsNothing);

        for (final location in ['/projects', '/editor/x', '/editor/x?t=1000', '/settings/editor']) {
          await app.go(location);
          expect(app.location, '/', reason: location);
          expect(find.byType(ProjectsScreen), findsNothing);
          expect(find.byType(EditorScreen), findsNothing);
          expect(find.byType(EditorSettingsScreen), findsNothing);
        }
        expect(tester.takeException(), isNull);
      } finally {
        await app.dispose();
      }
    });
  });

  group('iOS/Android with DOVO_EDITOR off', () {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      testWidgets('$platform: hidden entry points and redirects', (tester) async {
        final app = await _pumpApp(tester, platform: platform, flag: false);
        try {
          expect(find.tooltip(_editorTooltip), findsNothing);
          expect(app.container.read(storageContributorsProvider), isEmpty);
          await app.go('/projects');
          expect(app.location, '/');
          await app.go('/editor/pr_x');
          expect(app.location, '/');
        } finally {
          await app.dispose();
        }
      });
    }
  });

  group('iOS/Android with DOVO_EDITOR on', () {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      testWidgets('$platform: the tab bar Editor opens the Editor tab root; storage lists the editor contributors', (tester) async {
        final app = await _pumpApp(tester, platform: platform, flag: true);
        try {
          expect(app.container.read(storageContributorsProvider).map((c) => c.id), ['editor.projects', 'editor.waves', 'editor.cache', 'editor.exports']);

          final button = find.tooltip(_editorTooltip);
          expect(button, findsOneWidget);
          await tester.tap(button);
          await pumpFrames(tester, count: 10);
          expect(app.location, editLocation);
          final hub = tester.widget<EditHubScreen>(find.byType(EditHubScreen));
          expect(hub.showVideo, isTrue);
          expect(hub.showFiles, isFalse, reason: 'DOVO_FILES_HOME is off');
          expect(tester.takeException(), isNull);
        } finally {
          await app.dispose();
        }
      });
    }

    testWidgets('deep link /editor/<unknown> shows the unavailable empty state', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: true);
      try {
        await app.go('/editor/pr_missing0001?t=2000000');
        expect(app.location, '/editor/pr_missing0001?t=2000000');
        final screen = tester.widget<EditorScreen>(find.byType(EditorScreen));
        expect(screen.projectId, const ProjectId('pr_missing0001'));
        expect(screen.initialPlayhead, 2000000);
        expect(find.text("This project isn't available"), findsOneWidget);
        expect(find.text('Go to Projects'), findsOneWidget);

        // On a phone, Go to Projects returns to the Editor tab root (the Edit hub).
        await tester.tap(find.text('Go to Projects'));
        await pumpFrames(tester, count: 10);
        expect(app.location, editLocation);
        expect(find.byType(EditHubScreen), findsOneWidget);
        expect(find.byType(HomePhoneTabBar), findsOneWidget);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('a malformed t is ignored', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.android, flag: true);
      try {
        await app.go('/editor/pr_missing0002?t=abc');
        expect(tester.widget<EditorScreen>(find.byType(EditorScreen)).initialPlayhead, isNull);
        await app.go('/editor/pr_missing0002?t=-5');
        expect(tester.widget<EditorScreen>(find.byType(EditorScreen)).initialPlayhead, isNull);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('Settings shows the Video editor row, which opens /settings/editor', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: true);
      try {
        await app.go('/settings');
        final row = find.byKey(const ValueKey('settings-video-editor'));
        expect(row, findsOneWidget);
        // Centred, not at the top edge where the floating top bar covers it.
        await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
        await pumpFrames(tester);
        await tester.tap(row.hitTestable());
        await pumpFrames(tester, count: 10);
        expect(app.location, editorSettingsLocation);
        expect(find.byType(EditorSettingsScreen), findsOneWidget);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('Projects opens a project in the editor and its storage link opens Settings › Storage', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: true);
      try {
        final repo = app.container.read(projectRepositoryProvider);
        final id = await repo.create(const EmptyProjectSpec(name: 'Trip'));
        await app.go('/projects');
        final card = find.byKey(ValueKey('project-card-$id'));
        expect(card, findsOneWidget);
        await tester.tap(card);
        await pumpFrames(tester, count: 10);
        expect(app.location, editorLocation(id));
        expect(find.byType(EditorScreen), findsOneWidget);

        // System back runs the editor's close flow (flush, close), then the router pops to Projects.
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 20);
        expect(find.byType(EditorScreen), findsNothing);
        expect(app.location, projectsLocation);
        expect(app.container.read(editorRuntimeProvider)!.repository.openIds, isEmpty);

        final manage = find.byKey(const ValueKey('projects-manage-storage'));
        await tester.ensureVisible(manage);
        await tester.tap(manage);
        await pumpFrames(tester, count: 10);
        expect(app.location, settingsLocation(SettingsDestination.storage));
        expect(find.byType(DovoStorageScreen), findsOneWidget);
      } finally {
        await app.dispose();
      }
    });
  });

  group('the Editor tab root (phones)', () {
    final tabBar = find.byType(HomePhoneTabBar);
    final editTab = find.byKey(const ValueKey('home-tabbar-editor'));
    List<String> selected(WidgetTester tester) =>
        [for (final item in tester.widget<HomePhoneTabBar>(tabBar).items) if (item.selected) item.label];

    testWidgets('shows the Editor hub with the logo and a large "Dovo" title, New project, the tab bar and no back button',
        (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: true);
      try {
        await app.container.read(projectRepositoryProvider).create(const EmptyProjectSpec(name: 'Trip'));
        await tester.tap(editTab);
        await pumpFrames(tester, count: 10);
        expect(app.location, editLocation);
        expect(tabBar, findsOneWidget);
        expect(selected(tester), ['Editor']);
        final hub = find.byType(EditHubScreen);
        expect(find.descendant(of: hub, matching: find.tooltip('Back')), findsNothing);
        // A tab root reads "Dovo" next to the logo, like Library; "Editor" names the header for
        // screen readers.
        final titleBar = find.byKey(EditHubKeys.titleBar);
        expect(find.descendant(of: titleBar, matching: find.byKey(const ValueKey('root-title-logo'))), findsOneWidget);
        expect(find.descendant(of: titleBar, matching: find.text(EditHubScreen.title)), findsNothing);
        final title = find.descendant(of: titleBar, matching: find.text('Dovo'));
        expect(title, findsOneWidget);
        expect(tester.widget<Text>(title).style, DovoTextStyles.largeTitle);
        expect(tester.getSemantics(title), isSemantics(isHeader: true));
        expect(tester.getSemantics(title).label, startsWith(EditHubScreen.title));
        expect(find.byKey(EditHubKeys.video), findsOneWidget);
        expect(find.byKey(EditHubKeys.photo), findsNothing, reason: 'DOVO_FILES_HOME is off');
        expect(find.byKey(EditHubKeys.document), findsNothing);
        expect(find.byKey(EditHubKeys.newProject), findsOneWidget);
        expect(find.descendant(of: find.byKey(EditHubKeys.recent), matching: find.text('Trip')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // See all opens the full Projects screen above the shell.
        await tester.ensureVisible(find.byKey(EditHubKeys.seeAll));
        await pumpFrames(tester);
        await tester.tap(find.byKey(EditHubKeys.seeAll));
        await pumpFrames(tester, count: 10);
        expect(app.location, projectsLocation);
        expect(find.byType(ProjectsScreen), findsOneWidget);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('switching tabs keeps the Editor tab; a project opens full screen and Back returns to Editor', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: true);
      try {
        final id = await app.container.read(projectRepositoryProvider).create(const EmptyProjectSpec(name: 'Trip'));
        await tester.tap(editTab);
        await pumpFrames(tester, count: 10);
        final hub = tester.element(find.byType(EditHubScreen));

        await tester.tap(find.byKey(const ValueKey('home-tabbar-library')));
        await pumpFrames(tester, count: 6);
        expect(app.location, '/');
        expect(selected(tester), ['Library']);
        await tester.tap(find.byKey(const ValueKey('home-tabbar-more')));
        await pumpFrames(tester, count: 6);
        expect(selected(tester), ['More']);
        await tester.tap(editTab);
        await pumpFrames(tester, count: 6);
        expect(app.location, editLocation);
        expect(tester.element(find.byType(EditHubScreen)), same(hub));

        await tester.ensureVisible(find.byKey(ValueKey('edit-hub-recent-project-$id')));
        await pumpFrames(tester);
        await tester.tap(find.byKey(ValueKey('edit-hub-recent-project-$id')));
        await pumpFrames(tester, count: 10);
        expect(app.location, editorLocation(id));
        // The editor covers the tab bar.
        expect(tabBar.hitTestable(), findsNothing);
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 20);
        expect(find.byType(EditorScreen), findsNothing);
        expect(app.location, editLocation);
        expect(selected(tester), ['Editor']);
        expect(tester.element(find.byType(EditHubScreen)), same(hub));
      } finally {
        await app.dispose();
      }
    });

    testWidgets('DOVO_FILES_HOME without the editor: the Editor tab shows the hub without Video', (tester) async {
      FeatureFlags.debugFilesHomeOverride = true;
      addTearDown(FeatureFlags.debugReset);
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: false);
      try {
        expect([for (final item in tester.widget<HomePhoneTabBar>(tabBar).items) item.label], ['Library', 'Editor', 'More']);
        await tester.tap(editTab);
        await pumpFrames(tester, count: 10);
        expect(app.location, editLocation);
        final hub = tester.widget<EditHubScreen>(find.byType(EditHubScreen));
        expect(hub.showVideo, isFalse);
        expect(hub.showFiles, isTrue);
        expect(find.byKey(EditHubKeys.video), findsNothing);
        expect(find.byType(ProjectsScreen), findsNothing);
        expect(tabBar, findsOneWidget);
        expect(find.descendant(of: find.byType(EditHubScreen), matching: find.tooltip('Back')), findsNothing);
      } finally {
        await app.dispose();
      }
    });

    testWidgets('the editor-off build has no Editor tab and /edit redirects to the Home', (tester) async {
      final app = await _pumpApp(tester, platform: TargetPlatform.iOS, flag: false);
      try {
        expect(editTab, findsNothing);
        expect([for (final item in tester.widget<HomePhoneTabBar>(tabBar).items) item.label], ['Library', 'More']);
        await app.go(editLocation);
        expect(app.location, '/');
      } finally {
        await app.dispose();
      }
    });
  });
}
