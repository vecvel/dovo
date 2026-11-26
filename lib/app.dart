import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/flags.dart';
import 'package:dovo_features/share.dart' show WifiShareJoinPrompts;
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'router/app_router.dart';

class DovoApp extends ConsumerStatefulWidget {
  const DovoApp({super.key});

  @override
  ConsumerState<DovoApp> createState() => _DovoAppState();
}

class _DovoAppState extends ConsumerState<DovoApp> {
  late final GoRouter _router = createAppRouter();
  StreamSubscription<String>? _mediaSub;
  String? _lastOpenedMedia;
  DateTime? _lastOpenedAt;

  @override
  void initState() {
    super.initState();
    _mediaSub = IncomingMediaBridge.onMediaOpened.listen(_handleIncomingMedia);
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkInitialMedia());
  }

  @override
  void dispose() {
    _mediaSub?.cancel();
    _router.dispose();
    super.dispose();
  }

  Future<void> _checkInitialMedia() async {
    final media = await IncomingMediaBridge.getInitialMedia();
    if (media != null && mounted) {
      await _handleIncomingMedia(media);
    }
  }

  Future<void> _handleIncomingMedia(String raw) async {
    final now = DateTime.now();
    if (_lastOpenedMedia == raw &&
        _lastOpenedAt != null &&
        now.difference(_lastOpenedAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastOpenedMedia = raw;
    _lastOpenedAt = now;

    try {
      final mediaRef = await _resolveMedia(raw);
      if (mediaRef == null || !mounted) return;

      final queue = ref.read(queueControllerProvider.notifier);
      await queue.playFrom([mediaRef]);

      if (!mounted) return;
      final uri = _router.routerDelegate.currentConfiguration.uri.toString();
      if (uri != '/player') {
        _router.push('/player');
      }
    } catch (e) {
      debugPrint('[DovoApp] Failed to play incoming media: $e');
    }
  }

  Future<MediaRef?> _resolveMedia(String raw) async {
    var pathOrUrl = raw.trim();
    if (pathOrUrl.isEmpty) return null;

    // Custom scheme: dovo://
    if (pathOrUrl.startsWith('dovo://')) {
      final uri = Uri.tryParse(pathOrUrl);
      if (uri != null) {
        final queryUrl = uri.queryParameters['url'];
        if (queryUrl != null && queryUrl.isNotEmpty) {
          pathOrUrl = queryUrl;
        } else {
          final stripped = pathOrUrl.substring('dovo://'.length);
          if (stripped.startsWith('http://') ||
              stripped.startsWith('https://') ||
              stripped.startsWith('/')) {
            pathOrUrl = stripped;
          }
        }
      }
    }

    // file:// URI
    if (pathOrUrl.startsWith('file://')) {
      final fileUri = Uri.tryParse(pathOrUrl);
      if (fileUri != null) {
        pathOrUrl = fileUri.toFilePath();
      }
    }

    // Remote network URLs
    final parsedRemote = MediaUrl.tryParse(pathOrUrl);
    if (parsedRemote != null && parsedRemote.isRemote) {
      return parsedRemote;
    }

    // Local file path
    String localPath = pathOrUrl;
    if (PlatformBridge.isMobile) {
      try {
        final imported = await LibraryStorage().importPickedFiles([localPath]);
        if (imported.isNotEmpty) {
          localPath = imported.first;
        }
      } catch (e) {
        debugPrint('[DovoApp] LibraryStorage import error: $e');
      }
    }

    return LibraryRepository.mediaRefForFile(localPath);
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
        return WifiShareJoinPrompts(navigatorContext: () => appNavigatorKey.currentContext, child: content);
      },
    );
  }
}
