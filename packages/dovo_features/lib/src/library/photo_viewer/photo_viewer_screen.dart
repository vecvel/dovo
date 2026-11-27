// OWNER: HOM-11
//
// The fullscreen photo viewer (ARCH v1.2 V2-106 / HOM D-91, §1.4, §3; BUILD_PLAN HOM-11). The
// Photos tab and the Recent photos tray open it with their list of photos and the tapped index
// ([openPhotoViewer]); it shows one photo per page:
//
// * swipe (or the arrow keys) between photos; pinch, a trackpad pinch, a double tap or Space zooms,
//   and page swipes pause while a photo is zoomed so a pan never flips the page;
// * a single tap hides and shows the chrome; swiping down shrinks the photo and lets go of the
//   viewer past a short distance (or a flick), springing back otherwise; Escape or Close leaves;
// * the top bar names the photo, its position ("3 of 20"), shows the Live Photo indicator, starts
//   the slideshow (3 s per photo, crossfading) and opens the ⋯ menu: Copy to…, Save to Photos and
//   Save rotated copy for Dovo photos, and Share on Wi-Fi (this photo or all open here, S11);
// * the bottom toolbar holds Share, Favourite, File info, Rotate and Delete
//   (photo_viewer_actions.dart decides which are shown: hidden, not disabled). Rotate turns the
//   photo on screen only; "Save rotated copy" writes a new file next to it (photo_rotation.dart);
// * opening a Dovo photo records it in Recents (HOM-19's hook, once per photo per visit).
//
// The viewer is a route above the Home, so it captures the Home's `onEditPhoto` when it opens.
// Kit components only, Figtree through the kit theme, solid dark bars (contrast computed in the
// tests), targets 44 px, semantics on every control; every text is one line with an ellipsis.

import 'dart:async';

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../file_actions/file_action_providers.dart';
import '../file_actions/file_action_runner.dart';
import '../files/library_store_providers.dart';
import '../home/home_callbacks.dart';
import '../import/import_providers.dart';
import '../organise/organise_providers.dart';
import '../../share/wifi_share_entries.dart' show wifiSharePhotoMenu;
import '../photos/photo_grid_item.dart';
import '../thumbs/library_thumbnail.dart';
import '../thumbs/thumb_key.dart';
import 'photo_info_sheet.dart';
import 'photo_rotation.dart';
import 'photo_viewer_actions.dart';
import 'photo_viewer_entry.dart';
import 'photo_zoom_view.dart';

/// The bar colour: solid enough that white text keeps ≥ 4.5:1 over a white photo.
const Color photoViewerBarColor = DovoColors.overlayDark;

/// The viewer's background.
const Color photoViewerBackground = Color(0xFF000000);

/// How long each photo stays up in the slideshow.
const Duration photoViewerSlideshowInterval = Duration(seconds: 3);

/// The slideshow's crossfade.
const Duration photoViewerSlideshowFade = Duration(milliseconds: 700);

/// A swipe down past this distance (or [photoViewerDismissVelocity]) closes the viewer.
const double photoViewerDismissDistance = 110;

/// A downward flick at least this fast (logical px/s) closes the viewer.
const double photoViewerDismissVelocity = 900;

/// Opens [photos] at [index] in the viewer. [onEditPhoto] defaults to the Home's
/// (`HomeCallbacksScope`) callback at [context]; [extraMenu] adds rows to the ⋯ menu (a linked
/// photo's Save to Dovo).
Future<void> openPhotoViewer(
  BuildContext context,
  List<PhotoGridItem> photos,
  int index, {
  ValueChanged<PhotoMediaItem>? onEditPhoto,
  PhotoViewerExtraMenu? extraMenu,
}) {
  if (photos.isEmpty) return Future<void>.value();
  final edit = onEditPhoto ?? HomeCallbacksScope.of(context).onEditPhoto;
  final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  return Navigator.of(context, rootNavigator: true).push<void>(PageRouteBuilder<void>(
    // See-through, so swiping the photo down reveals the grid it came from.
    opaque: false,
    transitionDuration: disable ? Duration.zero : DovoMotion.normal,
    reverseTransitionDuration: disable ? Duration.zero : DovoMotion.fast,
    pageBuilder: (context, _, __) => PhotoViewerScreen(photos: photos, initialIndex: index, onEditPhoto: edit, extraMenu: extraMenu),
    transitionsBuilder: (context, animation, _, child) => FadeTransition(opacity: animation, child: child),
  ));
}

/// Rows a caller adds to the viewer's ⋯ menu for the photo on screen.
typedef PhotoViewerExtraMenu = List<DovoMenuEntry> Function(BuildContext context, PhotoViewerEntry entry);

/// The fullscreen photo viewer.
class PhotoViewerScreen extends ConsumerStatefulWidget {
  /// A viewer of [photos] starting at [initialIndex].
  const PhotoViewerScreen({
    super.key,
    required this.photos,
    this.initialIndex = 0,
    this.onEditPhoto,
    this.fullResolution = true,
    this.extraMenu,
  });

  /// The photos, in the order of the grid that opened the viewer.
  final List<PhotoGridItem> photos;

  /// The first photo shown.
  final int initialIndex;

  /// Opens a photo in the editor's Still Photo Mode; null hides Edit.
  final ValueChanged<PhotoMediaItem>? onEditPhoto;

  /// Whether zoomed photos load their full-resolution layer.
  final bool fullResolution;

  /// Extra ⋯ menu rows (after the viewer's own).
  final PhotoViewerExtraMenu? extraMenu;

  @override
  ConsumerState<PhotoViewerScreen> createState() => PhotoViewerScreenState();
}

/// The viewer's state (public for tests).
class PhotoViewerScreenState extends ConsumerState<PhotoViewerScreen> with SingleTickerProviderStateMixin {
  late List<PhotoGridItem> _photos;
  late int _index;
  late final PageController _pages;
  final FocusNode _focus = FocusNode(debugLabel: 'Photo viewer');
  final Map<ItemId, PhotoViewerEntry> _entries = {};
  final Set<ItemId> _recorded = {};
  final Map<ItemId, GlobalKey<PhotoZoomViewState>> _zoomKeys = {};
  bool _chrome = true;
  bool _zoomed = false;

  /// Two fingers are pinching the current photo.
  bool _pinching = false;
  bool _busy = false;
  final Map<ItemId, int> _turns = {};
  bool _slideshow = false;
  Timer? _slideshowTimer;
  Offset _drag = Offset.zero;
  bool _dragging = false;
  bool _chromeBeforeDrag = true;
  int _pointers = 0;
  late final AnimationController _snapBack;
  Offset _snapFrom = Offset.zero;

  /// The photo on screen.
  int get index => _index;

  /// The photos still in the viewer (deleted ones leave).
  List<PhotoGridItem> get photos => _photos;

  /// Whether the bars are shown.
  bool get chromeVisible => _chrome;

  /// Whether page swipes are paused (a zoomed photo).
  bool get swipeLocked => _zoomed;

  /// Quarter turns the photo [id] is shown with.
  int quarterTurnsOf(ItemId id) => _turns[id] ?? 0;

  /// Whether the slideshow runs.
  bool get slideshowPlaying => _slideshow;

  /// How far the photo is dragged towards dismissal.
  Offset get dismissOffset => _drag;

  @override
  void initState() {
    super.initState();
    _photos = List.of(widget.photos);
    _index = widget.initialIndex.clamp(0, _photos.isEmpty ? 0 : _photos.length - 1);
    _pages = PageController(initialPage: _index);
    _snapBack = AnimationController(vsync: this, duration: DovoMotion.normal)
      ..addListener(() {
        if (!_dragging) setState(() => _drag = Offset.lerp(_snapFrom, Offset.zero, DovoMotion.curve.transform(_snapBack.value))!);
      });
    WidgetsBinding.instance.addPostFrameCallback((_) => _record());
  }

  @override
  void dispose() {
    _slideshowTimer?.cancel();
    if (_slideshow) unawaited(PlatformBridge.setSleepInhibited(false));
    _snapBack.dispose();
    _pages.dispose();
    _focus.dispose();
    super.dispose();
  }

  PhotoViewerEntry _entryOf(PhotoGridItem item) =>
      _entries[item.id] ??= resolvePhotoViewerEntry(item, store: ref.read(libraryStoreProvider));

  GlobalKey<PhotoZoomViewState> _zoomKey(PhotoGridItem item) => _zoomKeys[item.id] ??= GlobalKey<PhotoZoomViewState>();

  PhotoGridItem? get _current => _photos.isEmpty ? null : _photos[_index];

  /// Records the current Dovo photo in Recents (once per visit).
  void _record() {
    if (!mounted) return;
    final item = _current;
    if (item == null || item.origin != PhotoOrigin.dovo || !_recorded.add(item.id)) return;
    final id = EntryId.tryParse(item.id.value);
    if (id != null) unawaited(ref.read(recordLibraryOpenProvider)(id));
  }

  void _onPageChanged(int i) {
    final previous = _current;
    setState(() {
      _index = i;
      _zoomed = false;
    });
    if (previous != null) _zoomKeys[previous.id]?.currentState?.reset();
    _record();
  }

  /// Shows photo [i] (keyboard and tests).
  void goTo(int i) {
    if (_photos.isEmpty || i < 0 || i >= _photos.length || i == _index) return;
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (disable || !_pages.hasClients) {
      if (_pages.hasClients) _pages.jumpToPage(i);
      _onPageChanged(i);
      return;
    }
    unawaited(_pages.animateToPage(i, duration: DovoMotion.normal, curve: DovoMotion.curve));
  }

  void _toggleChrome() => setState(() => _chrome = !_chrome);

  void _close() => Navigator.of(context).maybePop();

  Future<void> _share(PhotoViewerEntry entry) async {
    final share = ref.read(photoViewerHooksProvider).share;
    if (share == null) return;
    await share(context, entry);
  }

  Future<void> _toggleFavourite(PhotoViewerEntry entry) async {
    final organiser = ref.read(libraryOrganiserProvider);
    if (organiser == null) return;
    // The heart in the bar shows it.
    await organiser.toggleFavourite(entry.id);
  }

  void _edit(PhotoViewerEntry entry) {
    final edit = widget.onEditPhoto;
    if (edit == null) return;
    edit(entry.toPhotoMediaItem(store: ref.read(libraryStoreProvider)));
  }

  Future<void> _info(PhotoViewerEntry entry) => showPhotoInfoSheet(context, entry.item);

  /// Turns the photo on screen a quarter clockwise; the file is not changed.
  void rotate() {
    final item = _current;
    if (item == null) return;
    setState(() {
      _turns[item.id] = (quarterTurnsOf(item.id) + 1) % 4;
      _zoomed = false;
    });
  }

  /// Saves a new file showing the current turn, next to the original (Dovo photos) or in
  /// Imported; the original never changes.
  Future<void> saveRotatedCopy(PhotoViewerEntry entry) async {
    final imports = ref.read(importServiceProvider);
    final turns = quarterTurnsOf(entry.id);
    if (imports == null || turns == 0 || _busy) return;
    _busy = true;
    try {
      final outcome = await saveRotatedCopyOf(imports, entry, turns);
      if (!mounted) return;
      final ok = outcome == RotatedCopyOutcome.saved;
      DovoToast.show(
        context,
        switch (outcome) {
          RotatedCopyOutcome.saved => 'Saved a rotated copy',
          RotatedCopyOutcome.notMade => 'The rotated copy couldn’t be made',
          RotatedCopyOutcome.notSaved => 'The rotated copy couldn’t be saved',
        },
        kind: ok ? DovoToastKind.success : DovoToastKind.error,
        icon: ok ? DovoIcons.rotateRight : null,
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> _fileAction(FileAction action, PhotoViewerEntry entry) async {
    await runFileAction(context, ref, action, [entry.toPhotoMediaItem(store: ref.read(libraryStoreProvider))]);
  }

  /// The ⋯ menu: Copy to… and Save to Photos for Dovo photos, Save rotated copy once turned.
  List<DovoMenuEntry> _menuFor(PhotoViewerEntry entry) {
    final dovo = entry.entryId != null && ref.read(libraryFileActionsProvider) != null;
    final port = ref.read(fileOutPortProvider);
    final canPhotos = dovo && port != null && port.capabilities.canSaveToPhotos;
    final canRotatedCopy = quarterTurnsOf(entry.id) != 0 && entry.filePath != null && ref.read(importServiceProvider) != null;
    final makePdf = dovo && entry.filePath != null ? ref.read(photoViewerHooksProvider).makePdf : null;
    return [
      if (dovo)
        DovoMenuItem(
          label: fileActionLabel(FileAction.copyTo),
          icon: fileActionIcon(FileAction.copyTo),
          onTap: () => unawaited(_fileAction(FileAction.copyTo, entry)),
        ),
      if (canPhotos)
        DovoMenuItem(
          label: fileActionLabel(FileAction.saveToPhotos),
          icon: fileActionIcon(FileAction.saveToPhotos),
          onTap: () => unawaited(_fileAction(FileAction.saveToPhotos, entry)),
        ),
      if (makePdf != null)
        DovoMenuItem(
          label: 'Make PDF',
          icon: DovoIcons.pdf,
          subtitle: 'A PDF of this photo, saved beside it',
          onTap: () => unawaited(makePdf(context, entry)),
        ),
      if (canRotatedCopy)
        DovoMenuItem(
          label: 'Save rotated copy',
          icon: DovoIcons.rotateRight,
          subtitle: 'A new file; the original stays as it is',
          onTap: () => unawaited(saveRotatedCopy(entry)),
        ),
      // S11: Share on Wi-Fi, this photo or every photo open here.
      ...wifiSharePhotoMenu(
        context,
        ref,
        photo: () => entry.toPhotoMediaItem(store: ref.read(libraryStoreProvider)),
        albumLength: _photos.length,
        album: () {
          final store = ref.read(libraryStoreProvider);
          return [for (final p in _photos) resolvePhotoViewerEntry(p, store: store).toPhotoMediaItem(store: store)];
        },
      ),
      ...?widget.extraMenu?.call(context, entry),
    ];
  }

  // ---- slideshow

  /// Starts the slideshow from the photo on screen.
  void startSlideshow() {
    if (_photos.length < 2 || _slideshow) return;
    final item = _current;
    if (item != null) _zoomKeys[item.id]?.currentState?.reset();
    setState(() {
      _slideshow = true;
      _chrome = false;
      _zoomed = false;
    });
    unawaited(PlatformBridge.setSleepInhibited(true));
    _slideshowTimer = Timer.periodic(photoViewerSlideshowInterval, (_) {
      if (!mounted || _photos.isEmpty) return;
      setState(() => _index = (_index + 1) % _photos.length);
      _record();
    });
  }

  /// Stops the slideshow on the photo it shows.
  void stopSlideshow() {
    if (!_slideshow) return;
    _slideshowTimer?.cancel();
    _slideshowTimer = null;
    unawaited(PlatformBridge.setSleepInhibited(false));
    setState(() {
      _slideshow = false;
      _chrome = true;
    });
    if (_pages.hasClients && _pages.page?.round() != _index) _pages.jumpToPage(_index);
  }

  // ---- swipe down to dismiss

  void _onDismissStart(DragStartDetails d) {
    if (_zoomed || _slideshow || _pointers > 1) return;
    _snapBack.stop();
    _dragging = true;
    _chromeBeforeDrag = _chrome;
    setState(() => _chrome = false);
  }

  void _onDismissUpdate(DragUpdateDetails d) {
    if (!_dragging) return;
    // A second finger turns it into a pinch: give up the dismiss.
    if (_pointers > 1) return _cancelDismiss();
    setState(() => _drag += d.delta);
  }

  void _onDismissEnd(DragEndDetails d) {
    if (!_dragging) return;
    _dragging = false;
    if (_drag.dy > photoViewerDismissDistance || d.velocity.pixelsPerSecond.dy > photoViewerDismissVelocity) {
      _close();
      return;
    }
    _cancelDismiss();
  }

  void _cancelDismiss() {
    _dragging = false;
    setState(() => _chrome = _chromeBeforeDrag);
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (disable) {
      setState(() => _drag = Offset.zero);
      return;
    }
    _snapFrom = _drag;
    _snapBack.forward(from: 0);
  }

  /// 0 at rest, 1 once the photo is dragged well down.
  double _dismissProgress(double height) => height <= 0 ? 0 : (_drag.dy.abs() / (height * 0.5)).clamp(0.0, 1.0);

  Future<void> _delete(PhotoViewerEntry entry) async {
    if (_busy) return;
    var deleted = false;
    if (entry.item.origin == PhotoOrigin.system) {
      final hook = ref.read(photoViewerHooksProvider).deleteSystemPhoto;
      if (hook == null) return;
      deleted = await hook(context, entry);
    } else {
      final store = ref.read(libraryStoreProvider);
      final id = entry.entryId;
      if (store == null || id == null) return;
      final usage = store.reader.refUsage(entries: [id]);
      final ok = await showDovoConfirm(
        context,
        title: 'Delete this photo?',
        message: photoDeleteMessage(projects: usage.projects, recipes: usage.photos),
        confirmLabel: 'Delete',
        destructive: true,
        icon: DovoIcons.delete,
      );
      if (!ok || !mounted) return;
      _busy = true;
      try {
        await store.write((w, now) => w.trashEntries([id], now: now));
        deleted = true;
      } on LibraryWriteException {
        deleted = false;
      } finally {
        _busy = false;
      }
    }
    if (!mounted) return;
    if (!deleted) {
      DovoToast.show(context, 'The photo couldn’t be deleted', kind: DovoToastKind.error);
      return;
    }
    // The photo leaves the viewer (Recently deleted keeps it).
    _removeCurrent();
  }

  void _removeCurrent() {
    final item = _current;
    if (item == null) return;
    if (_photos.length == 1) {
      setState(() => _photos = const []);
      _close();
      return;
    }
    setState(() {
      _photos = List.of(_photos)..removeAt(_index);
      _entries.remove(item.id);
      _zoomKeys.remove(item.id);
      _zoomed = false;
      if (_index >= _photos.length) _index = _photos.length - 1;
    });
    if (_pages.hasClients) _pages.jumpToPage(_index);
    _record();
  }

  Future<void> _invoke(PhotoViewerAction action, PhotoViewerEntry entry) async {
    switch (action) {
      case PhotoViewerAction.share:
        await _share(entry);
      case PhotoViewerAction.favourite:
        await _toggleFavourite(entry);
      case PhotoViewerAction.edit:
        _edit(entry);
      case PhotoViewerAction.info:
        await _info(entry);
      case PhotoViewerAction.rotate:
        rotate();
      case PhotoViewerAction.delete:
        await _delete(entry);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    if (current == null) return const ColoredBox(color: photoViewerBackground);
    final entry = _entryOf(current);
    final store = ref.watch(libraryStoreProvider);
    final hooks = ref.watch(photoViewerHooksProvider);
    final platform = Theme.of(context).platform;
    final actions = photoViewerActionsFor(
      entry: entry,
      platform: platform,
      hasEditCallback: widget.onEditPhoto != null,
      libraryWritable: store != null && !store.readOnly,
      hooks: hooks,
    );
    final favourite = actions.contains(PhotoViewerAction.favourite) && ref.watch(isFavouriteProvider(current.id));

    final pages = PageView.builder(
      key: const ValueKey('photo-viewer-pages'),
      controller: _pages,
      physics: _zoomed || _pinching ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
      onPageChanged: _onPageChanged,
      itemCount: _photos.length,
      itemBuilder: (context, i) {
        final item = _photos[i];
        final e = _entryOf(item);
        return Semantics(
          key: ValueKey('photo-viewer-page-${item.id.value}'),
          label: item.name.isEmpty ? 'Photo ${i + 1} of ${_photos.length}' : 'Photo ${item.name}, ${i + 1} of ${_photos.length}',
          image: true,
          onTapHint: _chrome ? 'Hide controls' : 'Show controls',
          child: PhotoZoomView(
            key: _zoomKey(item),
            entry: e,
            fullResolution: widget.fullResolution,
            quarterTurns: quarterTurnsOf(item.id),
            onTap: _toggleChrome,
            onZoomChanged: (z) {
              if (i == _index && z != _zoomed) setState(() => _zoomed = z);
            },
            // Two fingers hold the page swipe and swipe-to-dismiss so the pinch always wins.
            onPinchChanged: (p) {
              if (i == _index && p != _pinching) setState(() => _pinching = p);
            },
          ),
        );
      },
    );

    final height = MediaQuery.sizeOf(context).height;
    final progress = _dismissProgress(height);
    final dismissScale = 1 - 0.35 * progress;
    final menu = _menuFor(entry);
    final draggable = !_zoomed && !_slideshow && !_pinching;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => goTo(_index - 1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => goTo(_index + 1),
        const SingleActivator(LogicalKeyboardKey.space): () => _zoomKeys[current.id]?.currentState?.toggleZoom(),
        const SingleActivator(LogicalKeyboardKey.escape): () => _slideshow ? stopSlideshow() : _close(),
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: ColoredBox(
          key: const ValueKey('photo-viewer-background'),
          color: photoViewerBackground.withValues(alpha: 1 - progress),
          child: Stack(fit: StackFit.expand, children: [
            Listener(
              onPointerDown: (_) => _pointers++,
              onPointerUp: (_) => _pointers = _pointers > 0 ? _pointers - 1 : 0,
              onPointerCancel: (_) => _pointers = _pointers > 0 ? _pointers - 1 : 0,
              child: GestureDetector(
                key: const ValueKey('photo-viewer-dismiss'),
                // Only at fit: a zoomed photo pans with every finger movement.
                onVerticalDragStart: draggable ? _onDismissStart : null,
                onVerticalDragUpdate: draggable ? _onDismissUpdate : null,
                onVerticalDragEnd: draggable ? _onDismissEnd : null,
                onVerticalDragCancel: draggable ? () => _dragging ? _cancelDismiss() : null : null,
                child: Offstage(
                  offstage: _slideshow,
                  child: Transform(
                    key: const ValueKey('photo-viewer-dismiss-transform'),
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..translateByDouble(_drag.dx, _drag.dy, 0, 1)
                      ..scaleByDouble(dismissScale, dismissScale, 1, 1),
                    child: pages,
                  ),
                ),
              ),
            ),
            if (_slideshow)
              _Slideshow(
                item: current,
                quarterTurns: quarterTurnsOf(current.id),
                onStop: stopSlideshow,
              ),
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: _Bar(
                visible: _chrome,
                top: true,
                child: _TopBar(
                  name: current.name,
                  position: '${_index + 1} of ${_photos.length}',
                  isLive: entry.isLivePhoto,
                  onClose: _close,
                  onSlideshow: _photos.length > 1 ? startSlideshow : null,
                  menu: menu,
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: _Bar(
                visible: _chrome,
                top: false,
                child: _Toolbar(
                  actions: actions,
                  favourite: favourite,
                  onInvoke: (a) => unawaited(_invoke(a, entry)),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// A bar that fades with the chrome and takes no input while hidden.
class _Bar extends StatelessWidget {
  const _Bar({required this.visible, required this.top, required this.child});

  final bool visible;
  final bool top;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return IgnorePointer(
      ignoring: !visible,
      child: ExcludeSemantics(
        excluding: !visible,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: disable ? Duration.zero : DovoMotion.fast,
          child: ColoredBox(
            color: photoViewerBarColor,
            child: SafeArea(
              top: top,
              bottom: !top,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs, vertical: DovoSpacing.xs),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.name,
    required this.position,
    required this.isLive,
    required this.onClose,
    this.onSlideshow,
    this.menu = const [],
  });

  final String name;
  final String position;
  final bool isLive;
  final VoidCallback onClose;
  final VoidCallback? onSlideshow;
  final List<DovoMenuEntry> menu;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Row(children: [
      DovoIconButton(
        key: const ValueKey('photo-viewer-close'),
        icon: DovoIcons.close,
        size: DovoSpacing.minTapTarget,
        tooltip: 'Close',
        onPressed: onClose,
      ),
      const SizedBox(width: DovoSpacing.xs),
      Expanded(
        child: Semantics(
          container: true,
          label: name.isEmpty ? 'Photo $position' : '$name, $position',
          excludeSemantics: true,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            if (name.isNotEmpty)
              Text(
                name,
                key: const ValueKey('photo-viewer-name'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: (text.titleSmall ?? const TextStyle()).copyWith(color: DovoColors.textPrimary),
              ),
            Text(
              position,
              key: const ValueKey('photo-viewer-position'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (text.bodySmall ?? const TextStyle()).copyWith(color: DovoColors.textSecondary),
            ),
          ]),
        ),
      ),
      if (isLive) ...[
        const SizedBox(width: DovoSpacing.sm),
        Flexible(
          flex: 0,
          child: Semantics(
            key: const ValueKey('photo-viewer-live'),
            label: 'Live Photo',
            excludeSemantics: true,
            child: const DovoBadge('LIVE', icon: DovoIcons.livePhoto, color: DovoColors.textPrimary),
          ),
        ),
        const SizedBox(width: DovoSpacing.sm),
      ],
      if (onSlideshow != null)
        DovoIconButton(
          key: const ValueKey('photo-viewer-slideshow'),
          icon: DovoIcons.play,
          size: DovoSpacing.minTapTarget,
          tooltip: 'Slideshow',
          onPressed: onSlideshow,
        ),
      if (menu.isNotEmpty)
        DovoMenuIconTrigger(
          key: const ValueKey('photo-viewer-more'),
          icon: DovoIcons.more,
          size: DovoSpacing.minTapTarget,
          tooltip: 'More',
          menuWidth: 260,
          entries: menu,
        ),
    ]);
  }
}

/// The slideshow: the photos one after another, crossfading; a tap stops it on the one shown.
class _Slideshow extends StatelessWidget {
  const _Slideshow({required this.item, required this.quarterTurns, required this.onStop});

  final PhotoGridItem item;
  final int quarterTurns;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final disable = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return Semantics(
      key: const ValueKey('photo-viewer-slideshow-view'),
      label: item.name.isEmpty ? 'Slideshow' : 'Slideshow, ${item.name}',
      onTapHint: 'Stop the slideshow',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onStop,
        child: ColoredBox(
          color: photoViewerBackground,
          child: AnimatedSwitcher(
            duration: disable ? Duration.zero : photoViewerSlideshowFade,
            switchInCurve: Curves.easeInOut,
            switchOutCurve: Curves.easeInOut,
            layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, if (current != null) current]),
            child: RotatedBox(
              key: ValueKey('photo-viewer-slide-${item.id.value}'),
              quarterTurns: quarterTurns,
              child: LibraryThumbnail(
                itemId: item.id.value,
                source: item.thumbSource,
                modifiedAt: item.modifiedAt,
                sizeClass: ThumbSizeClass.l,
                fit: BoxFit.contain,
                placeholder: const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.actions, required this.favourite, required this.onInvoke});

  final List<PhotoViewerAction> actions;
  final bool favourite;
  final ValueChanged<PhotoViewerAction> onInvoke;

  @override
  Widget build(BuildContext context) {
    Widget button(PhotoViewerAction a) {
      final (IconData icon, String label) = switch (a) {
        PhotoViewerAction.share => (DovoIcons.share, 'Share'),
        PhotoViewerAction.favourite =>
          favourite ? (DovoIcons.favouriteFilled, 'Remove from Favourites') : (DovoIcons.favourite, 'Add to Favourites'),
        PhotoViewerAction.edit => (DovoIcons.editPhoto, 'Edit'),
        PhotoViewerAction.info => (DovoIcons.info, 'File info'),
        PhotoViewerAction.rotate => (DovoIcons.rotateRight, 'Rotate'),
        PhotoViewerAction.delete => (DovoIcons.delete, 'Delete'),
      };
      return DovoIconButton(
        key: ValueKey('photo-viewer-${a.name}'),
        icon: icon,
        size: DovoSpacing.minTapTarget,
        tooltip: label,
        selected: a == PhotoViewerAction.favourite && favourite,
        color: a == PhotoViewerAction.favourite && favourite ? DovoColors.primaryLight : null,
        onPressed: () => onInvoke(a),
      );
    }

    return Row(
      key: const ValueKey('photo-viewer-toolbar'),
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [for (final a in actions) Flexible(child: button(a))],
    );
  }
}
