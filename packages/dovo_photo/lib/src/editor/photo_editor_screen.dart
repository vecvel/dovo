// OWNER: VED-01
//
// The Still Photo Mode screen (ARCH v1.2 §6.1, VED plan §3.1 and §6.1, D-130, V2-315), opened by
// the editor launcher's photo intents (through the app shell's opener, [pushPhotoEditor]) while
// `DOVO_PHOTO_EDITOR` is on. The v1.1
// timeline screen is untouched: stills have no timeline, so this is its own route over the
// app's provider container.
//
// * Top bar: Back, the photo's name over its pixel size ("4032 × 3024"), Compare, To video, Export.
//   Compare, To video and Export are slots ([PhotoScreenSlots]) filled by VED-27, VED-14 and VED-29;
//   an empty slot hides its button (hidden, not disabled). Export is a primary text button at
//   ≥ 360 px, an icon-only primary button below; To video likewise as a secondary button.
// * Canvas: the photo, clipped to its area. The slot [PhotoScreenSlots.canvas] is VED-03's tiled
//   still preview; until it lands [defaultPhotoCanvas] shows the source file with pan and pinch zoom
//   (a `content://` source or an unreadable file shows a neutral message). Compare stacks VED-27's
//   overlay above the canvas while on.
// * Tool panel: the open tray tool's panel (its slot in photo_tool_tray.dart), docked to the right
//   of the canvas at ≥ [PhotoEditorScreen.dockMinWidth] px landscape, else under the canvas at most
//   40 % of the height, clipped and scrollable inside its panel.
// * Batch (openPhotoBatch): "2 of 5" with previous and next above the tray.
// * Esc closes the open tool, then the screen. Orientation is free while the screen is mounted.
//
// Never logs names or paths (rule 30).

import 'dart:async';
import 'dart:io' show File;
import 'dart:math' as math;

import 'package:dovo_platform/dovo_platform.dart' show OrientationMode, ScreenOrientationPolicy;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'photo_editor_session.dart';
import 'photo_tool_ids.dart';
import 'photo_tool_tray.dart';

/// Builds the photo canvas of [session]; reports the decoded pixel size through [onPixelSize].
///
/// See ARCH v1.2 §6.2 ("Still preview").
typedef PhotoCanvasBuilder = Widget Function(BuildContext context, PhotoEditorSession session, ValueChanged<Size> onPixelSize);

/// Builds an overlay above the photo canvas (the compare split).
///
/// See VED plan §6.3.
typedef PhotoOverlayBuilder = Widget Function(BuildContext context, PhotoEditorSession session);

/// A top-bar action of the photo screen (To video, Export).
///
/// See ARCH v1.2 §6.1.
typedef PhotoScreenAction = Future<void> Function(BuildContext context, PhotoEditorSession session);

/// The slots of the photo screen filled by later tickets; an empty slot hides its control.
///
/// See ARCH v1.2 §6.1, BUILD_PLAN v1.2 VED-01.
@immutable
final class PhotoScreenSlots {
  /// Creates the slots.
  const PhotoScreenSlots({this.canvas, this.compareOverlay, this.toVideo, this.export});

  /// The still preview (VED-03); null shows [defaultPhotoCanvas].
  final PhotoCanvasBuilder? canvas;

  /// The split before/after comparator (VED-27); null hides Compare.
  final PhotoOverlayBuilder? compareOverlay;

  /// "To video" (VED-14); null hides it.
  final PhotoScreenAction? toVideo;

  /// Export (VED-29); null hides it.
  final PhotoScreenAction? export;
}

/// The slots of the photo screen, one `// EXTENDED: <ticket>` argument per ticket that fills one.
///
/// See ARCH v1.2 §6.1.
const PhotoScreenSlots photoScreenSlots = PhotoScreenSlots(
    // canvas: VED-03
    // compareOverlay: VED-27
    // toVideo: VED-14
    // export: VED-29
    );

/// The slots the photo screen reads (default [photoScreenSlots]).
///
/// See ARCH v1.2 §6.1.
final photoScreenSlotsProvider = Provider<PhotoScreenSlots>((ref) => photoScreenSlots, name: 'photoScreenSlotsProvider');

/// Copy of Still Photo Mode's screen.
///
/// See VED plan §6.1.
abstract final class PhotoEditorStrings {
  /// Back.
  static const String back = 'Back';

  /// Compare before and after.
  static const String compare = 'Compare';

  /// Hint of Compare while it is on.
  static const String compareOnHint = 'Showing before and after';

  /// "To video" (add the photo to a video project).
  static const String toVideo = 'To video';

  /// Export.
  static const String export = 'Export';

  /// The pixel size line ("4032 × 3024").
  static String size(Size pixels) => '${pixels.width.round()} × ${pixels.height.round()}';

  /// The batch position ("2 of 5").
  static String batchPosition(int index, int count) => '${index + 1} of $count';

  /// Previous photo of the batch.
  static const String previousPhoto = 'Previous photo';

  /// Next photo of the batch.
  static const String nextPhoto = 'Next photo';

  /// The canvas can't show the photo.
  static const String cantShow = "Can't show this photo";

  /// Why, with a next step.
  static const String cantShowMessage = 'It may have been moved or deleted. Go back and pick it again.';

  /// Semantics label of the canvas.
  static const String canvasLabel = 'Photo';

  /// Fallback name when the photo has none.
  static const String untitled = 'Photo';
}

/// Shows the source of [session] with pan and pinch zoom (the canvas until VED-03's still preview).
///
/// See ARCH v1.2 §6.1.
Widget defaultPhotoCanvas(BuildContext context, PhotoEditorSession session, ValueChanged<Size> onPixelSize) =>
    _SourceCanvas(key: ValueKey(session.photo), session: session, onPixelSize: onPixelSize);

/// Pushes Still Photo Mode on [session] over [context]'s navigator, with the providers of
/// [context]'s container, and completes when it pops.
Future<void> pushPhotoEditor(BuildContext context, PhotoEditorSession session) => Navigator.of(context).push<void>(
      PhotoEditorScreen.route(container: ProviderScope.containerOf(context, listen: false), session: session),
    );

/// The Still Photo Mode screen.
///
/// See ARCH v1.2 §6.1, VED plan §6.1, D-130.
class PhotoEditorScreen extends ConsumerStatefulWidget {
  /// Creates the screen for [session].
  const PhotoEditorScreen({super.key, required this.session});

  /// The photo (or batch) being edited.
  final PhotoEditorSession session;

  /// Route name.
  static const String routeName = 'editor/photo';

  /// From this width (landscape) the tool panel docks to the right of the canvas.
  static const double dockMinWidth = 840;

  /// Width of the docked tool panel.
  static const double dockWidth = 360;

  /// Largest share of the height the tool panel takes under the canvas.
  static const double panelMaxHeightFraction = 0.4;

  /// The top bar is at least this wide before To video and Export show their labels.
  static const double labelMinWidth = 360;

  /// The page route of the screen for [session], reading providers from [container].
  static Route<void> route({required ProviderContainer container, required PhotoEditorSession session}) => PageRouteBuilder<void>(
        settings: const RouteSettings(name: routeName),
        opaque: true,
        transitionDuration: const Duration(milliseconds: 200),
        reverseTransitionDuration: const Duration(milliseconds: 200),
        pageBuilder: (context, animation, secondary) => UncontrolledProviderScope(
          container: container,
          child: PhotoEditorScreen(session: session),
        ),
        transitionsBuilder: (context, animation, secondary, child) => FadeTransition(opacity: animation, child: child),
      );

  @override
  ConsumerState<PhotoEditorScreen> createState() => PhotoEditorScreenState();
}

/// State of [PhotoEditorScreen] (public for tests).
class PhotoEditorScreenState extends ConsumerState<PhotoEditorScreen> {
  late PhotoEditorSession _session = widget.session;
  PhotoToolId? _tool;
  bool _compare = false;
  Size? _decoded;
  final FocusNode _focus = FocusNode(debugLabel: 'photo-editor');

  /// The photo (or batch) shown now.
  PhotoEditorSession get session => _session;

  /// The open tool, or null.
  PhotoToolId? get openTool => _tool;

  /// Whether Compare is on.
  bool get comparing => _compare;

  @override
  void initState() {
    super.initState();
    unawaited(ScreenOrientationPolicy.enter(this, OrientationMode.free));
  }

  @override
  void didUpdateWidget(PhotoEditorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      _session = widget.session;
      _decoded = null;
    }
  }

  @override
  void dispose() {
    unawaited(ScreenOrientationPolicy.release(this));
    _focus.dispose();
    super.dispose();
  }

  Size? get _pixelSize {
    final photo = _session.photo;
    final w = photo.width, h = photo.height;
    if (w != null && h != null && w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    return _decoded;
  }

  void _onPixelSize(Size size) {
    if (!mounted || size == _decoded || size.isEmpty) return;
    // Reported from an image listener, possibly during a build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && size != _decoded) setState(() => _decoded = size);
    });
  }

  void _select(PhotoToolId tool) => setState(() => _tool = _tool == tool ? null : tool);

  void _goTo(int index) {
    if (index < 0 || index >= _session.photos.length || index == _session.index) return;
    setState(() {
      _session = _session.at(index);
      _decoded = null;
    });
  }

  void _back() {
    unawaited(Navigator.of(context).maybePop());
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    if (_tool != null) {
      setState(() => _tool = null);
    } else {
      _back();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final slots = ref.watch(photoScreenSlotsProvider);
    final panels = ref.watch(photoToolPanelsProvider);
    final tools = PhotoToolGate.of(ref.watch(photoEngineSupportedProvider)).visibleTools(panels);
    final tool = _tool != null && tools.contains(_tool) ? _tool : null;
    final compareOverlay = slots.compareOverlay;
    final comparing = _compare && compareOverlay != null;

    final canvasBuilder = slots.canvas ?? defaultPhotoCanvas;
    final canvas = ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Semantics(
            label: PhotoEditorStrings.canvasLabel,
            image: true,
            child: canvasBuilder(context, _session, _onPixelSize),
          ),
          if (comparing) compareOverlay(context, _session),
        ],
      ),
    );

    final panel = tool == null
        ? null
        : KeyedSubtree(
            key: ValueKey('photo.panel.${tool.name}'),
            child: Semantics(
              container: true,
              label: PhotoToolMeta.semanticLabel(tool),
              child: ClipRect(child: panels[tool]!(context, _session)),
            ),
          );

    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: DefaultTextStyle(
        style: DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textPrimary),
        child: ColoredBox(
          color: DovoColors.background,
          child: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final dock = constraints.maxWidth >= PhotoEditorScreen.dockMinWidth && constraints.maxWidth > constraints.maxHeight;
                return Column(
                  children: [
                    _PhotoTopBar(
                      name: _session.photo.displayName.trim().isEmpty ? PhotoEditorStrings.untitled : _session.photo.displayName.trim(),
                      pixelSize: _pixelSize,
                      onBack: _back,
                      comparing: comparing,
                      onCompare: compareOverlay == null ? null : () => setState(() => _compare = !_compare),
                      onToVideo: slots.toVideo == null ? null : () => unawaited(slots.toVideo!(context, _session)),
                      onExport: slots.export == null ? null : () => unawaited(slots.export!(context, _session)),
                    ),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: canvas),
                          if (dock && panel != null)
                            SizedBox(
                              width: math.min(PhotoEditorScreen.dockWidth, constraints.maxWidth * 0.4),
                              child: DecoratedBox(
                                decoration: const BoxDecoration(
                                  color: DovoColors.surface,
                                  border: Border(left: DovoBorders.subtle),
                                ),
                                child: panel,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (!dock && panel != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: constraints.maxHeight * PhotoEditorScreen.panelMaxHeightFraction),
                        child: DecoratedBox(
                          decoration: const BoxDecoration(
                            color: DovoColors.surface,
                            border: Border(top: DovoBorders.subtle),
                          ),
                          child: SizedBox(width: double.infinity, child: panel),
                        ),
                      ),
                    if (_session.isBatch)
                      _BatchBar(
                        index: _session.index,
                        count: _session.photos.length,
                        onPrevious: _session.index > 0 ? () => _goTo(_session.index - 1) : null,
                        onNext: _session.index < _session.photos.length - 1 ? () => _goTo(_session.index + 1) : null,
                      ),
                    PhotoToolTray(tools: tools, selected: tool, onSelect: _select),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// The top bar: Back, name over size, Compare, To video, Export.
class _PhotoTopBar extends StatelessWidget {
  const _PhotoTopBar({
    required this.name,
    required this.pixelSize,
    required this.onBack,
    required this.comparing,
    this.onCompare,
    this.onToVideo,
    this.onExport,
  });

  final String name;
  final Size? pixelSize;
  final VoidCallback onBack;
  final bool comparing;
  final VoidCallback? onCompare;
  final VoidCallback? onToVideo;
  final VoidCallback? onExport;

  @override
  Widget build(BuildContext context) {
    final nameStyle = DovoTextStyles.headline.copyWith(height: 1.25, fontFamily: DovoFonts.family);
    final sizeStyle = DovoTextStyles.caption.copyWith(height: 1.2, fontFamily: DovoFonts.family, color: DovoColors.textMuted);
    final sizeText = pixelSize == null ? null : PhotoEditorStrings.size(pixelSize!);
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: DovoColors.background,
        border: Border(bottom: DovoBorders.bar),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= PhotoEditorScreen.labelMinWidth;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.sm),
              child: Row(
                children: [
                  DovoIconButton(
                    key: const ValueKey('photo.back'),
                    icon: DovoIcons.back,
                    iconSize: 18,
                    tooltip: PhotoEditorStrings.back,
                    semanticLabel: PhotoEditorStrings.back,
                    onPressed: onBack,
                  ),
                  Expanded(
                    child: Semantics(
                      container: true,
                      header: true,
                      label: sizeText == null ? name : '$name, $sizeText',
                      excludeSemantics: true,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(name,
                                key: const ValueKey('photo.name'),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: nameStyle),
                            if (sizeText != null)
                              Text(sizeText,
                                  key: const ValueKey('photo.size'),
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: sizeStyle),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (onCompare != null)
                    Semantics(
                      toggled: comparing,
                      hint: comparing ? PhotoEditorStrings.compareOnHint : null,
                      child: DovoIconButton(
                        key: const ValueKey('photo.compare'),
                        icon: DovoIcons.compare,
                        iconSize: 20,
                        selected: comparing,
                        tooltip: PhotoEditorStrings.compare,
                        semanticLabel: PhotoEditorStrings.compare,
                        onPressed: onCompare,
                      ),
                    ),
                  if (onToVideo != null) ...[
                    const SizedBox(width: DovoSpacing.xxs),
                    if (wide)
                      DovoButton.secondary(
                        key: const ValueKey('photo.toVideo'),
                        label: PhotoEditorStrings.toVideo,
                        size: DovoButtonSize.sm,
                        icon: DovoIcons.video,
                        onPressed: onToVideo,
                      )
                    else
                      DovoIconButton(
                        key: const ValueKey('photo.toVideo'),
                        icon: DovoIcons.video,
                        iconSize: 20,
                        tooltip: PhotoEditorStrings.toVideo,
                        semanticLabel: PhotoEditorStrings.toVideo,
                        onPressed: onToVideo,
                      ),
                  ],
                  if (onExport != null) ...[
                    const SizedBox(width: DovoSpacing.xs),
                    if (wide)
                      DovoButton.primary(
                        key: const ValueKey('photo.export'),
                        label: PhotoEditorStrings.export,
                        size: DovoButtonSize.sm,
                        icon: DovoIcons.export,
                        onPressed: onExport,
                      )
                    else
                      DovoIconButton(
                        key: const ValueKey('photo.export'),
                        icon: DovoIcons.export,
                        variant: DovoIconButtonVariant.primary,
                        size: 36,
                        iconSize: 18,
                        tooltip: PhotoEditorStrings.export,
                        semanticLabel: PhotoEditorStrings.export,
                        onPressed: onExport,
                      ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// "2 of 5" with previous and next (openPhotoBatch).
class _BatchBar extends StatelessWidget {
  const _BatchBar({required this.index, required this.count, this.onPrevious, this.onNext});

  final int index;
  final int count;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final label = PhotoEditorStrings.batchPosition(index, count);
    return DecoratedBox(
      key: const ValueKey('photo.batch'),
      decoration: const BoxDecoration(
        color: DovoColors.background,
        border: Border(top: DovoBorders.subtle),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          DovoIconButton(
            key: const ValueKey('photo.batch.previous'),
            icon: DovoIcons.chevronLeft,
            iconSize: 20,
            tooltip: PhotoEditorStrings.previousPhoto,
            semanticLabel: PhotoEditorStrings.previousPhoto,
            onPressed: onPrevious,
          ),
          Flexible(
            child: Semantics(
              liveRegion: true,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary),
              ),
            ),
          ),
          DovoIconButton(
            key: const ValueKey('photo.batch.next'),
            icon: DovoIcons.chevronRight,
            iconSize: 20,
            tooltip: PhotoEditorStrings.nextPhoto,
            semanticLabel: PhotoEditorStrings.nextPhoto,
            onPressed: onNext,
          ),
        ],
      ),
    );
  }
}

/// The source file with pan and pinch zoom; reports the decoded size.
class _SourceCanvas extends StatefulWidget {
  const _SourceCanvas({super.key, required this.session, required this.onPixelSize});

  final PhotoEditorSession session;
  final ValueChanged<Size> onPixelSize;

  @override
  State<_SourceCanvas> createState() => _SourceCanvasState();
}

class _SourceCanvasState extends State<_SourceCanvas> {
  ImageProvider? _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final path = _localPath(widget.session.photo.pathOrUri);
    if (path == null) {
      _failed = true;
    } else {
      _provider = FileImage(File(path));
    }
  }

  static String? _localPath(String pathOrUri) {
    if (pathOrUri.startsWith('file://')) {
      try {
        return Uri.parse(pathOrUri).toFilePath();
      } on Object {
        return null;
      }
    }
    if (pathOrUri.contains('://')) return null; // content:// and other schemes: VED-03's renderer reads them
    return pathOrUri.isEmpty ? null : pathOrUri;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final provider = _provider;
    if (provider == null || _stream != null) return;
    final stream = provider.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(
      (info, _) => widget.onPixelSize(Size(info.image.width.toDouble(), info.image.height.toDouble())),
      onError: (error, stack) {
        if (mounted) setState(() => _failed = true);
      },
    );
    stream.addListener(listener);
    _stream = stream;
    _listener = listener;
  }

  @override
  void dispose() {
    final listener = _listener;
    if (listener != null) _stream?.removeListener(listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final provider = _provider;
    if (_failed || provider == null) {
      return const Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(DovoSpacing.lg),
          child: DovoEmptyState(
            icon: DovoIcons.photoOff,
            title: PhotoEditorStrings.cantShow,
            message: PhotoEditorStrings.cantShowMessage,
          ),
        ),
      );
    }
    return InteractiveViewer(
      minScale: 1,
      maxScale: 8,
      clipBehavior: Clip.hardEdge,
      child: Center(
        child: Image(image: provider, fit: BoxFit.contain, gaplessPlayback: true, filterQuality: FilterQuality.medium),
      ),
    );
  }
}
