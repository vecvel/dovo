// EXTENDED: HOM-05 (Files & Media Home tab shell behind DOVO_FILES_HOME; ARCH v1.2 V2-101, V2-32)
// EXTENDED: UI pivot (DESIGN_SYSTEM §10: Cinema B Home structure)
// EXTENDED: Home four tabs (DESIGN_SYSTEM §10.2–10.4: Home · Videos · Photos · Documents; See all
// pushes the Projects, Playlists and Folders screens; the filter's "Show: All" lists every file)
//
// [DovoHomeScreen] builds the §10 Home. The top bar holds the logo tile, the "Dovo" large
// title and the round toolbar buttons (Import on phones; Video editor, Import and Settings on
// tablets and desktops); on phones the editor and settings move to the bottom tab bar (§10.5).
// The Home sections follow §10.3: Now Playing, Continue watching (16:9 media cards), Recent
// photos, Projects, Playlists, Folders and Documents. Empty sections are hidden; when everything
// is empty one empty state offers Open file / Open folder / Open link. Wide layouts split the
// sections into two columns, tablets in portrait put the grouped lists 2-up.
//
// With DOVO_FILES_HOME off the header scrolls with the sections and there are no tabs (pinned
// by test/home_screen_test.dart and the goldens of test/v12/home_shell/). With it on, the header,
// the search row and a tab strip (Home · Videos · Photos · Documents) sit in the top bar and a tab
// host shows one tab: `Home` holds Continue watching, Playlists, Recent photos, Recent projects,
// Documents and Folders; `Videos` holds every video; the other tabs
// come from [HomeTabSlots]. A section's "See all" pushes the Projects, Playlists or Folders screen
// ([HomeDestination]); the filter's "Show: All" swaps the tab for the view of every file.

import 'dart:math' as math;

import 'dart:io';

import 'package:dovo_library/dovo_library.dart' show incomingLocalPath;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import '../flags.dart';
import '../player/dovo_player_actions.dart';
import '../player/link_save.dart' show linkSaveControllerProvider, linkSaveMenuEntries;
import '../player/resume_frames.dart';
import '../shell/dovo_tab_shell.dart';
import 'add_to_playlist_sheet.dart';
import 'filters/sort_filter_sheet.dart';
import 'home/home_callbacks.dart';
import 'home/home_chrome.dart';
import 'home/home_content.dart';
import 'home/home_destination_screen.dart';
import 'home/home_grid.dart';
import 'home/home_media_card.dart';
import 'home/home_resume_frame.dart';
import 'thumbs/library_thumbnail.dart';
import 'thumbs/thumb_key.dart' show ThumbSourceKind;
import 'home/home_playlists.dart';
import 'home/home_projects.dart';
import 'home/home_tab_host.dart';
import 'home/leading_space_trim.dart';
import 'home/home_tab_strip.dart';
import 'home/home_tabs.dart';
import 'import/import_providers.dart';
import 'import/import_sheet.dart';
import 'library_actions.dart';
import 'library_controller.dart';
import 'library_format.dart';
import 'library_providers.dart';
import 'library_widgets.dart';
import 'media_picker.dart';
import 'open_link_dialog.dart';
import 'search/home_search_state.dart';
import 'tabs/videos_tab.dart';

export 'home/home_callbacks.dart' show HomeCallbacks, HomeCallbacksScope;
export 'home/home_chrome.dart'
    show HomeChromeLabels, HomePhoneTabBar, HomeTopBar, homeIsCompact;
export 'home/home_content.dart' show homeHasFilesContentProvider;
export 'home/home_destination_screen.dart' show HomeDestinationScreen, homeDestinationScreenKey;
export 'home/home_grid.dart' show HomeCardGrid, homeAdaptiveColumns, homeCardGridGap;
export 'home/home_playlists.dart' show HomePlaylistActions, HomePlaylistCard, HomePlaylistsRow, homePlaylistColumns;
export 'home/home_projects.dart'
    show
        HomeProject,
        HomeProjectCard,
        HomeProjectCardRow,
        HomeProjectGrid,
        HomeProjectsManageButton,
        HomeProjectsRow,
        HomeProjectsSection,
        HomeProjectsTab,
        homeOpenProjectsScreen,
        homeProjectCardGap,
        homeProjectCardWidth,
        homeProjectColumns,
        homeProjectsRowShown,
        homeProjectEditedLabel,
        homeProjectsOverviewLimit,
        homeProjectsClockProvider,
        homeProjectsProvider;
export 'home/home_media_card.dart' show HomeMediaCard, HomeMediaCardGrid, HomeMediaCardRow;
export 'home/home_tab_host.dart' show homeAllPageKey, homeTabPageKey;
export 'home/home_tab_strip.dart' show homeTabKey;
export 'home/home_tabs.dart'
    show
        HomeDestination,
        HomeDestinationRequestNotification,
        HomeSlotBuilder,
        HomeTab,
        HomeTabRequestNotification,
        HomeTabSlots,
        homeEditorPlatform,
        homeTabRequestProvider,
        homeProjectsShown,
        visibleHomeTabs;

/// The line under the Files Home's tab strip (owner 2026-11-23): the shared bar line
/// ([DovoColors.barSeparator], white at 14 %, edge to edge), shown once a page scrolls under the
/// strip, as on iOS; nothing at rest.
const Color homeTabStripSeparatorColor = DovoColors.barSeparator;

/// The width of [homeTabStripSeparatorColor]'s line: the theme's hairline width.
const double homeTabStripSeparatorWidth = DovoBorders.width;

/// The content width from which the Home splits into two columns (iPad landscape, desktop).
const double homeTwoColumnMinWidth = 1100;

/// The content width from which the Home's grouped lists sit 2-up (tablets in portrait).
const double homeTwoUpListsMinWidth = 600 - 2 * DovoSpacing.xl;


/// Start screen: now playing, continue watching, recent photos, playlists, folders and documents.
class DovoHomeScreen extends ConsumerStatefulWidget {
  const DovoHomeScreen({
    super.key,
    required this.onOpenPlayer,
    required this.onOpenFolder,
    required this.onOpenPlaylist,
    this.onOpenSettings,
    this.onOpenMore,
    this.onOpenEditor,
    this.callbacks = HomeCallbacks.none,
    this.tabSlots = HomeTabSlots.none,
    this.initialTab = HomeTab.home,
  });

  final VoidCallback onOpenPlayer;
  final ValueChanged<String> onOpenFolder;
  final ValueChanged<String> onOpenPlaylist;

  /// Shows a settings button at the end of the top bar when set (tablets and desktops; on phones
  /// the tab bar's More opens it when [onOpenMore] is null).
  final VoidCallback? onOpenSettings;

  /// Opens the More page from the phone tab bar's More; null falls back to [onOpenSettings].
  final VoidCallback? onOpenMore;

  /// Shows the video editor button left of Import when set (the tab bar's Editor on phones); null
  /// hides it (the app passes null where the editor is unavailable). This package never imports
  /// the editor: the router supplies the navigation.
  final VoidCallback? onOpenEditor;

  /// The optional 1.2.0 entry points (editor, projects, AI).
  final HomeCallbacks callbacks;

  /// The bodies of the 1.2.0 tabs and Overview slots; used only with DOVO_FILES_HOME on.
  final HomeTabSlots tabSlots;

  /// The tab shown first with DOVO_FILES_HOME on (falls back to `Home` when hidden).
  final HomeTab initialTab;

  @override
  ConsumerState<DovoHomeScreen> createState() => _DovoHomeScreenState();
}

class _DovoHomeScreenState extends ConsumerState<DovoHomeScreen> {
  static const _recentPreviewCount = 6;

  bool _showAllRecent = false;
  bool _busy = false;

  /// The selected tab with DOVO_FILES_HOME on.
  late HomeTab _tab = widget.initialTab;

  /// The search is open with the Files Home's search slot: every file (the All page) is shown in
  /// place of [_tab] while its query is empty (owner request 2026-11-22: "Show: All" moved into
  /// the search).
  bool get _showAll => widget.tabSlots.search != null && ref.read(homeSearchOpenProvider);

  /// The tab shell's reselect events (null outside a [DovoPhoneTabShell]).
  ValueListenable<({DovoRootTab tab, int count})?>? _reselected;

  @override
  void initState() {
    super.initState();
    // A screen outside the Home (Storage's Manage) asked for a tab before going back to the Home.
    ref.listenManual<HomeTab?>(homeTabRequestProvider, (_, tab) => _onTabRequest(tab), fireImmediately: true);
  }

  void _onTabRequest(HomeTab? tab) {
    if (tab == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(homeTabRequestProvider.notifier).state = null;
      if (FeatureFlags.filesHomeEnabled && _visibleTabs().contains(tab)) _selectTab(tab);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reselected = DovoTabShellScope.maybeOf(context)?.reselected;
    if (reselected == _reselected) return;
    _reselected?.removeListener(_onReselected);
    _reselected = reselected?..addListener(_onReselected);
  }

  /// Tapping Library again in the tab shell goes back to the `Home` tab, as the Home's own bar did.
  void _onReselected() {
    if (_reselected?.value?.tab == DovoRootTab.library && mounted) _selectTab(HomeTab.home);
  }

  @override
  void dispose() {
    _reselected?.removeListener(_onReselected);
    super.dispose();
  }

  /// The laid-out height of the selection bar slot (0 while it shows nothing). The tab host gets it
  /// as bottom MediaQuery padding so the last row of every page scrolls out from under the bar.
  double _selectionBarHeight = 0;

  void _onSelectionBarSize(Size size) {
    if (!mounted || size.height == _selectionBarHeight) return;
    setState(() => _selectionBarHeight = size.height);
  }

  LibraryController get _library => ref.read(libraryControllerProvider.notifier);

  void _play(List<MediaRef> items, {int startIndex = 0, bool shuffle = false}) {
    if (items.isEmpty) return;
    dovoPlayItems(ref, items, startIndex: startIndex, shuffle: shuffle);
    widget.onOpenPlayer();
  }

  /// Runs a picker flow once at a time and turns failures into an error toast.
  Future<void> _guarded(Future<void> Function() action) async {
    if (_busy) return;
    _busy = true;
    try {
      await action();
    } catch (e) {
      if (mounted) showDovoError(context, e);
    } finally {
      _busy = false;
    }
  }

  Future<void> _openFile() => _guarded(() async {
        final refs = await pickVideoRefs();
        if (refs.isNotEmpty && mounted) _play(refs);
      });

  Future<void> _openFolder() => _guarded(() async {
        if (canPickFolders) {
          final path = await pickFolderPath();
          if (path == null || !mounted) return;
          final folder = await _library.addFolder(path);
          if (mounted) widget.onOpenFolder(folder.path);
          return;
        }
        final device =
            ref.read(libraryControllerProvider).deviceFolder ?? await ref.read(libraryRepositoryProvider).getDeviceFolder();
        if (device != null && mounted) widget.onOpenFolder(device.path);
      });

  Future<void> _addFolder() => _guarded(() async {
        final path = await pickFolderPath();
        if (path == null || !mounted) return;
        final folder = await _library.addFolder(path);
        if (mounted) showDovoSuccess(context, 'Added "${folder.label}" to your library');
      });

  Future<void> _openLink() async {
    final media = await showDovoOpenLinkDialog(context);
    if (media != null && mounted) _play([media]);
  }

  void _playRecent(LibraryRecentItem item) {
    if (!item.exists) {
      DovoToast.show(
        context,
        "This file isn't available anymore. It may have been moved or deleted.",
        kind: DovoToastKind.error,
        icon: DovoIcons.error,
      );
      return;
    }
    _play([item.media]);
  }

  Future<void> _clearHistory() async {
    final confirmed = await showDovoConfirm(
      context,
      title: 'Clear Continue watching',
      message: 'Your watch history and resume points will be cleared. Your files stay on disk.',
      confirmLabel: 'Clear',
      destructive: true,
      icon: DovoIcons.history,
    );
    if (!confirmed) return;
    await _library.clearHistory();
    if (mounted) setState(() => _showAllRecent = false);
  }

  /// New, Play, Shuffle, Rename and Delete of a playlist (shared with the Videos tab's row and the
  /// Playlists screen).
  HomePlaylistActions get _playlists => HomePlaylistActions(
        context,
        ref,
        onOpenPlayer: widget.onOpenPlayer,
        onOpenPlaylist: widget.onOpenPlaylist,
      );

  Future<void> _newPlaylist() => _playlists.create();

  Future<void> _playFolder(LibraryFolder folder) async {
    final listing = await LibraryRepository.browseDirectory(folder.path);
    if (!mounted) return;
    if (listing.hasError) {
      DovoToast.show(context, listing.error!, kind: DovoToastKind.error, icon: DovoIcons.error);
    } else if (listing.media.isEmpty) {
      DovoToast.show(
        context,
        'No videos directly in "${folder.label}". Open it to browse its folders.',
        icon: DovoIcons.info,
      );
    } else {
      _play(listing.media);
    }
  }

  Future<void> _removeFolder(LibraryFolder folder) async {
    final confirmed = await showDovoConfirm(
      context,
      title: 'Remove from library',
      message: '"${folder.label}" will be removed from Dovo. Your files stay on disk.',
      confirmLabel: 'Remove',
      destructive: true,
      icon: DovoIcons.removeCircle,
    );
    if (confirmed) await _library.removeFolder(folder.path);
  }

  // ---- Chrome (§10.1, §10.5) ----

  /// The quick actions: the empty state's buttons and the Import menu's first rows.
  List<_QuickAction> get _quickActions => [
        _QuickAction('Open file', _openFile, icon: DovoIcons.file),
        _QuickAction('Open folder', _openFolder, icon: DovoIcons.folderOpen),
        _QuickAction('Open link', _openLink, icon: DovoIcons.link),
      ];

  /// The Import (+) menu: import into the library (Files Home), the quick actions, then New
  /// playlist and Add folder, so every 1.1 entry point stays one menu away when its section is
  /// hidden.
  List<DovoMenuEntry> _importEntries({required bool canImport}) => [
        if (canImport) ...[
          DovoMenuItem(
            label: HomeChromeLabels.importToLibrary,
            icon: DovoIcons.import,
            onTap: () => showImportSheet(context),
          ),
          const DovoMenuDivider(),
        ],
        for (final action in _quickActions)
          DovoMenuItem(label: action.label, icon: action.icon, onTap: action.onTap),
        const DovoMenuDivider(),
        DovoMenuItem(label: 'New playlist', icon: DovoIcons.playlistAdd, onTap: _newPlaylist),
        if (canPickFolders) DovoMenuItem(label: 'Add folder', icon: DovoIcons.folderAdd, onTap: _addFolder),
      ];

  /// The top bar's round buttons: Import only on phones; Video editor, Import and Settings on
  /// tablets and desktops.
  List<Widget> _topBarActions({required bool compact, required bool canImport}) => [
        if (!compact && widget.onOpenEditor != null)
          DovoIconButton.toolbar(
            icon: DovoIcons.editor,
            tooltip: HomeChromeLabels.editor,
            semanticLabel: HomeChromeLabels.editorSemantics,
            onPressed: widget.onOpenEditor,
          ),
        HomeImportButton(entries: _importEntries(canImport: canImport)),
        if (!compact && widget.onOpenSettings != null)
          DovoIconButton.toolbar(
            icon: DovoIcons.settings,
            tooltip: HomeChromeLabels.settings,
            semanticLabel: HomeChromeLabels.settings,
            onPressed: widget.onOpenSettings,
          ),
      ];

  Widget _topBar(BuildContext context, {required bool compact}) => HomeTopBar(
        key: const ValueKey('home-top-bar'),
        compact: compact,
        actions: _topBarActions(compact: compact, canImport: ref.watch(importServiceProvider) != null),
      );

  /// The phone tab bar (compact widths only): Library · Edit · AI Studio · More, or null when it
  /// would hold Library alone. Library and Edit use the kit's tab glyphs.
  ///
  /// Under a [DovoPhoneTabShell] (the app's tab roots) the shell draws the bar instead.
  Widget? _phoneTabBar(BuildContext context, {required bool compact}) {
    if (!compact || DovoTabShellScope.hostsTabBar(context)) return null;
    final aiStudio = widget.callbacks.onOpenAiStudio;
    final items = [
      HomeTabBarItem(
        key: const ValueKey('home-tabbar-library'),
        label: 'Library',
        glyph: DovoTabGlyphKind.library,
        selected: true,
        onTap: () => _selectTab(HomeTab.home),
      ),
      if (widget.onOpenEditor case final openEditor?)
        HomeTabBarItem(
          key: const ValueKey('home-tabbar-editor'),
          label: HomeChromeLabels.editTab,
          glyph: DovoTabGlyphKind.edit,
          tooltip: HomeChromeLabels.editor,
          onTap: openEditor,
        ),
      if (FeatureFlags.aiStudioEnabled && aiStudio != null)
        HomeTabBarItem(
          key: const ValueKey('home-tabbar-ai-studio'),
          label: 'AI Studio',
          icon: DovoIcons.ai,
          onTap: aiStudio,
        ),
      if (widget.onOpenMore case final openMore?)
        HomeTabBarItem(
          key: const ValueKey('home-tabbar-more'),
          label: 'More',
          icon: DovoIcons.more,
          onTap: openMore,
        )
      else if (widget.onOpenSettings case final openSettings?)
        HomeTabBarItem(
          key: const ValueKey('home-tabbar-more'),
          label: 'More',
          icon: DovoIcons.more,
          tooltip: HomeChromeLabels.settings,
          semanticLabel: 'More: ${HomeChromeLabels.settings}',
          onTap: openSettings,
        ),
    ];
    if (items.length < 2) return null;
    return HomePhoneTabBar(key: const ValueKey('home-phone-tab-bar'), items: items);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(libraryControllerProvider);
    final compact = homeIsCompact(MediaQuery.sizeOf(context).width);
    if (FeatureFlags.filesHomeEnabled) return _buildFilesHome(context, compact: compact);
    return DovoRefreshOnReturn(
      onReturn: () => _library.refresh(),
      child: Scaffold(
        backgroundColor: DovoColors.background,
        bottomNavigationBar: _phoneTabBar(context, compact: compact),
        body: DovoLibraryFrame(
          body: LayoutBuilder(
            builder: (context, constraints) {
              final insets = dovoLibraryInsets(constraints.maxWidth);
              // The header draws its own hairline once content scrolls under it, so the frame's
              // scrolled edge (meant for a header outside the scroll view) stays off.
              return NotificationListener<ScrollNotification>(
                onNotification: (_) => true,
                child: CustomScrollView(
                  slivers: [
                    SliverPersistentHeader(
                      pinned: true,
                      delegate: _HomeHeaderDelegate(
                        insets: insets,
                        rowHeight: homeTopBarRowHeight(context),
                        bar: _topBar(context, compact: compact),
                      ),
                    ),
                    SliverPadding(
                      padding: insets.copyWith(
                        top: 0,
                        bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
                      ),
                      sliver: SliverList.list(
                        children: _overviewSections(state, width: constraints.maxWidth - insets.horizontal),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// The Home sections below the top bar (§10.3). With [slots] (DOVO_FILES_HOME on) the Files
  /// Home rows join them; the 1.1 sections are the same widgets either way.
  ///
  /// With [nowPlaying] given (the Files Home's `Home` tab, whether the Now Playing card shows), the
  /// top spacing of the first content is trimmed ([LeadingSpaceTrim]): the page's
  /// [homeTabTopInset] alone places it.
  List<Widget> _overviewSections(
    LibraryState state, {
    required double width,
    HomeTabSlots? slots,
    bool filesContent = false,
    bool? nowPlaying,
  }) {
    final leading = nowPlaying != null;
    final errorLeads = leading && !nowPlaying;
    const card = DovoSpacing.lg;
    Widget trimmed(bool trim, double amount, Widget child) => trim ? LeadingSpaceTrim(amount: amount, child: child) : child;
    return [
      trimmed(nowPlaying ?? false, card, _NowPlayingCard(onOpen: widget.onOpenPlayer)),
      if (state.error != null)
        trimmed(errorLeads, card, Padding(
          padding: const EdgeInsets.only(top: card),
          child: DovoInlineEmpty(
            icon: DovoIcons.error,
            iconColor: DovoColors.error,
            title: state.error!,
            message: 'Your files are safe. Try loading the library again.',
            action: DovoButton.secondary(
              label: 'Try again',
              icon: DovoIcons.refresh,
              size: DovoButtonSize.sm,
              onPressed: () => _library.refresh(),
            ),
          ),
        )),
      if (state.hasLoaded)
        _overviewLayout(
          state,
          width: width,
          slots: slots,
          filesContent: filesContent,
          leading: errorLeads && state.error == null,
        ),
    ];
  }

  /// Lays the sections out for [width]: one column on phones, the grouped lists 2-up on tablets
  /// in portrait, and two columns (media ≈ 60 %, lists ≈ 40 %) from [homeTwoColumnMinWidth].
  ///
  /// With [slots] (the Files Home's `Home` tab) the sections are Continue watching, Recents,
  /// Playlists, Recent photos, Favourites, Recent projects, Documents and Folders (with "See all" opening the Folders and
  /// Playlists screens). Without (flag off) they are the
  /// 1.1 sections: Continue watching, Playlists and Folders.
  ///
  /// The one empty state shows only when every content type is empty: the 1.1 history, playlists
  /// and folders and, with the Files Home ([filesContent], see [homeHasFilesContentProvider]),
  /// its videos, photos, documents, Dovo folders and projects.
  ///
  /// With [leading] the layout is the page's first content: the top spacing of its first shown
  /// section is trimmed ([LeadingSpaceTrim]), so the page's [homeTabTopInset] places it.
  Widget _overviewLayout(
    LibraryState state, {
    required double width,
    HomeTabSlots? slots,
    bool filesContent = false,
    bool leading = false,
  }) {
    final empty = state.recent.isEmpty && state.playlists.isEmpty && state.roots.isEmpty && !filesContent;
    final media = <Widget>[
      if (empty) _HomeEmptyState(actions: _quickActions),
      if (_recentSection(state.recent) case final recent?) recent,
      // Recents right under Continue watching (owner 2026-11-23).
      if (slots?.recents case final recents?)
        KeyedSubtree(key: const ValueKey('home-slot-recents'), child: Builder(builder: recents)),
      // The Files Home's Playlists row (owner 2026-11-22: the Videos tab shows just the videos,
      // so the playlists sit here, after Continue watching; See all opens the Playlists screen).
      if (slots != null && state.playlists.isNotEmpty)
        HomePlaylistsRow(onOpenPlayer: widget.onOpenPlayer, onOpenPlaylist: widget.onOpenPlaylist),
      if (slots?.recentPhotos case final tray?)
        KeyedSubtree(key: const ValueKey('home-slot-recent-photos'), child: Builder(builder: tray)),
      if (slots?.favourites case final favourites?)
        KeyedSubtree(key: const ValueKey('home-slot-favourites'), child: Builder(builder: favourites)),
      if (slots?.projectsOverview case final projects?)
        KeyedSubtree(key: const ValueKey('home-slot-projects'), child: Builder(builder: projects)),
    ];
    final lists = <Widget>[
      if (slots == null) ...[
        if (_playlistSection(state.playlists, hideEmpty: true) case final playlists?) playlists,
        if (_folderSection(state.roots, hideEmpty: true) case final folders?) folders,
      ] else ...[
        if (slots.showDocuments)
          if (slots.documentsOverview case final documents?)
            KeyedSubtree(key: const ValueKey('home-slot-documents'), child: Builder(builder: documents)),
        if (_folderSection(state.roots, hideEmpty: true, seeAll: true) case final folders?) folders,
      ],
    ];
    final layout = _overviewColumns(media, lists, width: width);
    // Every section opens with the app's section rhythm above its header (DovoSpacing.section).
    return leading ? LeadingSpaceTrim.toFirstText(fallback: DovoSpacing.section, child: layout) : layout;
  }

  /// [media] and [lists] in one column, the lists 2-up, or two columns (see [_overviewLayout]).
  Widget _overviewColumns(List<Widget> media, List<Widget> lists, {required double width}) {
    Widget column(List<Widget> children) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        );
    if (width >= homeTwoColumnMinWidth && media.isNotEmpty && lists.isNotEmpty) {
      return Row(
        key: const ValueKey('home-two-columns'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 3, child: column(media)),
          const SizedBox(width: DovoSpacing.xl),
          Expanded(flex: 2, child: column(lists)),
        ],
      );
    }
    if (width >= homeTwoUpListsMinWidth && lists.length > 1) {
      return column([
        ...media,
        for (var i = 0; i < lists.length; i += 2)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: lists[i]),
              const SizedBox(width: DovoSpacing.lg),
              Expanded(child: i + 1 < lists.length ? lists[i + 1] : const SizedBox.shrink()),
            ],
          ),
      ]);
    }
    return column([...media, ...lists]);
  }

  // ---- DOVO_FILES_HOME on (HOM-05) ----

  List<HomeTab> _visibleTabs() => visibleHomeTabs(showDocuments: widget.tabSlots.showDocuments);

  /// Shows [tab]; picking a tab closes an open search.
  void _selectTab(HomeTab tab) {
    if (_showAll) {
      ref.read(homeSearchOpenProvider.notifier).state = false;
    } else if (tab == _tab) {
      return;
    }
    setState(() => _tab = tab);
  }

  /// Whether the Projects screen exists: the app opens projects (or gave a projects body) and the
  /// platform runs the editor.
  bool get _projectsShown => homeProjectsShown(
        platform: Theme.of(context).platform,
        projectsAvailable: widget.callbacks.onOpenProjects != null ||
            widget.callbacks.onOpenProject != null ||
            widget.tabSlots.projects != null,
      );

  /// Pushes the full screen [destination] (a section's "See all").
  void _openDestination(HomeDestination destination) {
    if (destination == HomeDestination.projects && !_projectsShown) return;
    Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: 'home-${destination.name}'),
        builder: (context) => HomeCallbacksScope(
          callbacks: widget.callbacks,
          child: HomeDestinationScreen(
            key: homeDestinationScreenKey(destination),
            destination: destination,
            actions: _destinationActions(destination),
            selectionBar: widget.tabSlots.selectionBar,
            body: Builder(builder: (context) => _destinationBody(context, destination)),
          ),
        ),
      ),
    );
  }

  /// The top bar actions of the screen [destination]: New (Playlists, once there is one) and
  /// Manage (Projects).
  List<Widget> _destinationActions(HomeDestination destination) => switch (destination) {
        HomeDestination.playlists => [
            Consumer(
              builder: (context, ref, _) {
                final none = ref.watch(libraryControllerProvider.select((s) => s.playlists.isEmpty));
                if (none) return const SizedBox.shrink();
                return DovoButton.text(
                  key: const ValueKey('home-playlists-new'),
                  label: 'New',
                  size: DovoButtonSize.sm,
                  onPressed: _newPlaylist,
                );
              },
            ),
          ],
        HomeDestination.projects => const [HomeProjectsManageButton()],
        HomeDestination.folders => const [],
      };

  /// The body of the screen [destination]: the supplied body, else the shell's own (the
  /// Playlists cards, the 1.1 Folders section, the project grid or the Open projects pane).
  Widget _destinationBody(BuildContext context, HomeDestination destination) {
    if (widget.tabSlots.screenOf(destination) case final body?) return body(context);
    if (destination == HomeDestination.projects) {
      if (widget.callbacks.onOpenProject == null && widget.callbacks.onOpenProjects != null) {
        return LayoutBuilder(
          builder: (context, constraints) => HomeProjectsPane(
            onOpenProjects: widget.callbacks.onOpenProjects!,
            padding: dovoLibraryInsets(constraints.maxWidth).copyWith(
              top: homeTabTopInset,
              bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
            ),
          ),
        );
      }
      return const HomeProjectsTab(showHeader: false);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final padding = insets.copyWith(
          top: homeTabTopInset,
          bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
        );
        // The screen reads the latest library state itself (it lives on its own route).
        return Consumer(
          builder: (context, ref, _) {
            final state = ref.watch(libraryControllerProvider);
            final sections = !state.hasLoaded
                ? const <Widget>[]
                : switch (destination) {
                    HomeDestination.playlists => [_playlistScreenSection(state.playlists)],
                    _ => [LeadingSpaceTrim.toFirstText(fallback: DovoSpacing.section, child: _folderSection(state.roots)!)],
                  };
            return CustomScrollView(
              key: PageStorageKey('home-screen-scroll-${destination.name}'),
              slivers: [
                // The frame's header overlays the page's top.
                const DovoFrameTopInsetSliver(),
                SliverPadding(padding: padding, sliver: SliverList.list(children: sections)),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildFilesHome(BuildContext context, {required bool compact}) {
    final tabs = _visibleTabs();
    final selected = tabs.contains(_tab) ? _tab : HomeTab.home;
    final selectionBar = widget.tabSlots.selectionBar;
    final search = widget.tabSlots.search;
    final showAll = search != null && ref.watch(homeSearchOpenProvider);
    final sortable = !showAll && homeTabSortable(selected);
    return HomeCallbacksScope(
      callbacks: widget.callbacks,
      // A page, slot or the search row asks for a tab (See all of the Recent photos tray) or a
      // screen (See all of Folders, a folder hit in search). Tabs are selected here and the
      // request keeps bubbling to any app shell above (false); screens are pushed here (true).
      child: NotificationListener<HomeDestinationRequestNotification>(
        onNotification: (request) {
          _openDestination(request.destination);
          return true;
        },
        child: NotificationListener<HomeTabRequestNotification>(
          onNotification: (request) {
            if (_visibleTabs().contains(request.tab)) _selectTab(request.tab);
            return false;
          },
          child: DovoRefreshOnReturn(
            onReturn: () => _library.refresh(),
            child: Scaffold(
              backgroundColor: DovoColors.background,
              bottomNavigationBar: _phoneTabBar(context, compact: compact),
              body: DovoLibraryFrame(
                // The theme's divider under the tab strip, only once a tab's page scrolls under it
                // (owner 2026-11-23; the pages sit in a horizontal pager, so one level deeper).
                separatorAtRest: false,
                scrolledSeparatorColor: homeTabStripSeparatorColor,
                separatorWidth: homeTabStripSeparatorWidth,
                scrollDepth: 2,
                // Each tab page (and the search's every-file view) keeps its own scroll position.
                contentKey: (selected, showAll),
                topBar: LayoutBuilder(
                  builder: (context, constraints) {
                    final insets = dovoLibraryInsets(constraints.maxWidth);
                    return Column(
                      key: const ValueKey('home-files-top-bar'),
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: insets.copyWith(top: DovoSpacing.md),
                          child: _topBar(context, compact: compact),
                        ),
                        if (search != null)
                          Padding(
                            padding: insets.copyWith(top: DovoSpacing.md),
                            child: HomeSearchRow(
                              search: KeyedSubtree(key: const ValueKey('home-slot-search'), child: Builder(builder: search)),
                              // Sort and filter for the current tab; the Home tab has nothing to
                              // sort. An open search shows its own Close and Sort and filter in
                              // the field's row (LibrarySearchField), so its hits span the row.
                              actions: [
                                if (sortable) HomeSortFilterButton(key: ValueKey('home-filter-${selected.name}'), tab: selected),
                              ],
                            ),
                          ),
                        const SizedBox(height: DovoSpacing.xs),
                        HomeTabStrip(
                          key: const ValueKey('home-tab-strip'),
                          tabs: tabs,
                          selected: showAll ? null : selected,
                          onSelected: _selectTab,
                          padding: insets,
                        ),
                        // The one "Filtered: …" capsule of the current tab, part of the header
                        // so the pages scroll under it like under the strip.
                        _FilterCapsuleSlot(tab: sortable ? selected : null),
                      ],
                    );
                  },
                ),
                body: Stack(
                  children: [
                    Positioned.fill(
                      child: Builder(
                        builder: (context) {
                          final host = HomeTabHost(
                            tabs: tabs,
                            selected: selected,
                            showAll: showAll,
                            pageBuilder: _tabPage,
                            allPageBuilder: _allPageBody,
                          );
                          final barHeight = selectionBar == null ? 0.0 : _selectionBarHeight;
                          // Always wrapped (same tree shape) so the tab pages keep their state when
                          // the bar appears. The bar already includes the bottom safe area, so it
                          // replaces that inset rather than adding to it.
                          final media = MediaQuery.of(context);
                          final bottom = barHeight > media.padding.bottom ? barHeight : media.padding.bottom;
                          return MediaQuery(
                            data: media.copyWith(padding: media.padding.copyWith(bottom: bottom)),
                            child: host,
                          );
                        },
                      ),
                    ),
                    if (selectionBar != null)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: _SizeReporter(
                          onSize: _onSelectionBarSize,
                          child: KeyedSubtree(key: const ValueKey('home-slot-selection-bar'), child: Builder(builder: selectionBar)),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The filter's "Show: All" page: every file (the supplied All grid), else the empty pane.
  Widget _allPageBody(BuildContext context) {
    if (widget.tabSlots.all case final all?) return all(context);
    return LayoutBuilder(
      builder: (context, constraints) => HomeEmptyTabPane(
        tab: null,
        padding: dovoLibraryInsets(constraints.maxWidth).copyWith(
          top: homeTabTopInset,
          bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
        ),
      ),
    );
  }

  /// The page of [tab]: the shell's own page for Home, the supplied body for the others, the
  /// shell's Videos page when no Videos body was supplied, and the empty pane otherwise.
  Widget _tabPage(BuildContext context, HomeTab tab) {
    final body = widget.tabSlots.bodyOf(tab);
    if (body != null) return body(context);
    if (tab == HomeTab.videos) return const VideosTab();
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = dovoLibraryInsets(constraints.maxWidth);
        final padding = insets.copyWith(
          top: homeTabTopInset,
          bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
        );
        if (tab != HomeTab.home) return HomeEmptyTabPane(tab: tab, padding: padding);
        final width = constraints.maxWidth - insets.horizontal;
        // Each page reads the latest library state itself: pages built once stay alive.
        return Consumer(
          builder: (context, ref, _) {
            final state = ref.watch(libraryControllerProvider);
            final sections = _overviewSections(
              state,
              width: width,
              slots: widget.tabSlots,
              filesContent: ref.watch(homeHasFilesContentProvider),
              nowPlaying: ref.watch(queueControllerProvider.select((q) => q.currentItem != null)),
            );
            return CustomScrollView(
              key: PageStorageKey('home-tab-scroll-${tab.name}'),
              slivers: [
                // The frame's header overlays the page's top.
                const DovoFrameTopInsetSliver(),
                SliverPadding(padding: padding, sliver: SliverList.list(children: sections)),
              ],
            );
          },
        );
      },
    );
  }

  // ---- Sections (§10.3) ----

  Widget _section(List<Widget> children, {Key? key}) => Column(
        key: key,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );

  /// Continue watching: a horizontal row of media cards (all of them in a grid once expanded),
  /// or null when there is no history.
  Widget? _recentSection(List<LibraryRecentItem> recent) {
    if (recent.isEmpty) return null;
    final visible = _showAllRecent ? recent : recent.take(_recentPreviewCount);
    final frames = ref.watch(resumeFrameStoreProvider);
    Widget cardsView() {
      final cards = [for (final item in visible) _recentCard(item, frames)];
      return _showAllRecent ? HomeMediaCardGrid(children: cards) : HomeMediaCardRow(children: cards);
    }

    return _section(key: const ValueKey('home-continue-watching'), [
      DovoLibrarySectionHeader(
        'Continue watching',
        prominent: true,
        action: DovoButton.text(label: 'Clear', size: DovoButtonSize.sm, onPressed: _clearHistory),
      ),
      // LNK-01: a new or removed resume frame redraws the cards.
      if (frames == null)
        cardsView()
      else
        ValueListenableBuilder<int>(valueListenable: frames.changes, builder: (context, revision, child) => cardsView()),
      if (recent.length > _recentPreviewCount)
        Padding(
          padding: const EdgeInsets.only(top: DovoSpacing.xs),
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: DovoButton.text(
              label: _showAllRecent ? 'Show less' : 'Show all ${recent.length}',
              size: DovoButtonSize.sm,
              onPressed: () => setState(() => _showAllRecent = !_showAllRecent),
            ),
          ),
        ),
    ]);
  }

  /// A Continue watching card's picture (LNK-01): the resume frame saved when playback stopped,
  /// links included; else the library thumbnail ([_libraryThumbnail], local files only); else null
  /// (the placeholder with the type glyph).
  Widget? _recentThumbnail(LibraryRecentItem item, ResumeFrameStore? frames) {
    return homeRecentPicture(
      frame: frames?.lookup(item.media.pathOrUri),
      library: _libraryThumbnail(item),
      icon: mediaIcon(item.media),
    );
  }

  /// The video's own frame for a Continue watching card (owner 2026-11-23), like the Videos tab: the
  /// thumbnail service reads local files (MKV included, through libmpv). Streams, missing files and
  /// the 1.1 Home keep the plain placeholder.
  Widget? _libraryThumbnail(LibraryRecentItem item) {
    final media = item.media;
    if (!FeatureFlags.filesHomeEnabled || media.isRemote || !item.exists) return null;
    final path = incomingLocalPath(media.pathOrUri);
    if (path == null) return null;
    DateTime modified;
    try {
      modified = File(path).lastModifiedSync();
    } on Object {
      return null;
    }
    return LibraryThumbnail(
      itemId: 'recent:$path',
      source: path,
      modifiedAt: modified,
      kind: ThumbSourceKind.media,
      placeholder: HomeMediaPlaceholder(icon: mediaIcon(media)),
    );
  }

  Widget _recentCard(LibraryRecentItem item, ResumeFrameStore? frames) {
    final media = item.media;
    final thumbnail = _recentThumbnail(item, frames);
    final resumeLength = item.resume?.duration ?? Duration.zero;
    final length = resumeLength > Duration.zero ? resumeLength : media.duration;
    return HomeMediaCard(
      icon: mediaIcon(media),
      thumbnail: thumbnail,
      // With a thumbnail, no play triangle on top, like the Videos tab (it would also sit on the
      // placeholder icon until the frame is ready).
      showPlay: thumbnail == null,
      title: media.title,
      badge: episodeLabel(media),
      subtitle: mediaSubtitle(media, item.resume, exists: item.exists, fallback: parentFolderName(media.pathOrUri)),
      duration: length > Duration.zero ? formatClock(length) : null,
      progress: item.exists ? item.progress : null,
      dimmed: !item.exists,
      onTap: () => _playRecent(item),
      // LNK-02: only a link's own ⋯ button follows its save (offered, running, done); a progress
      // event never rebuilds the Home.
      trailing: media.isRemote
          ? Consumer(builder: (context, ref, _) {
              ref.watch(linkSaveControllerProvider.select((saves) => saves[media.pathOrUri]));
              return _recentMenu(item, linkSaveMenuEntries(context, ref, media));
            })
          : _recentMenu(item, const []),
    );
  }

  /// A Continue watching card's ⋯ button; [linkEntries] are the link-save rows (LNK-02).
  Widget _recentMenu(LibraryRecentItem item, List<DovoMenuEntry> linkEntries) {
    final media = item.media;
    return DovoMenuIconTrigger(
      icon: DovoIcons.more,
      tooltip: 'More',
      size: 32,
      iconSize: 18,
      entries: [
        DovoMenuItem(
          label: 'Play',
          icon: DovoIcons.play,
          enabled: item.exists,
          onTap: () => _playRecent(item),
        ),
        DovoMenuItem(
          label: 'Add to playlist…',
          icon: DovoIcons.playlistAdd,
          onTap: () => showDovoAddToPlaylistSheet(context, [media]),
        ),
        // LNK-02: a direct video link: "Save to Dovo", or "Saving… N %" and "Cancel saving".
        ...linkEntries,
        const DovoMenuDivider(),
        DovoMenuItem(
          label: 'Remove from history',
          icon: DovoIcons.removeCircle,
          destructive: true,
          onTap: () => _library.removeFromHistory(media),
        ),
      ],
    );
  }

  /// Playlists as a grouped list with New in the header (the 1.1 Home, flag off). Empty: hidden
  /// with [hideEmpty], else an empty state with New playlist.
  Widget? _playlistSection(List<PlaylistSummary> playlists, {bool hideEmpty = false}) {
    if (playlists.isEmpty && hideEmpty) return null;
    return _section(key: const ValueKey('home-playlists'), [
      DovoLibrarySectionHeader(
        'Playlists',
        prominent: true,
        action: playlists.isEmpty
            ? null
            : DovoButton.text(label: 'New', size: DovoButtonSize.sm, onPressed: _newPlaylist),
      ),
      if (playlists.isEmpty)
        _playlistsEmpty()
      else
        DovoLibraryCardGrid(
          children: [
            for (final playlist in playlists)
              DovoLibraryRow(
                leading: const DovoIconTile(DovoIcons.playlist),
                title: playlist.name,
                subtitle: HomePlaylistActions.subtitle(playlist),
                onTap: () => widget.onOpenPlaylist(playlist.name),
                trailing: _playlists.menu(playlist),
              ),
          ],
        ),
    ]);
  }

  /// The empty state of the Playlists section and screen: New playlist.
  Widget _playlistsEmpty() => DovoInlineEmpty(
        icon: DovoIcons.playlist,
        title: 'No playlists yet',
        message: 'Collect videos and links to play them in order.',
        action: DovoButton.secondary(
          label: 'New playlist',
          icon: DovoIcons.add,
          size: DovoButtonSize.sm,
          onPressed: _newPlaylist,
        ),
      );

  /// The Playlists screen's body (§10.4): playlist cards (a 2×2 mosaic, the name and the count)
  /// in the adaptive grid; the empty state when there are none. New sits in the screen's top bar.
  Widget _playlistScreenSection(List<PlaylistSummary> playlists) {
    if (playlists.isEmpty) return _section(key: const ValueKey('home-playlists'), [_playlistsEmpty()]);
    final actions = _playlists;
    return _section(key: const ValueKey('home-playlists'), [
      HomeCardGrid(
        key: const ValueKey('home-playlists-grid'),
        columnsFor: homePlaylistColumns,
        children: [for (final playlist in playlists) actions.card(playlist)],
      ),
    ]);
  }

  /// Folders as a grouped list with Add in the header (with [seeAll], the Files Home's `Home`
  /// tab: "See all", which opens the Folders screen; Add folder stays in the Import menu). Empty:
  /// hidden on Home ([hideEmpty]), an empty state with Add folder on the Folders screen.
  Widget? _folderSection(List<LibraryFolder> roots, {bool hideEmpty = false, bool seeAll = false}) {
    if (roots.isEmpty && hideEmpty) return null;
    return _section(key: const ValueKey('home-folders'), [
      DovoLibrarySectionHeader(
        'Folders',
        prominent: true,
        action: seeAll
            ? DovoButton.text(
                key: const ValueKey('home-folders-see-all'),
                label: 'See all',
                size: DovoButtonSize.sm,
                onPressed: () => _openDestination(HomeDestination.folders),
              )
            : canPickFolders && roots.isNotEmpty
                ? DovoButton.text(label: 'Add', size: DovoButtonSize.sm, onPressed: _addFolder)
                : null,
      ),
      if (roots.isEmpty)
        DovoInlineEmpty(
          icon: DovoIcons.folderVideo,
          title: 'No folders yet',
          message: canPickFolders
              ? 'Add a folder to browse its videos here. Nothing is copied or moved.'
              : 'Use Open file to add videos from your device.',
          action: canPickFolders
              ? DovoButton.secondary(
                  label: 'Add folder',
                  icon: DovoIcons.folderAdd,
                  size: DovoButtonSize.sm,
                  onPressed: _addFolder,
                )
              : null,
        )
      else
        DovoLibraryCardGrid(children: [for (final folder in roots) _folderRow(folder)]),
    ]);
  }

  Widget _folderRow(LibraryFolder folder) {
    if (folder.isDevice) {
      return DovoLibraryRow(
        leading: const DovoIconTile(DovoIcons.device),
        title: folder.label,
        subtitle: Theme.of(context).platform == TargetPlatform.iOS
            ? 'Files app › ${LibraryStorage.iosFilesLocation(tablet: LibraryStorage.isTabletWidth(MediaQuery.sizeOf(context).shortestSide))}'
            : 'Device storage',
        subtitleMaxLines: 2,
        onTap: () => widget.onOpenFolder(folder.path),
        trailing: const Padding(
          padding: EdgeInsets.all(DovoSpacing.sm),
          child: DovoIcon(DovoIcons.chevronRight, size: 20, color: DovoColors.chevron),
        ),
      );
    }
    return DovoLibraryRow(
      leading: const DovoIconTile(DovoIcons.folderVideo),
      title: folder.label,
      subtitle: folder.path,
      onTap: () => widget.onOpenFolder(folder.path),
      trailing: DovoMenuIconTrigger(
        icon: DovoIcons.more,
        tooltip: 'More',
        entries: [
          DovoMenuItem(
            label: 'Open',
            icon: DovoIcons.folderOpen,
            onTap: () => widget.onOpenFolder(folder.path),
          ),
          DovoMenuItem(
            label: 'Play all',
            icon: DovoIcons.play,
            onTap: () => _playFolder(folder),
          ),
          const DovoMenuDivider(),
          DovoMenuItem(
            label: 'Remove from library',
            icon: DovoIcons.removeCircle,
            destructive: true,
            onTap: () => _removeFolder(folder),
          ),
        ],
      ),
    );
  }
}

/// The flag-off Home's pinned header (§10.1): the top bar on the background, keeping its size
/// while the sections scroll under it (no shrinking header, owner 2026-11-22); a hairline appears
/// under the bar once content is beneath it.
class _HomeHeaderDelegate extends SliverPersistentHeaderDelegate {
  _HomeHeaderDelegate({required this.insets, required this.rowHeight, required this.bar});

  /// The page gutters.
  final EdgeInsets insets;

  /// The bar row's height (homeTopBarRowHeight).
  final double rowHeight;

  /// The top bar.
  final Widget bar;

  static const double _top = DovoSpacing.lg;

  @override
  double get maxExtent => _top + rowHeight;

  @override
  double get minExtent => maxExtent;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    return DovoBarEdge(
      // Pinned headers carry no separator (owner 2026-11-25).
      showLine: false,
      child: Padding(
        padding: insets.copyWith(top: _top, bottom: 0),
        child: Align(alignment: Alignment.bottomCenter, child: bar),
      ),
    );
  }

  @override
  bool shouldRebuild(_HomeHeaderDelegate oldDelegate) => true;
}

/// Reports [child]'s laid-out size after each layout in which it changed (HOM-05 selection bar).
class _SizeReporter extends SingleChildRenderObjectWidget {
  const _SizeReporter({required this.onSize, super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSizeReporter(onSize);

  @override
  void updateRenderObject(BuildContext context, _RenderSizeReporter renderObject) => renderObject.onSize = onSize;
}

class _RenderSizeReporter extends RenderProxyBox {
  _RenderSizeReporter(this.onSize);

  ValueChanged<Size> onSize;
  Size? _reported;

  @override
  void performLayout() {
    super.performLayout();
    final current = size;
    if (current == _reported) return;
    _reported = current;
    WidgetsBinding.instance.addPostFrameCallback((_) => onSize(current));
  }
}

/// The Now Playing card: a `surface` card with the current media, its play/pause (the view's one
/// filled red control), Retry on errors and Clear; a tap returns to the player.
class _NowPlayingCard extends ConsumerWidget {
  const _NowPlayingCard({required this.onOpen});

  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final media = ref.watch(queueControllerProvider.select((q) => q.currentItem));
    if (media == null) return const SizedBox.shrink();
    final (status, position, duration, error) = ref.watch(
      playerControllerProvider.select((s) => (s.status, s.position.inSeconds, s.duration.inSeconds, s.error)),
    );
    final isError = status == PlaybackStatus.error || (error != null && playerErrorToastKind(error) == DovoToastKind.error);
    final playing = !isError && (status == PlaybackStatus.playing || status == PlaybackStatus.buffering);
    final progress = (!isError && duration > 0) ? position / duration : 0.0;
    final subtitle = switch (status) {
      _ when isError => error != null ? playerErrorMessage(error) : "Couldn't play this video",
      PlaybackStatus.loading => 'Loading…',
      _ when duration > 0 =>
        '${formatClock(Duration(seconds: position))} / ${formatClock(Duration(seconds: duration))}',
      _ => mediaHost(media) ?? 'Ready to play',
    };

    return Padding(
      padding: const EdgeInsets.only(top: DovoSpacing.lg),
      child: DovoPressable(
        onTap: onOpen,
        borderRadius: DovoRadius.cardAll,
        semanticLabel: isError
            ? 'Playback error: ${media.title}. Open player'
            : 'Now playing: ${media.title}. Open player',
        child: Container(
          decoration: DovoDepth.card(),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 12, 8, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  DovoIconTile(
                    isError
                        ? DovoIcons.error
                        : (playing ? DovoIcons.equalizer : mediaIcon(media)),
                    color: isError ? DovoColors.error : DovoColors.textPrimary,
                    size: 44,
                  ),
                  const SizedBox(width: DovoSpacing.md),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isError ? "Couldn't play" : 'Now playing',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.footnote.copyWith(
                            color: isError ? DovoColors.error : DovoColors.primaryLight,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          media.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.rowTitle,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.footnote.copyWith(
                            color: isError ? DovoColors.errorLight : null,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: DovoSpacing.xs),
                  if (isError)
                    DovoIconButton(
                      icon: DovoIcons.refresh,
                      variant: DovoIconButtonVariant.filled,
                      size: 40,
                      tooltip: 'Retry',
                      onPressed: () => ref.read(playerControllerProvider.notifier).openMedia(media),
                    )
                  else
                    DovoIconButton(
                      icon: playing ? DovoIcons.pause : DovoIcons.play,
                      variant: DovoIconButtonVariant.primary,
                      size: 40,
                      tooltip: playing ? 'Pause' : 'Play',
                      onPressed: () => ref.read(playerControllerProvider.notifier).togglePlay(),
                    ),
                  const SizedBox(width: 4),
                  // The playback position rings the close button (owner 2026-11-25).
                  _ProgressRing(
                    progress: isError ? 0 : progress,
                    child: DovoIconButton(
                      icon: DovoIcons.close,
                      variant: DovoIconButtonVariant.plain,
                      size: 40,
                      tooltip: 'Clear',
                      onPressed: () => ref.read(queueControllerProvider.notifier).clear(),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A thin circular progress track around [child] (a 40 pt button), filled clockwise from the top.
class _ProgressRing extends StatelessWidget {
  const _ProgressRing({required this.progress, required this.child});

  final double progress;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      foregroundPainter: _RingPainter(progress.clamp(0.0, 1.0)),
      child: child,
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.progress);

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    // The ring's outer edge is the 40 pt circle of the play button beside it; the button's 44 pt
    // touch area around it stays invisible.
    const stroke = 2.0;
    const diameter = 40.0;
    final ring = Rect.fromCircle(center: size.center(Offset.zero), radius: (diameter - stroke) / 2);
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = DovoColors.textPrimary.withValues(alpha: 0.14);
    canvas.drawOval(ring, track);
    if (progress <= 0) return;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = DovoColors.primaryLight;
    canvas.drawArc(ring, -math.pi / 2, 2 * math.pi * progress, false, arc);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.progress != progress;
}

class _QuickAction {
  const _QuickAction(this.label, this.onTap, {required this.icon});

  final String label;
  final VoidCallback onTap;
  final IconData icon;
}

/// The one empty state of an empty Home (§8, §10.3): a neutral icon tile, a title, a line of body
/// text and the three quick actions.
class _HomeEmptyState extends StatelessWidget {
  const _HomeEmptyState({required this.actions});

  final List<_QuickAction> actions;

  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const ValueKey('home-empty-state'),
      padding: const EdgeInsets.only(top: DovoSpacing.xl),
      child: Container(
        decoration: DovoDepth.card(),
        padding: const EdgeInsets.all(DovoSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const DovoIconTile(DovoIcons.videos, size: 48, iconSize: 24),
            const SizedBox(height: DovoSpacing.md),
            Semantics(
              header: true,
              child: Text(
                'Nothing here yet',
                textAlign: TextAlign.center,
                style: DovoTextStyles.rowTitle,
              ),
            ),
            const SizedBox(height: DovoSpacing.xs),
            Text(
              'Open a video, a folder or a link to start watching.',
              textAlign: TextAlign.center,
              style: DovoTextStyles.subhead,
            ),
            const SizedBox(height: DovoSpacing.lg),
            _QuickActions(actions: actions),
          ],
        ),
      ),
    );
  }
}

/// The quick actions as equal secondary buttons: one row when the labels fit, else stacked.
class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.actions});

  final List<_QuickAction> actions;

  static const _gap = DovoSpacing.sm;
  static const _minButtonWidth = 132.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
        final buttons = [
          for (final action in actions)
            DovoButton.secondary(
              label: action.label,
              icon: action.icon,
              expand: true,
              onPressed: action.onTap,
            ),
        ];
        final fits = constraints.maxWidth >= actions.length * _minButtonWidth * scale + (actions.length - 1) * _gap;
        if (fits) {
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < buttons.length; i++) ...[
                  if (i > 0) const SizedBox(width: _gap),
                  Expanded(child: buttons[i]),
                ],
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < buttons.length; i++) ...[
              if (i > 0) const SizedBox(height: _gap),
              buttons[i],
            ],
          ],
        );
      },
    );
  }
}

/// The "Filtered: …" capsule of [tab] (null: none), page-inset, above the tab pages; nothing
/// while no filter of the tab is on.
class _FilterCapsuleSlot extends ConsumerWidget {
  const _FilterCapsuleSlot({required this.tab});

  final HomeTab? tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tab = this.tab;
    if (tab == null || homeTabFilterLabels(ref, tab).isEmpty) return const SizedBox(width: double.infinity);
    return LayoutBuilder(
      builder: (context, constraints) => Padding(
        padding: dovoLibraryInsets(constraints.maxWidth).copyWith(top: DovoSpacing.sm),
        child: HomeFilterCapsule(tab: tab),
      ),
    );
  }
}
