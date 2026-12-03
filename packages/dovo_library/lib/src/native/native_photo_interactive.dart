// OWNER: HOM-11
//
// Native iOS Live Photo playback (PHLivePhotoView) and VisionKit Live Text / Vision OCR
// (ImageAnalysisInteraction on iOS 16+ and VNRecognizeTextRequest).

import 'dart:async';

import 'package:flutter/foundation.dart' show Factory, TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart' show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Native on-device photo OCR and Live Text capability checks (iOS Vision / VisionKit).
final class NativePhotoOcr {
  /// Uses [channel] (tests pass a mock one).
  const NativePhotoOcr({MethodChannel channel = const MethodChannel(channelName)}) : _channel = channel;

  /// Method channel answered by `PhotoOcrChannel` on iOS.
  static const String channelName = 'dovo_library_native/photo_ocr';

  final MethodChannel _channel;

  /// Whether native interactive Live Text (VisionKit `ImageAnalyzer`) is available on this device.
  Future<bool> isLiveTextSupported() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return false;
    try {
      final supported = await _channel.invokeMethod<bool>('isLiveTextSupported');
      return supported ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Extracts recognized text from the photo at [filePath] or Apple Photos [localIdentifier].
  /// Returns `null` when no text is found or the platform has no reader.
  Future<String?> recognizeText({
    String? filePath,
    String? localIdentifier,
    int quarterTurns = 0,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    try {
      final text = await _channel.invokeMethod<String>('recognizeText', <String, Object?>{
        if (filePath != null) 'filePath': filePath,
        if (localIdentifier != null) 'localIdentifier': localIdentifier,
        'quarterTurns': quarterTurns,
      });
      if (text == null || text.trim().isEmpty) return null;
      return text;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

/// Native iOS `PHLivePhotoView` platform view for playing an Apple Photos Live Photo with audio.
class NativeLivePhotoView extends StatefulWidget {
  /// Creates a native Live Photo view for Apple Photos [localIdentifier].
  const NativeLivePhotoView({
    super.key,
    required this.localIdentifier,
    this.quarterTurns = 0,
    this.autoPlay = true,
    this.muted = false,
    this.onReady,
    this.onPlaybackStarted,
    this.onPlaybackEnded,
    this.onFailed,
  });

  /// Registered platform view type on iOS.
  static const String viewType = 'dovo_library_native/live_photo_view';

  /// Apple Photos `PHAsset.localIdentifier` (without the `ph:` prefix).
  final String localIdentifier;

  /// Clockwise 90-degree turns applied to the playback view.
  final int quarterTurns;

  /// Whether playback starts automatically once the Live Photo loads.
  final bool autoPlay;

  /// Whether Live Photo audio is muted.
  final bool muted;

  /// Called when the high-quality Live Photo asset has loaded.
  final VoidCallback? onReady;

  /// Called when Live Photo playback begins.
  final VoidCallback? onPlaybackStarted;

  /// Called when Live Photo playback finishes.
  final VoidCallback? onPlaybackEnded;

  /// Called when the Live Photo could not be loaded or played.
  final VoidCallback? onFailed;

  @override
  State<NativeLivePhotoView> createState() => _NativeLivePhotoViewState();
}

class _NativeLivePhotoViewState extends State<NativeLivePhotoView> {
  MethodChannel? _channel;

  void _onPlatformViewCreated(int id) {
    final channel = MethodChannel('${NativeLivePhotoView.viewType}_$id');
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      switch (call.method) {
        case 'onReady':
          widget.onReady?.call();
        case 'onPlaybackStarted':
          widget.onPlaybackStarted?.call();
        case 'onPlaybackEnded':
          widget.onPlaybackEnded?.call();
        case 'onFailed':
          widget.onFailed?.call();
      }
    });
  }

  @override
  void dispose() {
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      unawaited(channel.invokeMethod<void>('dispose').catchError((_) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return const SizedBox.shrink();
    return UiKitView(
      viewType: NativeLivePhotoView.viewType,
      creationParams: <String, Object?>{
        'localIdentifier': widget.localIdentifier,
        'quarterTurns': widget.quarterTurns,
        'autoPlay': widget.autoPlay,
        'muted': widget.muted,
      },
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _onPlatformViewCreated,
    );
  }
}

/// Native iOS `UIImageView` with VisionKit `ImageAnalysisInteraction` for direct on-photo
/// Live Text selection, copy, translation, and QR/link data detection.
class NativeLiveTextView extends StatefulWidget {
  /// Creates an interactive Live Text view for [filePath] or Apple Photos [localIdentifier].
  const NativeLiveTextView({
    super.key,
    this.filePath,
    this.localIdentifier,
    this.quarterTurns = 0,
    this.onAnalysisReady,
  });

  /// Registered platform view type on iOS.
  static const String viewType = 'dovo_library_native/live_text_view';

  /// Local photo file path (for Dovo or desktop photos), read-only.
  final String? filePath;

  /// Apple Photos `PHAsset.localIdentifier` (without the `ph:` prefix).
  final String? localIdentifier;

  /// Clockwise 90-degree turns applied before running analysis.
  final int quarterTurns;

  /// Called when VisionKit finishes scanning the photo for selectable text.
  final void Function({required bool hasText, required String transcript})? onAnalysisReady;

  @override
  State<NativeLiveTextView> createState() => _NativeLiveTextViewState();
}

class _NativeLiveTextViewState extends State<NativeLiveTextView> {
  MethodChannel? _channel;

  void _onPlatformViewCreated(int id) {
    final channel = MethodChannel('${NativeLiveTextView.viewType}_$id');
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'onAnalysisReady') {
        final map = call.arguments as Map<Object?, Object?>?;
        final hasText = map?['hasText'] == true;
        final transcript = (map?['transcript'] as String?) ?? '';
        widget.onAnalysisReady?.call(hasText: hasText, transcript: transcript);
      }
    });
  }

  @override
  void dispose() {
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      unawaited(channel.invokeMethod<void>('dispose').catchError((_) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return const SizedBox.shrink();
    return UiKitView(
      viewType: NativeLiveTextView.viewType,
      creationParams: <String, Object?>{
        if (widget.filePath != null) 'filePath': widget.filePath,
        if (widget.localIdentifier != null) 'localIdentifier': widget.localIdentifier,
        'quarterTurns': widget.quarterTurns,
      },
      creationParamsCodec: const StandardMessageCodec(),
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
      },
      onPlatformViewCreated: _onPlatformViewCreated,
    );
  }
}
