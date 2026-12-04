// EXTENDED: S1-W (S1 wiring: Settings › Privacy, the speed test's open-network toggle from ST-04,
// in the privacy settings slot of INT-101; BUILD_PLAN v1.2 §1A. The speed test itself and its
// one-time consent prompt are reached through the 1.0 `/settings/speed-test` route unchanged.)
// EXTENDED: S2-W (S2 wiring: the Files & Media Home and Settings › Library storage, through
// lib/wiring/files_home_wiring.dart.)
// EXTENDED: S5-W (the OFL texts of the Noto script fonts of the rich subtitles, AIS-22, on
// the licences screen in every build, through lib/wiring/rich_subtitles_wiring.dart.)

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:dovo_data/data.dart' show LibraryRepository;
import 'package:dovo_video/editor.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/edit_hub.dart' show EditHubScreen;
import 'package:dovo_features/files_home.dart' show importServiceProvider, libraryOrganiserProvider, libraryStoreProvider;
import 'package:dovo_library/core.dart' show DuplicatePolicy, ImportSource, RecentItem, RecentItemKind, SourceHint;
import 'package:dovo_features/licences.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoToast, DovoToastKind;

import '../wiring/files_home_wiring.dart' show appHomeScreen, appSettingsSectionsFor;
import '../wiring/rich_subtitles_wiring.dart' show registerSubtitleFontLicenses;

String folderLocation(String path) => '/folder?path=${Uri.encodeQueryComponent(path)}';

String videoPlaylistLocation(String name) => '/video_playlist/${Uri.encodeComponent(name)}';

String morePageLocation(MoreDestination destination) => '$moreLocation/${destination.path}';

/// The Projects screen of the video editor (ARCH §17.1).
const projectsLocation = '/projects';

/// More › Settings (the full screen; the More page opens it as [moreSettingsLocation]).
const settingsLocation = '$moreLocation/settings';

/// More › Settings › Video editor (not a [MoreDestination] value).
const editorSettingsLocation = '$settingsLocation/editor';

/// More › About › Licences.
const licencesLocation = '$moreLocation/about/licences';

/// The phone's More page (the tab bar's More tab root).
const moreLocation = '/more';

/// The phone's Edit tab root: the Edit hub (package:dovo_features/edit_hub.dart) with a large
/// "Edit" title; the video editor's projects when no hub section is on.
const editLocation = '/edit';

/// Settings opened from the More page: settings only (the More page lists the tools and the about
/// pages), scrolled to [section] when set.
String moreSettingsLocation({SettingsSectionSlot? section}) =>
    Uri(path: settingsLocation, queryParameters: {'from': 'more', if (section != null) 'section': section.name}).toString();

/// Registers the licence texts the page shows beyond Flutter's NOTICES: the Figtree app font, the
/// editor's content fonts and the Noto script fonts (OFL-1.1; all but Figtree download on demand).
/// Idempotent.
void registerAppLicenses() {
  registerDovoLicenses();
  registerContentFontLicenses();
  registerSubtitleFontLicenses();
}

/// The editor on [id], seeking exactly to [initialPlayhead] (µs) on open (ARCH §17.1).
String editorLocation(ProjectId id, {TimeUs? initialPlayhead}) {
  final path = '/editor/${Uri.encodeComponent(id)}';
  return initialPlayhead == null ? path : '$path?t=$initialPlayhead';
}

/// Whether `/player` is already the topmost route on [router]. Inspects the
/// last route match rather than `currentConfiguration.uri`, because imperative
/// `push('/player')` keeps `uri` on the underlying route.
bool isRouterOnPlayer(GoRouter router) {
  final matches = router.routerDelegate.currentConfiguration;
  if (matches.isEmpty) return false;
  return matches.last.matchedLocation == '/player';
}

/// Pushes `/player` on [router] unless `/player` is already on top of the stack.
void pushPlayerIfNeeded(GoRouter router) {
  if (!isRouterOnPlayer(router)) {
    unawaited(router.push('/player'));
  }
}

/// Opens the Projects screen (Home edit button, Settings › Storage "Open projects").
void openProjects(BuildContext context) => context.push(projectsLocation);

/// The Home's New project (the Projects tab's primary button): the editor's New project sheet,
/// then the created project in the editor, as on the Projects screen.
Future<void> createProjectFromHome(BuildContext context) async {
  final id = await showNewProjectSheet(context);
  if (id != null && context.mounted) unawaited(context.push(editorLocation(id)));
}

/// The root navigator of the app's router, for navigation that has no widget context (the editor
/// flows' hosts, INT-04).
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'app');

BuildContext? get _rootContext => appNavigatorKey.currentContext;

/// Opens Settings › Privacy Policy (the Auto captions consent view's link, ARCH §20.3).
void openPrivacyPolicy() {
  final context = _rootContext;
  if (context != null) unawaited(context.push(morePageLocation(MoreDestination.privacy)));
}

/// The export flow's navigation (ux.md §11): Play in Dovo plays the file in the player, Free up
/// space opens Settings › Storage, and Keep copy imports directly into Dovo Library.
const ExportHost appExportHost = ExportHost(
  onPlay: _playExport,
  onFreeUpSpace: _openStorage,
  onKeepCopy: _keepExportCopy,
);

Future<String?> _keepExportCopy(String sourcePath, String fileName) async {
  final context = _rootContext;
  if (context == null) return null;
  final container = ProviderScope.containerOf(context, listen: false);
  final imports = container.read(importServiceProvider);
  final store = container.read(libraryStoreProvider);
  if (imports == null || store == null) return null;
  final item = await imports.result(imports.enqueue(
    ImportSource.file(sourcePath, displayName: fileName, sourceHint: SourceHint.editorExport),
    duplicates: DuplicatePolicy.keepBoth,
  ));
  final entry = item.entry ?? item.duplicateOf;
  if (entry == null) return null;
  return store.paths.entryFile(entry.id, entry.displayName);
}

Future<void> _playExport(String path) async {
  final context = _rootContext;
  if (context == null) return;
  final container = ProviderScope.containerOf(context, listen: false);
  await container.read(queueControllerProvider.notifier).playFrom([LibraryRepository.mediaRefForFile(path)]);
  if (context.mounted) unawaited(context.push('/player'));
}

void _openStorage() {
  final context = _rootContext;
  if (context != null) unawaited(context.push(morePageLocation(MoreDestination.storage)));
}

/// The player's Edit action (ARCH §17.1): `EditorLauncher.openFromPlayer` with the player as the
/// handoff, opening `/editor/:id?t=<µs>` and restoring the player when that route pops. A failure
/// before the launcher runs (the editor's services not ready) tells the user instead of nothing.
Future<EditorLaunchOutcome> editFromPlayer(BuildContext context, PlayerEditRequest request) async {
  final EditorLauncher launcher;
  final PlayerControllerHandoff handoff;
  try {
    final container = ProviderScope.containerOf(context, listen: false);
    launcher = container.read(editorLauncherProvider);
    handoff = PlayerControllerHandoff(container.read(playerControllerProvider.notifier), context, position: request.position);
  } on Object {
    if (context.mounted) DovoToast.show(context, "Couldn't open the editor. Try again.", kind: DovoToastKind.error);
    return EditorLaunchOutcome.failed;
  }
  return launcher.openFromPlayer(
    EditorLaunchRequest(
      pathOrUri: request.media.pathOrUri,
      title: request.media.title,
      position: request.position,
      wasPlaying: request.wasPlaying,
    ),
    context,
    player: handoff,
    openEditor: (id, at) => context.push<void>(editorLocation(id, initialPlayhead: at)),
  );
}

/// The last project or video playlist put on Recents: a route rebuilding (a resize, a theme change)
/// doesn't write again.
String? _lastRecent;

/// Puts [ref] of [kind] on Recents when its screen opens.
void _recordRecent(BuildContext context, RecentItemKind kind, String ref) {
  final key = RecentItem.keyOf(kind, ref);
  if (key == _lastRecent) return;
  _lastRecent = key;
  final organiser = ProviderScope.containerOf(context, listen: false).read(libraryOrganiserProvider);
  if (organiser != null) unawaited(organiser.markItemOpened(kind, ref).catchError((Object _) {}));
}

/// [PlayerHandoff] over the app's [PlayerController] (`dovo_features` never imports the editor,
/// so the app root adapts one to the other).
final class PlayerControllerHandoff implements PlayerHandoff {
  /// Creates the handoff; [position] is the Edit request's snapshot.
  PlayerControllerHandoff(this.controller, this.context, {required this.position});

  /// The player.
  final PlayerController controller;

  /// Where toasts show.
  final BuildContext context;

  /// The position the editor opens at and the player returns to.
  final Duration position;

  PlayerResumeToken? _token;

  @override
  Future<void> pause() => controller.pause();

  @override
  Future<void> suspend({required bool release}) async {
    _token = await controller.suspendForEditor(release ? PlayerHandoffMode.release : PlayerHandoffMode.pause, position: position);
  }

  @override
  Future<void> resume() async {
    final token = _token;
    _token = null;
    if (token != null) await controller.resumeAfterEditor(token);
  }

  @override
  void showToast(String message) {
    if (context.mounted) DovoToast.show(context, message, kind: DovoToastKind.info);
  }
}

/// Whether the editor is reachable: iOS/Android with `DOVO_EDITOR` (D-17, D-31) and wired by
/// `EditorBootstrap` (a failed wiring hides it like an unsupported platform).
bool editorReachable(BuildContext context) {
  if (!EditorAvailability.showsEntryPoints) return false;
  final container = ProviderScope.containerOf(context, listen: false);
  return container.read(editorRuntimeProvider) != null;
}

String? _editorGate(BuildContext context, GoRouterState state) => editorReachable(context) ? null : '/';

/// The `t` query parameter (µs, non-negative), or null.
TimeUs? _initialPlayheadOf(GoRouterState state) {
  final t = int.tryParse(state.uri.queryParameters['t'] ?? '');
  return t == null || t < 0 ? null : t;
}

/// Goes back to the Home and shows its [tab] (Storage's Manage).
void openHomeTab(BuildContext context, HomeTab tab) {
  ProviderScope.containerOf(context, listen: false).read(homeTabRequestProvider.notifier).set(tab);
  context.go('/');
}

bool _speakerCareShown(BuildContext context) =>
    ProviderScope.containerOf(context, listen: false).read(speakerCareAvailableProvider);

void _back(BuildContext context) => context.canPop() ? context.pop() : context.go('/');

Widget _morePage(BuildContext context, MoreDestination destination) {
  void back() => _back(context);
  return switch (destination) {
    MoreDestination.profile => DovoProfileScreen(onBack: back),
    MoreDestination.speedTest => DovoSpeedTestScreen(onBack: back),
    MoreDestination.streamCheck => DovoStreamCheckScreen(onBack: back, onOpenPlayer: () => context.push('/player')),
    MoreDestination.mediaInfo => DovoMediaInfoScreen(onBack: back),
    MoreDestination.dataUsage => DovoDataUsageScreen(onBack: back),
    MoreDestination.speakerCare => DovoSpeakerCareScreen(onBack: back),
    MoreDestination.storage => DovoStorageScreen(
        onBack: back,
        // Manage opens the type's tab of the Files & Media Home.
        onOpenLibraryTab: (tab) => openHomeTab(context, tab),
      ),
    MoreDestination.about => DovoAboutScreen(
        onBack: back,
        onOpenPrivacy: () => context.push(morePageLocation(MoreDestination.privacy)),
        onOpenTerms: () => context.push(morePageLocation(MoreDestination.terms)),
        onOpenLicenses: () => context.push(licencesLocation),
      ),
    MoreDestination.privacy => DovoLegalScreen(document: LegalDocument.privacy, onBack: back),
    MoreDestination.terms => DovoLegalScreen(document: LegalDocument.terms, onBack: back),
  };
}

/// The 1.2.0 Settings sections the app shows (INT-101 slots). S1 adds Settings › Privacy (ST-04,
/// no flag: the open-network speed test is consent-gated); S2 adds Library storage (HOM-17); the
/// search index (INT-103, S7) joins with its slice.
SettingsSections get appSettingsSections => appSettingsSectionsFor(const SettingsSections(privacy: buildPrivacySettingsSection));

/// The phone tab bar's tabs, one shell branch each, in branch order.
const _branchTabs = [DovoRootTab.library, DovoRootTab.edit, DovoRootTab.more];

/// The tab roots: Library (the Home), Edit and More are branches of one stateful shell, so each
/// tab keeps its state and the phone tab bar stays visible (owner request 2026-11-22). Every other
/// page is a top-level route pushed above the shell, with a back button: Back returns to the tab it
/// was opened from. Full-screen surfaces (the editor, the player) cover the bar the same way.
GoRouter createAppRouter() => GoRouter(
      navigatorKey: appNavigatorKey,
      initialLocation: '/',
      // Unknown locations (e.g. a file URL the OS handed over) land on Home instead of an error page.
      onException: (context, state, router) => router.go('/'),
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (context, state, shell) => DovoPhoneTabShell(
            tabs: _branchTabs,
            current: _branchTabs[shell.currentIndex],
            onSelect: (tab) {
              final index = _branchTabs.indexOf(tab);
              shell.goBranch(index, initialLocation: index == shell.currentIndex);
            },
            child: shell,
          ),
          branches: [
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/',
                  name: 'home',
                  // On phones the shell draws the tab bar; the editor and settings callbacks
                  // serve the tablet and desktop top bar.
                  builder: (context, state) => appHomeScreen(
                    onOpenPlayer: () => context.push('/player'),
                    onOpenFolder: (path) => context.push(folderLocation(path)),
                    onOpenVideoPlaylist: (name) => context.push(videoPlaylistLocation(name)),
                    onOpenSettings: () => context.push(settingsLocation),
                    onOpenEditor: editorReachable(context) ? () => openProjects(context) : null,
                    onOpenProjects: editorReachable(context) ? () => openProjects(context) : null,
                    onOpenProject: editorReachable(context) ? (id) => context.push(editorLocation(ProjectId(id))) : null,
                    onNewProject: editorReachable(context) ? () => unawaited(createProjectFromHome(context)) : null,
                  ),
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: editLocation,
                  name: 'edit',
                  builder: (context, state) => _TabRoot(builder: (context, onBack) {
                    final video = editorReachable(context);
                    return EditHubScreen(
                      showVideo: video,
                      onBack: onBack,
                      onNewProject: video ? () => unawaited(createProjectFromHome(context)) : null,
                      onOpenProject: video ? (id) => context.push(editorLocation(ProjectId(id))) : null,
                      onSeeAllProjects: video ? () => openProjects(context) : null,
                    );
                  }),
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: moreLocation,
                  name: 'more',
                  builder: (context, state) => _TabRoot(
                    builder: (context, onBack) => DovoMoreScreen(
                      onBack: onBack,
                      onNavigate: (destination) => context.push(morePageLocation(destination)),
                      onOpenSettings: () => context.push(moreSettingsLocation()),
                      // No Help row (owner 2026-11-23): there is no help screen yet, and it only
                      // duplicated About, which holds Support › Contact support.
                      onOpenLicences: () => context.push(licencesLocation),
                      showSpeakerCare: _speakerCareShown(context),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        // The More tab's pages (Profile, Tools › …, About › …), pushed over the tab bar; the tab
        // itself is the shell's `/more`.
        for (final destination in MoreDestination.values)
          GoRoute(
            path: morePageLocation(destination),
            builder: (context, state) => _morePage(context, destination),
          ),
        GoRoute(
          path: licencesLocation,
          name: 'licences',
          builder: (context, state) {
            registerAppLicenses();
            return DovoLicencesScreen(onBack: () => _back(context));
          },
        ),
        GoRoute(
          path: settingsLocation,
          name: 'settings',
          builder: (context, state) => DovoSettingsScreen(
            onBack: () => _back(context),
            onNavigate: (destination) => context.push(morePageLocation(destination)),
            onOpenEditorSettings: editorReachable(context) ? () => context.push(editorSettingsLocation) : null,
            sections: appSettingsSections,
            fromMorePage: state.uri.queryParameters['from'] == 'more',
            initialSection: SettingsSectionSlot.values.asNameMap()[state.uri.queryParameters['section']],
            showSpeakerCare: _speakerCareShown(context),
          ),
          routes: [
            GoRoute(
              path: 'editor',
              name: 'editorSettings',
              redirect: _editorGate,
              builder: (context, state) => EditorSettingsScreen(onBack: () => _back(context)),
            ),
          ],
        ),
        GoRoute(
          path: projectsLocation,
          name: 'projects',
          redirect: _editorGate,
          builder: (context, state) => ProjectsScreen(
            onBack: () => _back(context),
            onOpenProject: (id, {initialPlayhead}) => context.push(editorLocation(id, initialPlayhead: initialPlayhead)),
            onManageStorage: () => context.push(morePageLocation(MoreDestination.storage)),
          ),
        ),
        GoRoute(
          path: '/editor/:projectId',
          name: 'editor',
          redirect: _editorGate,
          builder: (context, state) {
            final id = ProjectId(state.pathParameters['projectId']!);
            _recordRecent(context, RecentItemKind.project, id.value);
            return EditorScreen(
              key: ValueKey(id),
              projectId: id,
              initialPlayhead: _initialPlayheadOf(state),
              onClose: () => _back(context),
              // Phones go back to the Edit tab; tablets and desktops (no tab bar) to Projects.
              onOpenProjects: () => context.go(homeIsCompact(MediaQuery.sizeOf(context).width) ? editLocation : projectsLocation),
            );
          },
        ),
        GoRoute(
          path: '/player',
          name: 'player',
          // A short fade instead of the sliding push (owner 2026-11-25): the native video view is
          // composited by iOS and trails a sliding page by a frame, which read as a shake on open.
          pageBuilder: (context, state) => CustomTransitionPage<void>(
            key: state.pageKey,
            transitionDuration: const Duration(milliseconds: 220),
            reverseTransitionDuration: const Duration(milliseconds: 180),
            transitionsBuilder: (context, animation, secondaryAnimation, child) => FadeTransition(
              opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut, reverseCurve: Curves.easeIn),
              child: child,
            ),
            // The page's own context (inside the navigator): the Edit handoff shows its import sheet,
            // "Preparing editor" and failure dialogs on it. The builder's context sits above the
            // navigator, so those failed and the action did nothing for MKV and WebM files.
            child: Builder(
              builder: (pageContext) => DovoPlayerScreen(
                onBack: () => _back(context),
                // Hidden on desktop, with DOVO_EDITOR off and when the editor failed to wire (D-17).
                onEditVideo: editorReachable(context) ? (request) => unawaited(editFromPlayer(pageContext, request)) : null,
              ),
            ),
          ),
        ),
        GoRoute(
          path: '/folder',
          name: 'folder',
          redirect: (context, state) => (state.uri.queryParameters['path'] ?? '').isEmpty ? '/' : null,
          builder: (context, state) {
            final path = state.uri.queryParameters['path']!;
            return DovoFolderScreen(
              key: ValueKey(path),
              path: path,
              onBack: () => _back(context),
              onOpenFolder: (child) => context.push(folderLocation(child)),
              onJumpToFolder: (ancestor) => context.go(folderLocation(ancestor)),
              onOpenPlayer: () => context.push('/player'),
            );
          },
        ),
        GoRoute(
          path: '/video_playlist/:name',
          name: 'videoPlaylist',
          builder: (context, state) {
            final name = state.pathParameters['name']!;
            _recordRecent(context, RecentItemKind.videoPlaylist, name);
            return DovoVideoPlaylistScreen(
              key: ValueKey(name),
              name: name,
              onBack: () => _back(context),
              onOpenPlayer: () => context.push('/player'),
              onRenamed: (newName) => context.replace(videoPlaylistLocation(newName)),
            );
          },
        ),
      ],
    );

/// A tab root: no back button on phones (the tab bar switches tabs); where there is no tab bar
/// (a window widened past the phone layout) a back button returns to the Home.
class _TabRoot extends StatelessWidget {
  const _TabRoot({required this.builder});

  final Widget Function(BuildContext context, VoidCallback? onBack) builder;

  @override
  Widget build(BuildContext context) => builder(context, homeIsCompact(MediaQuery.sizeOf(context).width) ? null : () => context.go('/'));
}
