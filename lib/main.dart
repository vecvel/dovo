// EXTENDED: S2-W (S2 wiring: the Files & Media Home overrides, from
// lib/wiring/files_home_wiring.dart.)
// EXTENDED: S3-W (S3 wiring: Open with Dovo for photos and documents through HOM-21's
// interceptor.)

import 'dart:async';
import 'dart:io' show File;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/data.dart';
import 'package:dovo_video/editor.dart';
import 'package:dovo_render/bridge.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_render/dovo_render.dart'
    show RenderEngine, EngineSignal, MemoryWarningSignal, ThermalSignal;
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ai/transcription.dart'
    show
        DeviceResources,
        ModelDownloaderConfig,
        ModelStorePlatform,
        WhisperDeviceModelStorePlatform,
        WhisperDeviceResources;
import 'package:dovo_video/captions.dart' show TranscriptionService, TranscriptionServiceImpl;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:dovo_ai/speech.dart';
import 'app.dart';
import 'router/app_router.dart'
    show appExportHost, appNavigatorKey, openPrivacyPolicy, openProjects, pushPlayerIfNeeded;
import 'wiring/documents_wiring.dart' show contextInsideOverlay, installIncomingDocumentOpen;
import 'wiring/files_home_wiring.dart' show filesHomeOverrides, openLibraryEntryWith;
import 'wiring/link_save_wiring.dart' show linkSaveOverrides;
import 'wiring/media_rewrap_wiring.dart';
import 'wiring/photo_wiring.dart' show keepRecentColours, photoEditorOverrides;
import 'wiring/player_wiring.dart' show createPlaybackEngine, playerOverrides;
import 'wiring/projects_wiring.dart' show homeProjectsOverrides;
import 'wiring/share_wiring.dart' show wifiShareOverrides;
import 'wiring/storage_wiring.dart' show storageContributorOverrides;

Future<void> main([List<String> args = const []]) async {
  WidgetsFlutterBinding.ensureInitialized();

  IncomingMediaBridge.setLaunchArgs(args);
  await PlatformBridge.initializeWindow();
  if (PlatformBridge.isMobile) await PlayerOrientation.applyAppDefault();

  // The app is dark everywhere; without an AppBar nothing else sets light status bar icons.
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Color(0x00000000),
    statusBarBrightness: Brightness.dark,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: DovoColors.background,
    systemNavigationBarIconBrightness: Brightness.light,
  ));

  final prefs = await SharedPreferences.getInstance();
  final sessionRepo = SessionRepository(prefs);
  final libraryRepo = LibraryRepository(prefs);
  await sessionRepo.migrateMediaIds(libraryRepo.resolveStoredPath);

  // HYB-03: AVPlayer + libmpv on iOS, libmpv elsewhere.
  final engine = createPlaybackEngine();
  await engine.initialize();

  final editorOverrides = await _editorOverrides();
  // Files & Media Home (S2): the library, thumbnails and import.
  final filesHome = await filesHomeOverrides(prefs: prefs);
  // The colours picked last in the photo tools, kept between runs.
  unawaited(keepRecentColours(DovoRecentColors.shared, File('${AppStorage.appDataDirectory.path}/recent_colours.json')));
  // Save to Dovo for direct link videos (LNK-02): the background download plugin on iOS.
  final linkSave = await linkSaveOverrides();
  // Open with Dovo (S3): photos and documents are imported and shown in their viewer; videos,
  // streams and dovo:// links play as before.
  installIncomingDocumentOpen(
    appNavigatorKey,
    openEntry: (context, read, entry) => openLibraryEntryWith(
      context,
      read,
      entry,
      onOpenPlayer: () => pushPlayerIfNeeded(GoRouter.of(context)),
    ),
  );

  runApp(
    ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        dovoOpenPlayerProvider.overrideWithValue(() {
          final ctx = contextInsideOverlay(appNavigatorKey) ?? appNavigatorKey.currentContext;
          if (ctx != null) pushPlayerIfNeeded(GoRouter.of(ctx));
        }),
        ...playerOverrides(),
        sessionRepositoryProvider.overrideWithValue(sessionRepo),
        libraryRepositoryProvider.overrideWithValue(libraryRepo),
        ...editorOverrides,
        // Still Photo Mode (dovo_photo) for the editor's photo intents.
        ...photoEditorOverrides(),
        ...filesHome.overrides,
        ...linkSave,
        // MKV / WebM → MP4 for the editor, Save as MP4 and Save to Photos (native engine).
        ...mediaRewrapOverrides(),
        // Share on Wi-Fi (S11, DOVO_WIFI_SHARE).
        ...wifiShareOverrides(),
      ],
      child: const DovoApp(),
    ),
  );
}

/// The video editor's overrides (ARCH §4.1): on iOS/Android with `DOVO_EDITOR` the app constructs
/// the platform engine, `EditorBootstrap` wires the store, pool, GC and plan compiler, and
/// [editorAppOverrides] adds Auto captions, the flows' hosts and the storage rows (INT-04);
/// everywhere else (desktop, flag off) the editor stays hidden (D-17, D-31).
Future<List<Override>> _editorOverrides() async {
  if (EditorAvailability.platform is! EditorSupported) return EditorBootstrap.unavailable();
  try {
    final roots = await EditorBootstrap.defaultRoots();
    final renderEngine = MobileRenderEngine(config: EditorBootstrap.engineConfigOf(roots));
    final runtime = await EditorBootstrap.createRuntime(engine: renderEngine, roots: roots, prefs: await EditorPrefs.load());
    final captions = EditorAppWiring.autoCaptionsEnabled ? createAutoCaptions(engine: renderEngine, supportDirectory: roots.support) : null;
    if (captions != null) unawaited(captions.service.initialize());
    return editorAppOverrides(runtime, transcription: captions?.service);
  } catch (e) {
    debugPrint('[main] Video editor unavailable: $e');
    return EditorBootstrap.unavailable();
  }
}

/// Every editor override of a wired [runtime]: INT-02's `EditorBootstrap.overridesFor`, then
/// the Auto captions service [transcription] (null when Auto captions are off), the consent view's privacy link, the export host and
/// the Settings › Storage rows including "Speech model" (ARCH §17.10).
List<Override> editorAppOverrides(
  EditorRuntime runtime, {
  TranscriptionService? transcription,
}) =>
    [
      ...EditorBootstrap.overridesFor(runtime, includeStorageContributors: false),
      ...EditorAppWiring.overrides(
        runtime: runtime,
        transcription: transcription,
        onOpenProjects: openProjects,
        onOpenPrivacyPolicy: openPrivacyPolicy,
        exportHost: appExportHost,
      ),
      // The Home's Projects section and tab read the same store (DESIGN_SYSTEM §10.3 #3).
      ...homeProjectsOverrides(),
      // The editor's rows on Settings › Storage.
      ...storageContributorOverrides(),
    ];

/// The Auto captions service of the app (ARCH §16): speech folders under
/// `<supportDirectory>/dovo/speech`, the engine adapters (D-28), and a governor fed by the
/// dovo_ai device channel and the engine's memory and thermal signals. [channel],
/// [storePlatform], [createService] and [downloaderConfig] are test seams.
AutoCaptionsRuntime createAutoCaptions({
  required RenderEngine engine,
  required String supportDirectory,
  WhisperDeviceChannel? channel,
  ModelStorePlatform? storePlatform,
  AutoCaptionsServiceFactory? createService,
  ModelDownloaderConfig? downloaderConfig,
}) {
  final device = channel ?? WhisperDeviceChannel();
  return EditorAppWiring.transcriptionService(
    engine: engine,
    supportDirectory: supportDirectory,
    device: EngineSignalDeviceResources(WhisperDeviceResources(device), engine.signals),
    storePlatform: storePlatform ?? WhisperDeviceModelStorePlatform(device),
    appVersion: dovoAppVersion,
    createService: createService ?? sharedDeviceServiceFactory(supportDirectory: supportDirectory, device: device),
    downloaderConfig: downloaderConfig,
  );
}

/// The production service factory: the whisper runtime opens over the same [device] channel the
/// governor listens to (QA-07 D1), so lifecycle, thermal and memory events reach both.
AutoCaptionsServiceFactory sharedDeviceServiceFactory({
  required String supportDirectory,
  required WhisperDeviceChannel device,
}) {
  return ({required store, required extractor, required governor, required leases}) => TranscriptionServiceImpl(
        supportDirectory: supportDirectory,
        store: store,
        extractor: extractor,
        governor: governor,
        leases: leases,
        openRuntime: () => WhisperRuntime.open(channel: device),
      );
}

/// The governor's [DeviceResources]: [device] (the dovo_ai device channel) with the engine's
/// [signals] merged into its events, so a memory warning or thermal change the engine sees (for
/// example during preview or export) also reaches Auto captions.
final class EngineSignalDeviceResources implements DeviceResources {
  /// Creates the adapter.
  EngineSignalDeviceResources(this.device, this.signals);

  /// The plugin's device facts and events.
  final DeviceResources device;

  /// `RenderEngine.signals`.
  final Stream<EngineSignal> signals;

  Stream<WhisperDeviceEvent>? _events;

  /// The whisper event for an engine signal.
  static WhisperDeviceEvent eventOf(EngineSignal signal) => switch (signal) {
        MemoryWarningSignal() => const MemoryWarning(),
        ThermalSignal(:final level) => ThermalChanged(ThermalLevel.values.byName(level.name)),
      };

  @override
  Future<WhisperDeviceProfile> profile() => device.profile();

  @override
  Future<int?> availableMemory() => device.availableMemory();

  @override
  Future<int?> freeDiskBytes(String path) => device.freeDiskBytes(path);

  @override
  Stream<WhisperDeviceEvent> get events => _events ??= _merge();

  Stream<WhisperDeviceEvent> _merge() {
    late final StreamController<WhisperDeviceEvent> out;
    final subs = <StreamSubscription<Object?>>[];
    out = StreamController<WhisperDeviceEvent>.broadcast(
      onListen: () {
        subs
          ..add(device.events.listen(out.add, onError: (Object _) {}))
          ..add(signals.listen((s) => out.add(eventOf(s)), onError: (Object _) {}));
      },
      onCancel: () async {
        for (final sub in subs) {
          await sub.cancel();
        }
        subs.clear();
      },
    );
    return out.stream;
  }
}
