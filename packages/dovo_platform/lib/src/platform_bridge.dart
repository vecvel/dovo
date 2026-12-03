import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class PlatformBridge {
  static const MethodChannel _windowChannel = MethodChannel('dovo/platform_window');
  static const MethodChannel _filesChannel = MethodChannel('dovo/platform_files');
  static const EventChannel _deviceOrientationChannel = EventChannel('dovo/device_orientation');

  static final Set<ValueChanged<bool>> _fullscreenListeners = <ValueChanged<bool>>{};
  static bool _windowHandlerInstalled = false;

  static bool get isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
  static bool get isMobile => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  static void _ensureWindowHandler() {
    if (_windowHandlerInstalled) return;
    _windowHandlerInstalled = true;
    _windowChannel.setMethodCallHandler((call) async {
      if (call.method == 'onFullscreenChanged') {
        final fullscreen = call.arguments == true;
        for (final listener in List<ValueChanged<bool>>.of(_fullscreenListeners)) {
          listener(fullscreen);
        }
      }
      return null;
    });
  }

  /// Initialize window manager on desktop platforms.
  static Future<void> initializeWindow() async {
    if (!isDesktop) return;
    _ensureWindowHandler();
    try {
      await _windowChannel.invokeMethod<void>('ensureInitialized', <String, Object?>{
        'width': 1120.0,
        'height': 700.0,
        'minWidth': 480.0,
        'minHeight': 320.0,
        'center': true,
        'hiddenTitleBar': true,
        'title': 'Dovo',
      });
      await _windowChannel.invokeMethod<void>('showAndFocus');
    } catch (e) {
      debugPrint('[PlatformBridge] Window setup: $e');
    }
  }

  /// Toggle Fullscreen.
  static Future<void> setFullscreen(bool fullscreen) async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('setFullScreen', fullscreen);
    } catch (_) {}
  }

  /// Reports fullscreen changes, including ones made through the OS (e.g. the macOS green
  /// button). Returns a function that stops listening.
  static VoidCallback listenFullscreen(ValueChanged<bool> onChanged) {
    if (!isDesktop) return () {};
    _ensureWindowHandler();
    _fullscreenListeners.add(onChanged);
    return () => _fullscreenListeners.remove(onChanged);
  }

  /// How the phone is physically held, as the interface orientation that would show it upright.
  /// iOS only (the Runner's AppDelegate provides it); stays silent while the rotation lock is on.
  static Stream<DeviceOrientation> get deviceOrientations => _deviceOrientationChannel
      .receiveBroadcastStream()
      .map((event) => switch (event) {
            'portraitUp' => DeviceOrientation.portraitUp,
            'portraitDown' => DeviceOrientation.portraitDown,
            'landscapeLeft' => DeviceOrientation.landscapeLeft,
            'landscapeRight' => DeviceOrientation.landscapeRight,
            _ => null,
          })
      .where((orientation) => orientation != null)
      .cast<DeviceOrientation>();

  /// Toggle Always on Top.
  static Future<void> setAlwaysOnTop(bool alwaysOnTop) async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('setAlwaysOnTop', alwaysOnTop);
    } catch (_) {}
  }

  /// Begin an OS window drag from the custom title bar.
  static Future<void> startWindowDrag() async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('startDragging');
    } catch (_) {}
  }

  static Future<void> minimizeWindow() async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('minimize');
    } catch (_) {}
  }

  static Future<bool> isWindowMaximized() async {
    if (!isDesktop) return false;
    try {
      return await _windowChannel.invokeMethod<bool>('isMaximized') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> maximizeWindow() async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('maximize');
    } catch (_) {}
  }

  static Future<void> unmaximizeWindow() async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('unmaximize');
    } catch (_) {}
  }

  static Future<void> closeWindow() async {
    if (!isDesktop) return;
    try {
      await _windowChannel.invokeMethod<void>('close');
    } catch (_) {}
  }

  /// Prevent OS from sleeping while video is playing.
  static Future<void> setSleepInhibited(bool inhibit) async {
    try {
      if (inhibit) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {}
  }

  static const List<String> videoExtensions = <String>[
    'mkv', 'mp4', 'm4v', 'mov', 'avi', 'webm', 'ts', 'm2ts', 'mts',
    'flv', 'wmv', 'ogv', '3gp', 'mpg', 'mpeg',
    '3g2', 'm2t', 'vob', 'asf', 'mxf', 'wtv', 'dvr-ms', 'dv', 'rm', 'rmvb', 'bik', 'bk2', 'smk',
    'h264', '264', 'avc', 'h265', 'hevc', '265', 'vvc', '266', 'ivf', 'obu', 'y4m', 'm2v', 'mpv',
  ];

  /// Audio files and raw audio streams the players open.
  static const List<String> audioExtensions = <String>[
    'm4a', 'mp3', 'aac', 'wav', 'flac', 'ogg', 'oga', 'opus', 'aif', 'aiff', 'aifc', 'wma', 'caf', 'w64', 'rf64',
    'ac3', 'eac3', 'ec3', 'dts', 'mlp', 'thd', 'ra', 'amr', 'awb', 'ape', 'wv', 'tta', 'mpc', 'dsf', 'dff',
    'at3', 'oma', 'aa3',
  ];

  /// Subtitle files: SubRip, WebVTT, SSA/ASS, MicroDVD / SubViewer, VobSub (`.idx` + `.sub`), SAMI,
  /// TTML / DFXP (and `.xml`), lyrics, YouTube `.sbv`, MPL2 and TMPlayer (`.txt`).
  static const List<String> subtitleExtensions = <String>[
    'srt', 'ass', 'ssa', 'vtt', 'sub', 'idx', 'smi', 'sami', 'ttml', 'dfxp', 'xml', 'lrc', 'sbv', 'mpl2', 'txt',
  ];

  // iOS filters by UTI only; mkv/webm resolve through UTImportedTypeDeclarations in Info.plist.
  static const List<String> _videoTypeIdentifiers = <String>[
    'public.movie',
    'public.video',
    'public.audiovisual-content',
    'public.mpeg-4',
    'com.apple.quicktime-movie',
    'com.apple.m4v-video',
    'public.avi',
    'public.mpeg',
    'public.mpeg-2-transport-stream',
    'public.3gpp',
    'org.matroska.mkv',
    'org.webmproject.webm',
    // Blu-ray and DVD images (the iOS native engine plays unencrypted ones).
    'public.iso-image',
    'public.3gpp2',
    'public.mpeg-2-video',
    'public.dv-movie',
    'com.microsoft.windows-media-wmv',
    'com.microsoft.advanced-systems-format',
    'com.real.realmedia',
    'org.smpte.mxf',
    'com.vecvel.dovo.wtv',
    'com.vecvel.dovo.dvr-ms',
    'com.vecvel.dovo.elementary-video',
    'com.vecvel.dovo.bink-video',
    'com.vecvel.dovo.smacker-video',
  ];

  /// Folder picking is only available on desktop; mobile pickers can't grant folder access.
  static bool get supportsDirectoryPicking => isDesktop;

  /// Picks one or more local files using Dovo's native file dialog; empty when cancelled.
  static Future<List<String>> pickOpenFiles({
    String label = 'All files',
    List<String> extensions = const <String>[],
    List<String> mimeTypes = const <String>[],
    List<String> uniformTypeIdentifiers = const <String>[],
    bool multiple = true,
  }) async {
    final paths = await _filesChannel.invokeListMethod<String>('openFiles', <String, Object?>{
      'label': label,
      'extensions': extensions,
      'mimeTypes': mimeTypes,
      'uniformTypeIdentifiers': uniformTypeIdentifiers,
      'multiple': multiple,
    });
    return paths ?? const <String>[];
  }

  /// Picks one local file; null when cancelled.
  static Future<String?> pickOpenFile({
    String label = 'All files',
    List<String> extensions = const <String>[],
    List<String> mimeTypes = const <String>[],
    List<String> uniformTypeIdentifiers = const <String>[],
  }) async {
    final paths = await pickOpenFiles(
      label: label,
      extensions: extensions,
      mimeTypes: mimeTypes,
      uniformTypeIdentifiers: uniformTypeIdentifiers,
      multiple: false,
    );
    return paths.isEmpty ? null : paths.first;
  }

  /// Picks a destination path in a native Save dialog (desktop only); null when cancelled.
  static Future<String?> pickSaveFile({String? suggestedName}) async {
    if (!isDesktop) return null;
    try {
      return await _filesChannel.invokeMethod<String>('getSaveLocation', <String, Object?>{
        'suggestedName': suggestedName,
      });
    } on MissingPluginException {
      return null;
    } on UnimplementedError {
      return null;
    }
  }

  /// Open single or multiple video files using native file picker.
  ///
  /// Returns an empty list when cancelled. On iOS/Android the paths are temporary copies
  /// inside the app container; persist them via `LibraryStorage.importPickedFiles`.
  static Future<List<String>> pickVideoFiles() => pickOpenFiles(
        label: 'Videos',
        extensions: videoExtensions,
        mimeTypes: const <String>['video/*'],
        uniformTypeIdentifiers: _videoTypeIdentifiers,
      );

  /// Extensions Media info inspects: videos, audio, photos and documents.
  static const List<String> inspectableExtensions = <String>[
    ...videoExtensions,
    ...audioExtensions,
    'jpg', 'jpeg', 'png', 'heic', 'heif', 'avif', 'gif', 'tif', 'tiff', 'webp', 'bmp', 'dng',
    'cr2', 'cr3', 'nef', 'arw', 'raf', 'orf', 'rw2',
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'odt', 'ods', 'odp', 'rtf', 'txt', 'md',
    'csv', 'json', 'xml', 'epub', 'pages', 'numbers', 'key',
  ];

  /// Picks one file of any type Media info inspects; null when cancelled. Desktop fallback for
  /// platforms without the native document picker.
  static Future<String?> pickInspectableFile() => pickOpenFile(
        label: 'Videos, audio, photos and documents',
        extensions: inspectableExtensions,
      );

  /// Pick single directory for folder playback / library scanning.
  /// Returns null when cancelled or when [supportsDirectoryPicking] is false.
  static Future<String?> pickDirectory() async {
    if (!supportsDirectoryPicking) return null;
    try {
      return await _filesChannel.invokeMethod<String>('getDirectoryPath');
    } on MissingPluginException {
      return null;
    } on UnimplementedError {
      return null;
    }
  }

  /// Pick subtitle file; null when cancelled or (on iOS) when a non-subtitle file is chosen.
  static Future<String?> pickSubtitleFile() async {
    final path = !kIsWeb && Platform.isIOS
        ? await pickOpenFile(
            label: 'Subtitles',
            uniformTypeIdentifiers: const <String>['public.data'],
          )
        : !kIsWeb && Platform.isAndroid
            ? await pickOpenFile(label: 'Subtitles')
            : await pickOpenFile(label: 'Subtitles', extensions: subtitleExtensions);
    if (path == null) return null;
    if (!kIsWeb && Platform.isIOS) {
      final name = path.toLowerCase();
      if (!subtitleExtensions.any((ext) => name.endsWith('.$ext'))) return null;
    }
    return path;
  }
}
