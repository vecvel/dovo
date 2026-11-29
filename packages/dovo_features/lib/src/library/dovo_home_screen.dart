// EXTENDED: HOM-05 (Files & Media Home tab shell; ARCH v1.2 V2-101, V2-32)
// EXTENDED: UI pivot (DESIGN_SYSTEM §10: Cinema B Home structure)
// EXTENDED: Home four tabs (DESIGN_SYSTEM §10.2–10.4: Home · Videos · Photos · Documents; See all
// pushes the Projects, Video playlists and Folders screens; the filter's "Show: All" lists every file)
//
// [DovoHomeScreen] builds the §10 Home. The top bar holds the logo tile, the "Dovo" large
// title and the round toolbar buttons (Import on phones; Video editor, Import and Settings on
// tablets and desktops); on phones the editor and settings move to the bottom tab bar (§10.5).
// The Home sections follow §10.3: Now Playing, Continue watching (16:9 media cards), Recent
// photos, Projects, Video playlists, Folders and Documents. Empty sections are hidden; when everything
// is empty one empty state offers Open file / Open link. Wide layouts split the
// sections into two columns, tablets in portrait put the grouped lists 2-up.
//
// The header, the search row and a tab strip (Home · Videos · Photos · Documents) sit in the top
// bar and a tab host shows one tab: `Home` holds Continue watching, Video playlists, Recent photos,
// Recent projects, Documents and Folders; `Videos` holds every video; the other tabs come from
// [HomeTabSlots]. A section's "See all" pushes the Projects, Video playlists or Folders screen
// ([HomeDestination]); the filter's "Show: All" swaps the tab for the view of every file.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart' show FileAction, LibraryStorageUsage;
import 'package:dovo_library/dovo_library.dart' as lib show LibraryFolder;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import '../flags.dart';
import '../links/background_downloads.dart'
    show BackgroundDownloadEntry, backgroundDownloadsProvider, hasHeaderDownloadsProvider, openDownloadsFromHeader;
import '../links/link_open.dart' show openAnyLink, openPickedFiles;
import '../share/wifi_share.dart';
import '../share/wifi_share_entries.dart' show wifiShareOffered;
import '../share/wifi_share_items.dart' show wifiShareKindOf;
import '../share/wifi_share_nearby.dart' show openNearbyShare;
import '../share/wifi_share_sheets.dart';
import '../player/dovo_player_actions.dart';
import '../player/link_save.dart' show linkSaveControllerProvider, linkSaveMenuEntries;
import '../player/resume_frames.dart';
import '../shell/dovo_tab_shell.dart';
import 'add_to_video_playlist_sheet.dart';
import 'file_actions/file_action_providers.dart' show fileOutPortProvider;
import 'file_actions/file_action_runner.dart' show anchorOf, runFileAction;
import 'file_actions/file_action_sheets.dart' show showFileActionsMenu, showFileInfoSheet;
import 'file_actions/library_entry_media_item.dart'
    show localVideoItemOfMedia, mediaItemOfLibraryEntry, resolveFileEntryForMedia;
import 'files/library_store_providers.dart'
    show libraryRevisionProvider, libraryStorageUsageProvider, libraryStoreProvider, recentlyDeletedProvider;
import 'filters/filter_providers.dart' show libraryChildFoldersProvider;
import 'filters/sort_filter_sheet.dart';
import 'folders/folder_actions.dart' show DovoFolderActions;
import 'folders/folder_widgets.dart' show DovoFolderRow, RecentlyDeletedEntryRow;
import 'tabs/folders_tab.dart' show FoldersInFolder, FoldersRecentlyDeleted, FoldersTabLocation, foldersTabInitialLocationProvider;
import 'home/home_callbacks.dart';
import 'home/home_chrome.dart';
import 'home/home_content.dart';
import 'home/home_destination_screen.dart';
import 'home/home_media_card.dart';
import 'home/home_resume_frame.dart';
import 'home/home_video_playlists.dart';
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
    show
        HomeChromeLabels,
        HomeDownloadingButton,
        HomePhoneTabBar,
        HomeTopBar,
        HomeWifiShareButton,
        homeIsCompact;
export 'home/home_content.dart' show homeHasFilesContentProvider;
export 'home/home_destination_screen.dart' show HomeDestinationScreen, homeDestinationScreenKey;
export 'home/home_grid.dart' show HomeCardGrid, homeAdaptiveColumns, homeCardGridGap;
export 'home/home_video_playlists.dart' show HomeVideoPlaylistActions, HomeVideoPlaylistCard, HomeVideoPlaylistsRow, VideoPlaylistsList;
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


/// Start screen: now playing, continue watching, recent photos, video playlists, folders and documents.
class DovoHomeScreen extends ConsumerStatefulWidget {
  const DovoHomeScreen({
    super.key,
    required this.onOpenPlayer,
    required this.onOpenFolder,
    required this.onOpenVideoPlaylist,
    this.onOpenSettings,
    this.onOpenMore,
    this.onOpenEditor,
    this.callbacks = HomeCallbacks.none,
    this.tabSlots = HomeTabSlots.none,
    this.initialTab = HomeTab.home,
  });

  final VoidCallback onOpenPlayer;
  final ValueChanged<String> onOpenFolder;
  final ValueChanged<String> onOpenVideoPlaylist;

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

  /// The bodies of the 1.2.0 tabs and Overview slots.
  final HomeTabSlots tabSlots;

  /// The tab shown first (falls back to `Home` when hidden).
  final HomeTab initialTab;

  @override
  ConsumerState<DovoHomeScreen> createState() => _DovoHomeScreenState();
}

class _DovoHomeScreenState extends ConsumerState<DovoHomeScreen> {
  static const _recentPreviewCount = 6;

  bool _showAllRecent = false;
  bool _busy = false;

  /// The selected tab.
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
      ref.read(homeTabRequestProvider.notifier).set(null);
      if (_visibleTabs().contains(tab)) _selectTab(tab);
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
        final paths = await pickOpenPaths();
        if (paths.isEmpty || !mounted) return;
        await openPickedFiles(
          context,
          ref.read,
          paths,
          play: _play,
          storage: ref.read(libraryRepositoryProvider).storage,
        );
      });

  Future<void> _addFolder() => _guarded(() async {
        final path = await pickFolderPath();
        if (path == null || !mounted) return;
        // The folder shows up in Folders: no toast.
        await _library.addFolder(path);
      });

  /// Open link: a video or stream plays, a photo or document opens in its viewer (§3B).
  Future<void> _openLink() async {
    final link = await showDovoOpenLinkDialog(context);
    if (link == null || !mounted) return;
    await openAnyLink(context, ref.read, link, play: (media) {
      if (mounted) _play([media]);
    });
  }

  /// Nearby on Wi-Fi (S11): joins a share; one video plays and watches together with its host,
  /// anything else (photos, documents, a set) opens in the share's own screen.
  Future<void> _openNearby() async {
    final joined = await showNearbySharesSheet(context);
    if (joined == null || !mounted) return;
    final join = joined.join;
    if (!join.isSingleVideo) {
      return openNearbyShare(context, join, host: joined.host, onOpenPlayer: widget.onOpenPlayer);
    }
    _play([
      MediaRef(
        id: join.playUrl,
        title: join.title,
        pathOrUri: join.playUrl,
        isRemote: true,
        duration: join.duration,
        recordHistory: false,
      ),
    ]);
    unawaited(ref.read(watchTogetherProvider.notifier).start(join, host: joined.host));
    DovoToast.show(
      context,
      join.watchTogether ? 'Watching together with ${joined.host}' : 'Playing from ${joined.host}',
      icon: DovoIcons.network,
    );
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
      message: 'Continue watching will be cleared. Your watch progress inside Library and Video Playlists stays.',
      confirmLabel: 'Clear',
      destructive: true,
      icon: DovoIcons.history,
    );
    if (!confirmed) return;
    await _library.clearHistory();
    if (mounted) setState(() => _showAllRecent = false);
  }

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
        _QuickAction('Open link', _openLink, icon: DovoIcons.link),
      ];

  /// The Import (+) menu: import into the library (Files Home), the quick actions, then Add folder.
  /// New video playlist is the Videos tab's own row (owner 2026-11-27).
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
        // S11: watch what someone shares on this Wi-Fi.
        if (FeatureFlags.wifiShareEnabled && ref.read(wifiSharePortProvider) != null)
          DovoMenuItem(label: WifiShareLabels.nearby, icon: DovoIcons.network, onTap: _openNearby),
        if (canPickFolders) const DovoMenuDivider(),
        if (canPickFolders) DovoMenuItem(label: 'Add folder', icon: DovoIcons.folderAdd, onTap: _addFolder),
      ];

  /// The top bar's round buttons: active downloads, active Wi-Fi share (when live), and Import
  /// on phones; Video editor, active downloads, active Wi-Fi share, Import and Settings on tablets
  /// and desktops.
  List<Widget> _topBarActions({required bool compact, required bool canImport}) {
    final sharingActive = FeatureFlags.wifiShareEnabled &&
        ref.watch(wifiShareProvider.select((s) => s.active));
    final showDownloads = ref.watch(hasHeaderDownloadsProvider);
    final downloadProgress = showDownloads ? _aggregateDownloadProgress() : null;
    return [
      if (!compact && widget.onOpenEditor != null)
        DovoIconButton.toolbar(
          icon: DovoIcons.editVideo,
          tooltip: HomeChromeLabels.editor,
          semanticLabel: HomeChromeLabels.editorSemantics,
          onPressed: widget.onOpenEditor,
        ),
      if (showDownloads)
        HomeDownloadingButton(
          progress: downloadProgress,
          onPressed: () => unawaited(openDownloadsFromHeader(context, ref)),
        ),
      if (sharingActive)
        HomeWifiShareButton(
          tooltip: WifiShareLabels.activeSharing,
          onPressed: () => unawaited(openActiveWifiShareSheet(context)),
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
  }

  double? _aggregateDownloadProgress() {
    final bg = ref.watch(backgroundDownloadsProvider);
    final saves = ref.watch(linkSaveControllerProvider);
    var received = 0;
    var total = 0;
    var known = false;
    for (final BackgroundDownloadEntry entry in bg) {
      if (!entry.isActive) continue;
      if (entry.totalBytes != null && entry.totalBytes! > 0) {
        known = true;
        received += entry.receivedBytes;
        total += entry.totalBytes!;
      }
    }
    for (final save in saves.values) {
      if (save.totalBytes != null && save.totalBytes! > 0) {
        known = true;
        received += save.receivedBytes;
        total += save.totalBytes!;
      }
    }
    if (!known || total <= 0) return null;
    return (received / total).clamp(0.0, 1.0);
  }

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

  /// The `Home` tab's sections (§10.3). [nowPlaying] says whether the Now Playing card shows; the
  /// top spacing of the first content is trimmed ([LeadingSpaceTrim]): the page's
  /// [homeTabTopInset] alone places it.
  List<Widget> _overviewSections(
    LibraryState state, {
    required double width,
    required bool filesContent,
    required bool nowPlaying,
  }) {
    final errorLeads = !nowPlaying;
    const card = DovoSpacing.lg;
    Widget trimmed(bool trim, double amount, Widget child) => trim ? LeadingSpaceTrim(amount: amount, child: child) : child;
    return [
      trimmed(nowPlaying, card, _NowPlayingCard(onOpen: widget.onOpenPlayer)),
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
          filesContent: filesContent,
          leading: errorLeads && state.error == null,
        ),
    ];
  }

  /// Lays the sections out for [width]: one column on phones, the grouped lists 2-up on tablets
  /// in portrait, and two columns (media ≈ 60 %, lists ≈ 40 %) from [homeTwoColumnMinWidth].
  ///
  /// The sections are Continue watching, Recents, Video playlists, Recent photos, Favourites, Recent
  /// projects, Documents and Folders (with "See all" opening the Folders and Video playlists screens).
  ///
  /// The one empty state shows only when every content type is empty: the history, video playlists and
  /// linked folders and ([filesContent], see [homeHasFilesContentProvider]) the library's videos,
  /// photos, documents, Dovo folders and projects.
  ///
  /// With [leading] the layout is the page's first content: the top spacing of its first shown
  /// section is trimmed ([LeadingSpaceTrim]), so the page's [homeTabTopInset] places it.
  Widget _overviewLayout(
    LibraryState state, {
    required double width,
    required bool filesContent,
    required bool leading,
  }) {
    final slots = widget.tabSlots;
    final hasFoldersSlot = slots.folders != null;
    final dovoFolders = hasFoldersSlot ? ref.watch(libraryChildFoldersProvider(null)) : const <lib.LibraryFolder>[];
    final trashCount = hasFoldersSlot ? ref.watch(recentlyDeletedProvider).length : 0;
    final usage = hasFoldersSlot ? (ref.watch(libraryStorageUsageProvider) ?? LibraryStorageUsage.empty) : LibraryStorageUsage.empty;
    final empty = state.recent.isEmpty && state.videoPlaylists.isEmpty && state.roots.isEmpty && !filesContent;
    final media = <Widget>[
      if (empty) _HomeEmptyState(actions: _quickActions),
      if (_recentSection(state.recent) case final recent?) recent,
      // Recents right under Continue watching (owner 2026-11-23).
      if (slots.recents case final recents?)
        KeyedSubtree(key: const ValueKey('home-slot-recents'), child: Builder(builder: recents)),
      // The Files Home's Video playlists row (owner 2026-11-22: the Videos tab shows just the videos,
      // so the video playlists sit here, after Continue watching; See all opens the Video playlists screen).
      if (state.videoPlaylists.isNotEmpty)
        HomeVideoPlaylistsRow(onOpenPlayer: widget.onOpenPlayer, onOpenVideoPlaylist: widget.onOpenVideoPlaylist),
      if (slots.recentPhotos case final tray?)
        KeyedSubtree(key: const ValueKey('home-slot-recent-photos'), child: Builder(builder: tray)),
      if (slots.favourites case final favourites?)
        KeyedSubtree(key: const ValueKey('home-slot-favourites'), child: Builder(builder: favourites)),
      if (slots.projectsOverview case final projects?)
        KeyedSubtree(key: const ValueKey('home-slot-projects'), child: Builder(builder: projects)),
    ];
    final lists = <Widget>[
      if (slots.showDocuments)
        if (slots.documentsOverview case final documents?)
          KeyedSubtree(key: const ValueKey('home-slot-documents'), child: Builder(builder: documents)),
      if (_folderSection(
        state.roots,
        dovoFolders: dovoFolders,
        trashCount: trashCount,
        usage: usage,
        hideEmpty: true,
        seeAll: true,
      ) case final folders?)
        folders,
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

  // ---- Tabs and screens (HOM-05) ----

  List<HomeTab> _visibleTabs() => visibleHomeTabs(showDocuments: widget.tabSlots.showDocuments);

  /// Shows [tab]; picking a tab closes an open search.
  void _selectTab(HomeTab tab) {
    if (_showAll) {
      ref.read(homeSearchOpenProvider.notifier).set(false);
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
  void _openDestination(HomeDestination destination, {FoldersTabLocation? folderLocation}) {
    if (destination == HomeDestination.projects && !_projectsShown) return;
    if (destination == HomeDestination.folders) {
      ref.read(foldersTabInitialLocationProvider.notifier).set(folderLocation);
    }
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

  /// The top bar actions of the screen [destination]: Manage (Projects).
  List<Widget> _destinationActions(HomeDestination destination) => switch (destination) {
        HomeDestination.projects => const [HomeProjectsManageButton()],
        HomeDestination.folders => const [],
      };

  /// The body of the screen [destination]: the supplied body, else the shell's own (the
  /// Video playlists cards, the 1.1 Folders section, the project grid or the Open projects pane).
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
                : [LeadingSpaceTrim.toFirstText(fallback: DovoSpacing.section, child: _folderSection(state.roots)!)];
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

  @override
  Widget build(BuildContext context) {
    final compact = homeIsCompact(MediaQuery.sizeOf(context).width);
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
    if (tab == HomeTab.videos) return VideosTab(onOpenPlayer: widget.onOpenPlayer, onOpenVideoPlaylist: widget.onOpenVideoPlaylist);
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
  /// thumbnail service reads local files (MKV included, through libmpv). Streams and missing files
  /// keep the plain placeholder.
  Widget? _libraryThumbnail(LibraryRecentItem item) =>
      item.exists ? homeLocalMediaThumbnail(item.media, idPrefix: 'recent') : null;

  Widget _recentCard(LibraryRecentItem item, ResumeFrameStore? frames) {
    final media = item.media;
    final thumbnail = _recentThumbnail(item, frames);
    return Consumer(
      builder: (context, ref, _) {
        final resume = watchMediaResume(ref, media, exists: item.exists, stored: item.resume);
        final resumeLength = resume?.duration ?? Duration.zero;
        final length = resumeLength > Duration.zero ? resumeLength : media.duration;
        final progress = item.exists ? resume?.progressWithFallback(media.duration) : null;
        return HomeMediaCard(
          icon: mediaIcon(media),
          thumbnail: thumbnail,
          // With a thumbnail, no play triangle on top, like the Videos tab (it would also sit on the
          // placeholder icon until the frame is ready).
          showPlay: thumbnail == null,
          title: media.title,
          badge: episodeLabel(media),
          subtitle: mediaSubtitle(media, resume, exists: item.exists, fallback: parentFolderName(media.pathOrUri)),
          duration: length > Duration.zero ? formatClock(length) : null,
          dimmed: !item.exists,
          onTap: () => _playRecent(item),
          // LNK-02: only a link's own ⋯ button follows its save (offered, running, done); a progress
          // event never rebuilds the Home.
          trailing: media.isRemote
              ? Consumer(builder: (context, ref, _) {
                  ref.watch(linkSaveControllerProvider.select((saves) => saves[media.pathOrUri]));
                  return _recentMenu(item, linkSaveMenuEntries(context, ref, media), progress: progress);
                })
              : _recentMenu(item, const [], progress: progress),
        );
      },
    );
  }

  Future<void> _enqueueRecentNext(MediaRef media) async {
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      widget.onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).playNext(media);
    if (mounted) showDovoSuccess(context, 'Playing next');
  }

  Future<void> _enqueueRecentLast(MediaRef media) async {
    if (!ref.read(queueControllerProvider).hasCurrent) {
      dovoPlayItems(ref, [media]);
      widget.onOpenPlayer();
      return;
    }
    await ref.read(queueControllerProvider.notifier).addToQueue([media]);
    if (mounted) showDovoSuccess(context, 'Added to queue');
  }

  /// A Continue watching card's ⋯ button; [linkEntries] are the link-save rows (LNK-02).
  Widget _recentMenu(LibraryRecentItem item, List<DovoMenuEntry> linkEntries, {double? progress}) {
    final rawMedia = item.media;
    return Consumer(
      builder: (rowContext, ref, _) {
        final store = ref.watch(libraryStoreProvider);
        if (store != null) ref.watch(libraryRevisionProvider);
        final repo = ref.watch(libraryRepositoryProvider);
        final entry = resolveFileEntryForMedia(store, repo, rawMedia);
        final liveEntry = entry != null && !entry.isTrashed ? entry : null;
        final media = (liveEntry != null && store != null)
            ? (() {
                final livePath = store.paths.entryFile(liveEntry.id, liveEntry.displayName);
                final resolved = LibraryRepository.mediaRefForFile(livePath);
                return rawMedia.duration == Duration.zero
                    ? resolved
                    : resolved.copyWith(duration: rawMedia.duration);
              })()
            : rawMedia;
        final fileItem = liveEntry != null && store != null
            ? mediaItemOfLibraryEntry(liveEntry, store.paths.entryFile(liveEntry.id, liveEntry.displayName))
            : (!media.isRemote && item.exists ? localVideoItemOfMedia(media) : null);
        final port = ref.watch(fileOutPortProvider);
        final canWifiShare = fileItem != null && wifiShareOffered(ref) && wifiShareKindOf(fileItem) != null;

        return DovoMediaMoreButton(
          progress: progress,
          entries: [
            DovoMenuItem(
              label: 'Play',
              icon: DovoIcons.play,
              enabled: item.exists,
              onTap: () => _playRecent(item),
            ),
            DovoMenuItem(
              label: 'Play next',
              icon: DovoIcons.playNext,
              enabled: item.exists,
              onTap: () => unawaited(_enqueueRecentNext(media)),
            ),
            DovoMenuItem(
              label: 'Add to queue',
              icon: DovoIcons.addToQueue,
              enabled: item.exists,
              onTap: () => unawaited(_enqueueRecentLast(media)),
            ),
            DovoMenuItem(
              label: 'Add to Video Playlist…',
              icon: DovoIcons.videoPlaylistAdd,
              onTap: () => showDovoAddToVideoPlaylistSheet(context, [media]),
            ),
            if (progress != null && progress > 0)
              DovoMenuItem(
                label: 'Clear watch progress',
                icon: DovoIcons.replay,
                onTap: () => _library.clearWatchProgress(rawMedia),
              ),
            const DovoMenuDivider(),
            if (liveEntry != null && fileItem != null) ...[
              DovoMenuItem(
                label: liveEntry.isFavourite ? 'Remove from favourites' : 'Add to favourites',
                icon: liveEntry.isFavourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
                onTap: () => unawaited(runFileAction(context, ref, FileAction.favourite, [fileItem])),
              ),
              if (canWifiShare)
                DovoMenuItem(
                  label: WifiShareLabels.share,
                  icon: DovoIcons.network,
                  onTap: () => unawaited(shareOnWifi(context, ref, [fileItem])),
                ),
              DovoMenuItem(
                label: 'File info',
                icon: DovoIcons.info,
                onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
              ),
              DovoMenuItem(
                label: 'More actions…',
                icon: DovoIcons.more,
                onTap: () => unawaited(showFileActionsMenu(context, ref, fileItem, anchor: anchorOf(rowContext))),
              ),
            ] else if (fileItem != null) ...[
              if (canWifiShare)
                DovoMenuItem(
                  label: WifiShareLabels.share,
                  icon: DovoIcons.network,
                  onTap: () => unawaited(shareOnWifi(context, ref, [fileItem])),
                ),
              DovoMenuItem(
                label: 'File info',
                icon: DovoIcons.info,
                onTap: () => unawaited(showFileInfoSheet(context, ref, fileItem)),
              ),
              if (port != null && port.capabilities.canShare)
                DovoMenuItem(
                  label: 'Share',
                  icon: DovoIcons.share,
                  onTap: () => unawaited(runFileAction(context, ref, FileAction.share, [fileItem], anchor: anchorOf(rowContext))),
                ),
            ] else if (media.isRemote) ...[
              // LNK-02: a direct video link: "Save to Dovo", or "Saving… N %" and "Cancel saving".
              ...linkEntries,
              DovoMenuItem(
                label: 'Copy link',
                icon: DovoIcons.copy,
                onTap: () async {
                  await Clipboard.setData(ClipboardData(text: media.pathOrUri));
                  if (mounted) showDovoSuccess(context, 'Link copied');
                },
              ),
            ],
            const DovoMenuDivider(),
            DovoMenuItem(
              label: 'Remove from history',
              icon: DovoIcons.removeCircle,
              destructive: true,
              onTap: () => _library.removeFromHistory(rawMedia),
            ),
          ],
        );
      },
    );
  }

  /// Folders as a grouped list with Add in the header (with [seeAll], the Files Home's `Home`
  /// tab: "See all", which opens the Folders screen; Add folder stays in the Import menu). Empty:
  /// hidden on Home ([hideEmpty]), an empty state with Add folder on the Folders screen.
  Widget? _folderSection(
    List<LibraryFolder> roots, {
    List<lib.LibraryFolder> dovoFolders = const [],
    int trashCount = 0,
    LibraryStorageUsage usage = LibraryStorageUsage.empty,
    bool hideEmpty = false,
    bool seeAll = false,
  }) {
    final hasAny = roots.isNotEmpty || dovoFolders.isNotEmpty || trashCount > 0;
    if (!hasAny && hideEmpty) return null;
    final store = dovoFolders.isNotEmpty || trashCount > 0 ? ref.read(libraryStoreProvider) : null;
    final writable = store != null && !store.readOnly;
    final folderActions = writable ? DovoFolderActions(context, ref) : null;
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
      if (!hasAny)
        DovoInlineEmpty(
          icon: DovoIcons.folderVideo,
          title: 'No folders yet',
          message: canPickFolders
              ? 'Add a folder to browse its videos here. Nothing is copied or moved.'
              : 'Use Import to Dovo to add files from your device.',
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
        DovoLibraryCardGrid(children: [
          for (final f in dovoFolders)
            DovoFolderRow(
              folder: f,
              onOpen: () => _openDestination(HomeDestination.folders, folderLocation: FoldersInFolder(f.id)),
              onRename: folderActions == null ? null : () => folderActions.renameFolder(f),
              onMove: folderActions == null ? null : () => folderActions.moveFolder(f),
              onDelete: folderActions == null ? null : () => folderActions.deleteFolder(f),
            ),
          if (dovoFolders.isNotEmpty || trashCount > 0)
            RecentlyDeletedEntryRow(
              itemCount: trashCount,
              usage: usage,
              onOpen: () => _openDestination(HomeDestination.folders, folderLocation: const FoldersRecentlyDeleted()),
            ),
          for (final folder in roots) _folderRow(folder),
        ]),
    ]);
  }

  Widget _folderRow(LibraryFolder folder) {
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
                    size: DovoControlSizes.tap,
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
                      size: DovoControlSizes.md,
                      tooltip: 'Retry',
                      onPressed: () => ref.read(playerControllerProvider.notifier).openMedia(media),
                    )
                  else
                    DovoIconButton(
                      icon: playing ? DovoIcons.pause : DovoIcons.play,
                      variant: DovoIconButtonVariant.primary,
                      size: DovoControlSizes.md,
                      tooltip: playing ? 'Pause' : 'Play',
                      onPressed: () => ref.read(playerControllerProvider.notifier).togglePlay(),
                    ),
                  const SizedBox(width: DovoSpacing.xs),
                  // The playback position rings the close button (owner 2026-11-25).
                  DovoProgressRing(
                    progress: isError ? 0 : progress,
                    showTrackWhenZero: true,
                    child: DovoIconButton(
                      icon: DovoIcons.close,
                      variant: DovoIconButtonVariant.plain,
                      size: DovoControlSizes.md,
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
            const DovoIconTile(
              DovoIcons.videos,
              size: DovoControlSizes.lg,
              iconSize: DovoIconSizes.xxl,
            ),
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
              'Open a file or a link to get started.',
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
