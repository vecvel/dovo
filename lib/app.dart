import 'dart:async';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/links.dart'
    show
        backgroundDownloadsProvider,
        incomingLinkOf,
        openAnyLink,
        openSharedBatchForViewing,
        unwrapDovoLink;
import 'package:dovo_features/share.dart' show WifiShareJoinPrompts;
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'router/app_router.dart';
import 'wiring/documents_wiring.dart' show contextInsideOverlay;
import 'wiring/shared_open_wiring.dart' show sharedViewBatchOf;

class DovoApp extends ConsumerStatefulWidget {
  const DovoApp({super.key});

  @override
  ConsumerState<DovoApp> createState() => _DovoAppState();
}

class _DovoAppState extends ConsumerState<DovoApp> {
  late final GoRouter _router = createAppRouter();
  StreamSubscription<String>? _mediaSub;
  StreamSubscription<void>? _pipRestoreSub;
  StreamSubscription<PlayerSnapshot>? _pipCloseSub;
  bool _wasPipOutsidePlayer = false;
  String? _lastOpenedMedia;
  DateTime? _lastOpenedAt;

  @override
  void initState() {
    super.initState();
    _mediaSub = IncomingMediaBridge.onMediaOpened.listen(_handleIncomingMedia);
    ref.read(backgroundDownloadsProvider.notifier).onExternalOpen = _openExternalDownload;
    final engine = ref.read(playbackEngineProvider);
    _pipRestoreSub = engine.pipRestoreRequests.listen((_) {
      if (!mounted) return;
      final uri = _router.routerDelegate.currentConfiguration.uri.toString();
      if (uri != '/player') _router.push('/player');
    });
    _pipCloseSub = engine.snapshots.listen((snapshot) {
      if (!mounted) return;
      final uri = _router.routerDelegate.currentConfiguration.uri.toString();
      if (uri == '/player') {
        _wasPipOutsidePlayer = false;
        return;
      }
      if (_wasPipOutsidePlayer && !snapshot.pipActive) {
        _wasPipOutsidePlayer = false;
        unawaited(ref.read(playerControllerProvider.notifier).saveResumePoint(position: snapshot.position));
        return;
      }
      _wasPipOutsidePlayer = snapshot.pipActive;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkInitialMedia());
  }

  @override
  void dispose() {
    _mediaSub?.cancel();
    _pipRestoreSub?.cancel();
    _pipCloseSub?.cancel();
    _router.dispose();
    super.dispose();
  }

  Future<void> _checkInitialMedia() async {
    final media = await IncomingMediaBridge.getInitialMedia();
    if (media != null && mounted) {
      await _handleIncomingMedia(media);
    }
  }

  void _openExternalDownload(String id) {
    if (!mounted) return;
    final overlay = contextInsideOverlay(appNavigatorKey);
    if (overlay == null) return;
    unawaited(
      ref.read(backgroundDownloadsProvider.notifier).openExternalSurface(
            overlay,
            downloadId: id,
          ),
    );
  }

  Future<void> _handleIncomingMedia(String raw) async {
    final parsedUri = Uri.tryParse(raw.trim());
    if (parsedUri != null && parsedUri.scheme == 'dovo' && parsedUri.host == 'downloads') {
      _openExternalDownload(parsedUri.queryParameters['id'] ?? '');
      return;
    }
    final now = DateTime.now();
    if (_lastOpenedMedia == raw &&
        _lastOpenedAt != null &&
        now.difference(_lastOpenedAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastOpenedMedia = raw;
    _lastOpenedAt = now;

    try {
      // "Open in Dovo" from the share sheet: its files show in their viewers, not kept.
      if (sharedViewBatchOf(raw) case final batch?) {
        final overlay = contextInsideOverlay(appNavigatorKey);
        if (overlay == null) return;
        final shown = await openSharedBatchForViewing(overlay, ref.read, batch, play: (media) => unawaited(_play(media)));
        if (!shown && overlay.mounted) {
          DovoToast.show(overlay, "Couldn't open the shared items.", kind: DovoToastKind.error, icon: DovoIcons.error);
        }
        return;
      }

      // A link (also one a dovo:// link or the share sheet wraps) opens in the viewer for its
      // kind: videos and streams play, photos and documents open in their viewers (§3B).
      final link = incomingLinkOf(raw);
      final overlay = link == null ? null : contextInsideOverlay(appNavigatorKey);
      if (link != null && overlay != null) {
        await openAnyLink(overlay, ref.read, link, play: (media) => unawaited(_play(media)));
        return;
      }

      final mediaRef = link ?? await _resolveLocal(raw);
      if (mediaRef != null) await _play(mediaRef);
    } catch (e) {
      debugPrint('[DovoApp] Failed to play incoming media: $e');
    }
  }

  Future<void> _play(MediaRef media) async {
    if (!mounted) return;
    await ref.read(queueControllerProvider.notifier).playFrom([media]);
    if (!mounted) return;
    final uri = _router.routerDelegate.currentConfiguration.uri.toString();
    if (uri != '/player') {
      _router.push('/player');
    }
  }

  /// A local file (a path, a `file://` link, or a `dovo://` link wrapping a path).
  Future<MediaRef?> _resolveLocal(String raw) async {
    var pathOrUrl = unwrapDovoLink(raw);
    if (pathOrUrl.isEmpty) return null;

    // file:// URI
    if (pathOrUrl.startsWith('file://')) {
      final fileUri = Uri.tryParse(pathOrUrl);
      if (fileUri != null) {
        pathOrUrl = fileUri.toFilePath();
      }
    }

    // Local file path
    final storage = ref.read(libraryRepositoryProvider).storage;
    var recordHistory = true;
    // Files outside Dovo's managed support directory opened via iOS Files / "Open in Dovo"
    // lose security-scoped access after restart, so omit them from Continue Watching.
    if (storage.isMobile && !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      recordHistory = await storage.isPersistentPath(pathOrUrl);
    }

    return LibraryRepository.mediaRefForFile(pathOrUrl).copyWith(recordHistory: recordHistory);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Dovo',
      debugShowCheckedModeBanner: false,
      theme: DovoTheme.darkTheme,
      // No rubber-band bounce anywhere: lists stop at their ends (owner 2026-11-23).
      scrollBehavior: const DovoScrollBehavior(),
      routerConfig: _router,
      builder: (context, child) {
        final content = MediaQuery.withClampedTextScaling(
          minScaleFactor: 0.85,
          maxScaleFactor: 1.35,
          child: child ?? const SizedBox.shrink(),
        );
        // Share on Wi-Fi (S11): the host's person allows or declines each nearby join.
        if (!FeatureFlags.wifiShareEnabled) return content;
        return WifiShareJoinPrompts(
          navigatorContext: () => appNavigatorKey.currentContext,
          child: content,
        );
      },
    );
  }
}
