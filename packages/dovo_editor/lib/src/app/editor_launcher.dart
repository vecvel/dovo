// OWNER: UX-41
// EXTENDED: VED-01 (typed intents: openPhoto, openPhotoBatch, newMontage, openProject; Still Photo
// Mode routing, ARCH v1.2 §6.1, D-130, V2-315)
//
// The player's Edit action (ARCH §17.1, ux.md §4.4, §4.6): `EditorLauncher.openFromPlayer`.
//
//   1. Pause the player. The position comes from the request (the player's last snapshot).
//   2. Device gate (`EditorCapabilities.supported`): below the gate (android_too_old,
//      gles3_missing, insufficient_memory, …) explain why and stop.
//   3. Compatibility pre-check, each step bounded by 300 ms: `File.exists` (content URIs skip it)
//      and `EditorEngine.compatibility`. A missing file shows the player's toast; `NotEditable`
//      shows "This video can't be edited" with platform-specific copy (R7: MKV/WebM/AVI on iOS).
//      A step that doesn't answer in time doesn't block: the import's probe decides later.
//   4. Reuse `findUntouchedProjectFor(path)` (Edit twice never litters Projects) or create one
//      with `create(fromMedia, initialPlayhead: position)`. A direct create shows a
//      non-dismissible "Preparing editor…" after 300 ms. When the import must make a managed copy
//      (e.g. the Android "open with" cache), UX-06's ImportMediaSheet runs it instead: free-space
//      preflight (size + 64 MB) with its refusal copy, copy progress and Cancel, which deletes the
//      created project and with it the partial copy.
//   5. `PlayerHandoff.suspend` (release on `lowMemoryDevice`, else pause).
//   6. Open the editor through the router's callback (INT-04 pushes `/editor/:id?t=<µs>`) at the
//      player's position mapped onto the project's frame grid (below); when
//      that route pops, `PlayerHandoff.resume` restores the player paused at the original
//      position. The orientation owner stack (ScreenOrientationPolicy) restores the player's
//      orientation when the editor releases its `free` owner.
//
// The player's position is a platform time (D-35): AVPlayer/mpv/Media3 report frame k at the
// rational `k/fps` or `round(k·10⁶/fps)`, often truncated to milliseconds (frame 160 at 30 fps
// arrives as 5 333 333 µs or 5 333 000 µs, while its plan start is 5 333 334 µs). The editor
// floors initial playheads onto the grid, so handing the raw value over opened one frame early
// (FIX-UX-41-1). The launcher therefore reads the project's frame rate and hands over
// `timeOfFrame(frameIndexNearest(position))`; if the rate can't be read, the raw value is passed.
// FIX-M9 (QA-02 M-9, s02 on API 29 opened at 0 after a fresh install): the same grid time is also
// written into the project's saved `view.playhead` before the editor opens, on every route (direct
// create, the import job's create for a managed copy, and a reused untouched project), so an open
// that falls back to the saved view state still lands on the player's frame. Debug builds log `at`,
// the grid time and the saved playhead.
//
// `dovo_features` never imports the editor, and the editor sees `dovo_features` only through
// chrome/orientation/storage (ARCH §4.2 rule 7), so the request and the player are ports here:
// the app root adapts `PlayerEditRequest` and `PlayerController.suspendForEditor` /
// `resumeAfterEditor` to [EditorLaunchRequest] and [PlayerHandoff].
//
// 1.2.0 intents (VED-01, ARCH v1.2 §6.1): `openPhoto(EditorMediaRef)` and `openPhotoBatch` open the
// Still Photo Mode screen (`editor/photo/photo_editor_screen.dart`) while `DOVO_PHOTO_EDITOR`
// is on; with the flag off, or when an item is a video, they fall back to the v1.1 behaviour: "Add
// to new project" (a project made from the items, opened in the timeline). `newMontage` (photos and
// videos in chronological order) and `openProject` always open the v1.1 timeline; `openFromPlayer`
// (the player's Edit, "editAtPosition") is unchanged. [EditorLauncher.launch] dispatches an
// [EditorIntent]; [EditorLauncher.modeFor] says which screen an intent opens. Every intent passes
// the same device gate first (stills render through the editor engine too). The app root (INT-105)
// maps Home's photo and media items to [EditorMediaRef]; VED-02's persistent `PhotoSource` is made
// from it once the photo store exists, VED-14's montage builder replaces the plain project create of
// `newMontage`.

import 'dart:async';
import 'dart:io' show Directory, File, FileMode, Platform;

import 'package:dovo_features/media_rewrap.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' show Theme;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_editor_core/model.dart'
    show ContentUriLocator, FileLocator, FrameRate, FromPlayerOrigin, MediaAccessFailure, MediaAccessPort, MediaLocator, MediaOrigin, PickedMedia, ProjectId, ProjectOrigin, TimeUs;
import 'package:dovo_editor_core/ops.dart' show EditSession;
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_engine_api/dovo_editor_engine_api.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../editor/flows/import_media_sheet.dart';
import '../editor/photo/photo_editor_screen.dart' show PhotoEditorScreen;
import '../editor/state/editor_state.dart' show EditorFailure, EditorFailures, ImportFailed;
import 'editor_messages.dart';
import 'editor_providers.dart';
import 'flags_v12.dart';
import 'strings/launcher_strings.dart';

/// What the player hands to the editor (the app root maps `PlayerEditRequest` to this).
///
/// See ARCH §17.1.
@immutable
final class EditorLaunchRequest {
  /// Creates a request.
  const EditorLaunchRequest({required this.pathOrUri, required this.title, required this.position, this.wasPlaying = false});

  /// Local path, `file://` or `content://` URI of the video.
  final String pathOrUri;

  /// The title the player shows (the project name).
  final String title;

  /// The player's last position; the editor opens there.
  final Duration position;

  /// Whether it was playing when Edit was chosen.
  final bool wasPlaying;

  @override
  bool operator ==(Object other) =>
      other is EditorLaunchRequest && other.pathOrUri == pathOrUri && other.title == title && other.position == position && other.wasPlaying == wasPlaying;

  @override
  int get hashCode => Object.hash(pathOrUri, title, position, wasPlaying);

  @override
  String toString() => 'EditorLaunchRequest(${position.inMilliseconds} ms, wasPlaying: $wasPlaying)';
}

/// What an intent item is (VED-01).
///
/// See ARCH v1.2 §6.1.
enum EditorMediaKind {
  /// A still photo.
  photo,

  /// A video.
  video,
}

/// One photo or video handed to the editor by an intent (Home, the photo viewer, a picker). The
/// app root (INT-105) maps the library's items to this; the editor never sees `dovo_features`.
///
/// See ARCH v1.2 §6.1, D-130.
@immutable
final class EditorMediaRef {
  /// Creates a reference.
  const EditorMediaRef({
    required this.pathOrUri,
    required this.displayName,
    this.kind = EditorMediaKind.photo,
    this.origin = MediaOrigin.library,
    this.libraryId,
    this.width,
    this.height,
    this.sizeBytes,
    this.takenAt,
  });

  /// Local path, `file://` or `content://` URI.
  final String pathOrUri;

  /// The name shown to the user (the file name).
  final String displayName;

  /// Photo or video.
  final EditorMediaKind kind;

  /// Where it comes from (drives the v1.1 import policy when it goes into a project).
  final MediaOrigin origin;

  /// The Dovo library entry id, when it is one (VED-02's `library` source ref).
  final String? libraryId;

  /// Pixel width when known (the top bar's size; decoded otherwise).
  final int? width;

  /// Pixel height when known.
  final int? height;

  /// Size in bytes when known.
  final int? sizeBytes;

  /// When it was taken or recorded (montage order).
  final DateTime? takenAt;

  /// Whether this is a still photo.
  bool get isPhoto => kind == EditorMediaKind.photo;

  /// This item as a v1.1 pick for a new project.
  PickedMedia toPick() => PickedMedia(uri: pathOrUri, displayName: displayName, origin: origin, sizeBytes: sizeBytes);

  @override
  bool operator ==(Object other) =>
      other is EditorMediaRef &&
      other.pathOrUri == pathOrUri &&
      other.displayName == displayName &&
      other.kind == kind &&
      other.origin == origin &&
      other.libraryId == libraryId &&
      other.width == width &&
      other.height == height &&
      other.sizeBytes == sizeBytes &&
      other.takenAt == takenAt;

  @override
  int get hashCode => Object.hash(pathOrUri, displayName, kind, origin, libraryId, width, height, sizeBytes, takenAt);

  /// Never includes the name or path (rule 30).
  @override
  String toString() => 'EditorMediaRef(${kind.name}${width == null || height == null ? '' : ', ${width}x$height'})';
}

/// The photo (or photos) open in Still Photo Mode: a batch is navigated one photo at a time.
///
/// See ARCH v1.2 §6.1.
@immutable
final class PhotoEditorSession {
  /// Creates a session on [photos] (not empty) showing [index].
  PhotoEditorSession({required List<EditorMediaRef> photos, this.index = 0})
      : assert(photos.isNotEmpty, 'a photo session needs a photo'),
        assert(index >= 0 && index < photos.length, 'index out of range'),
        photos = List.unmodifiable(photos);

  /// Every photo of the session, in the order given.
  final List<EditorMediaRef> photos;

  /// The photo shown.
  final int index;

  /// The photo shown.
  EditorMediaRef get photo => photos[index];

  /// Whether this is a batch (more than one photo).
  bool get isBatch => photos.length > 1;

  /// This session showing [index].
  PhotoEditorSession at(int index) => PhotoEditorSession(photos: photos, index: index);

  @override
  bool operator ==(Object other) => other is PhotoEditorSession && other.index == index && listEquals(other.photos, photos);

  @override
  int get hashCode => Object.hash(index, Object.hashAll(photos));

  @override
  String toString() => 'PhotoEditorSession(${index + 1} of ${photos.length})';
}

/// A typed request to open the editor (ARCH v1.2 §6.1).
///
/// See ARCH v1.2 §6.1, D-130.
sealed class EditorIntent {
  const EditorIntent();
}

/// Edit one photo: Still Photo Mode.
final class OpenPhotoIntent extends EditorIntent {
  /// Creates the intent.
  const OpenPhotoIntent(this.photo);

  /// The photo.
  final EditorMediaRef photo;
}

/// Edit several photos one after the other: Still Photo Mode with a batch.
final class OpenPhotoBatchIntent extends EditorIntent {
  /// Creates the intent.
  const OpenPhotoBatchIntent(this.photos);

  /// The photos, in the order given.
  final List<EditorMediaRef> photos;
}

/// Make a video from photos and videos (chronological, the timeline).
final class NewMontageIntent extends EditorIntent {
  /// Creates the intent.
  const NewMontageIntent(this.items);

  /// The photos and videos.
  final List<EditorMediaRef> items;
}

/// Open an existing project in the timeline.
final class OpenProjectIntent extends EditorIntent {
  /// Creates the intent.
  const OpenProjectIntent(this.id, {this.at = 0});

  /// The project.
  final ProjectId id;

  /// Playhead on open (µs).
  final TimeUs at;
}

/// The player's Edit at its position (v1.1 `openFromPlayer`).
final class EditAtPositionIntent extends EditorIntent {
  /// Creates the intent.
  const EditAtPositionIntent(this.request, {required this.player});

  /// What the player hands over.
  final EditorLaunchRequest request;

  /// The player.
  final PlayerHandoff player;
}

/// Which screen an intent opens (D-130).
///
/// See ARCH v1.2 §6.1.
enum EditorMode {
  /// Still Photo Mode.
  still,

  /// The v1.1 multi-track timeline.
  timeline,
}

/// Opens the Still Photo Mode screen on [session] and completes when it closes.
///
/// See ARCH v1.2 §6.1.
typedef PhotoEditorOpener = Future<void> Function(PhotoEditorSession session);

/// Copy of the photo and montage intents (VED-01). Never includes names or paths.
///
/// See VED plan §6.1.
abstract final class PhotoLaunchStrings {
  /// Title of the device-gate explanation for photos.
  static const String unsupportedDeviceTitle = "Photo editing isn't available on this device";

  /// Name of a project made by "Make a video" from several items.
  static const String montageName = 'Montage';
}

/// The player, as the launcher sees it (ux.md §4.6). The app root implements it with
/// `PlayerController.pause`, `suspendForEditor(PlayerHandoffMode.pause | release)`,
/// `resumeAfterEditor(token)` and `showPlayerToast`.
///
/// See ARCH §17.1.
abstract interface class PlayerHandoff {
  /// Pauses playback (step 1).
  Future<void> pause();

  /// Steps aside for the editor: pause, or with [release] stop the engine (low-memory devices).
  Future<void> suspend({required bool release});

  /// Restores the player after the editor closed: paused at the original position.
  Future<void> resume();

  /// Shows [message] the way the player shows its own toasts.
  void showToast(String message);
}

/// Opens the editor on [id] with the playhead at [at] (µs) and completes when that route pops.
/// INT-04: `(id, at) => context.push(editorLocation(id, at: at))`.
typedef EditorRouteOpener = Future<void> Function(ProjectId id, TimeUs at);

/// How [EditorLauncher.openFromPlayer] ended.
enum EditorLaunchOutcome {
  /// The editor opened and has closed again.
  opened,

  /// The file is gone (toast shown).
  fileMissing,

  /// The file can't be edited here (explained).
  notEditable,

  /// The device is below the editor gate (explained).
  deviceUnsupported,

  /// The import was cancelled, or refused for lack of space.
  cancelled,

  /// Preparing the project failed (explained).
  failed,

  /// Another launch is still running.
  busy,
}

/// Opens the editor from the player's Edit action (ARCH §17.1).
///
/// See ARCH §17.1, ux.md §4.4, §4.6.
class EditorLauncher {
  /// Creates a launcher. Tests inject [fileExists], [fileSize], [playerOrigin] and the timings.
  EditorLauncher({
    required this.engine,
    required this.repository,
    required this.capabilities,
    required this.spaceCheck,
    this.access,
    Future<bool> Function(String path)? fileExists,
    Future<int?> Function(String path)? fileSize,
    Future<ProjectOrigin> Function(String pathOrUri, String displayName)? playerOrigin,
    this.checkTimeout = const Duration(milliseconds: 300),
    this.preparingDelay = const Duration(milliseconds: 300),
    TargetPlatform? platform,
    bool? photoEditor,
  })  : _fileExists = fileExists ?? _defaultExists,
        _fileSize = fileSize ?? _defaultSize,
        _playerOrigin = playerOrigin,
        _platform = platform,
        _photoEditor = photoEditor;

  /// The engine (compatibility pre-check).
  final EditorEngine engine;

  /// The project store (reuse or create).
  final ProjectRepository repository;

  /// Device capabilities (gate and `lowMemoryDevice`).
  final Future<EditorCapabilities> Function() capabilities;

  /// The free-space preflight and "will this be copied" decision (UX-06).
  final ImportSpaceCheck Function() spaceCheck;

  /// Fingerprints the played file for `FromPlayerOrigin`; null stores a plain Projects origin.
  final MediaAccessPort? access;

  /// Bound of each compatibility step (ARCH §17.1: 300 ms).
  final Duration checkTimeout;

  /// How long creating may take before "Preparing editor…" shows.
  final Duration preparingDelay;

  final Future<bool> Function(String path) _fileExists;
  final Future<int?> Function(String path) _fileSize;
  final Future<ProjectOrigin> Function(String pathOrUri, String displayName)? _playerOrigin;
  final TargetPlatform? _platform;

  /// `DOVO_PHOTO_EDITOR` for this launcher (tests); null reads the effective flag per launch.
  final bool? _photoEditor;

  bool get _photoEditorOn => _photoEditor ?? EditorFlagsV12.photoEditorEnabled;

  bool _running = false;

  /// Whether a launch is running.
  bool get isRunning => _running;

  static Future<bool> _defaultExists(String path) => File(path).exists();

  static Future<int?> _defaultSize(String path) async {
    try {
      return await File(path).length();
    } on Object {
      return null;
    }
  }

  /// A developer trace of the player handoff's steps, on only when the app was launched with
  /// DOVO_ENGINE_TRACE=1 (the engine's trace switch): step names and outcomes, never a path or a
  /// title (rule 30), appended to `dovo-trace.log` in the app's temporary folder (Dart output
  /// doesn't reach the launch console on iOS).
  static final bool _traceOn = Platform.environment['DOVO_ENGINE_TRACE'] == '1';
  static void _trace(String step) {
    if (!_traceOn) return;
    try {
      File('${Directory.systemTemp.path}/dovo-trace.log')
          .writeAsStringSync('${DateTime.now().toIso8601String()} $step\n', mode: FileMode.append, flush: true);
    } on Object {
      // A trace never breaks the launch.
    }
  }

  /// Runs the Edit flow for [request] (see the file header). Never throws; [player] is paused
  /// first and, once the editor opened, resumed when [openEditor] completes.
  Future<EditorLaunchOutcome> openFromPlayer(
    EditorLaunchRequest request,
    BuildContext context, {
    required PlayerHandoff player,
    required EditorRouteOpener openEditor,
  }) async {
    if (_running) {
      _trace('busy: an earlier launch is still running');
      return EditorLaunchOutcome.busy;
    }
    _running = true;
    try {
      final outcome = await _run(request, context, player, openEditor);
      _trace('outcome ${outcome.name}');
      return outcome;
    } on Object catch (e) {
      _trace('threw ${e.runtimeType}');
      debugPrint('[EditorLauncher] Launch failed: ${e.runtimeType}');
      if (context.mounted) await _explainFailure(context, EditorFailures.fromError(e));
      return EditorLaunchOutcome.failed;
    } finally {
      _running = false;
    }
  }

  // ---- 1.2.0 intents (VED-01, ARCH v1.2 §6.1) -------------------------------------------------

  /// Which screen [intent] opens (D-130): Still Photo Mode for photo intents whose items are all
  /// photos while `DOVO_PHOTO_EDITOR` ([photoEditor], default: the effective flag) is on, the
  /// v1.1 timeline for everything else.
  static EditorMode modeFor(EditorIntent intent, {bool? photoEditor}) {
    final on = photoEditor ?? EditorFlagsV12.photoEditorEnabled;
    return switch (intent) {
      OpenPhotoIntent(:final photo) when on && photo.isPhoto => EditorMode.still,
      OpenPhotoBatchIntent(:final photos) when on && photos.isNotEmpty && photos.every((p) => p.isPhoto) => EditorMode.still,
      _ => EditorMode.timeline,
    };
  }

  /// Runs [intent]. [openEditor] opens the v1.1 timeline on a project; [openPhotoEditor] opens
  /// Still Photo Mode (default [pushPhotoEditor] on [context]'s navigator). Never throws.
  Future<EditorLaunchOutcome> launch(
    EditorIntent intent,
    BuildContext context, {
    required EditorRouteOpener openEditor,
    PhotoEditorOpener? openPhotoEditor,
  }) =>
      switch (intent) {
        OpenPhotoIntent(:final photo) => openPhoto(photo, context, openEditor: openEditor, openPhotoEditor: openPhotoEditor),
        OpenPhotoBatchIntent(:final photos) => openPhotoBatch(photos, context, openEditor: openEditor, openPhotoEditor: openPhotoEditor),
        NewMontageIntent(:final items) => newMontage(items, context, openEditor: openEditor),
        OpenProjectIntent(:final id, :final at) => openProject(id, openEditor: openEditor, at: at),
        EditAtPositionIntent(:final request, :final player) => openFromPlayer(request, context, player: player, openEditor: openEditor),
      };

  /// Edits [photo] in Still Photo Mode (ARCH v1.2 §6.1); with `DOVO_PHOTO_EDITOR` off, or for
  /// a video, adds it to a new project and opens the timeline (v1.1). Never throws.
  Future<EditorLaunchOutcome> openPhoto(
    EditorMediaRef photo,
    BuildContext context, {
    required EditorRouteOpener openEditor,
    PhotoEditorOpener? openPhotoEditor,
  }) =>
      openPhotoBatch([photo], context, openEditor: openEditor, openPhotoEditor: openPhotoEditor);

  /// Edits [photos] one after the other in Still Photo Mode; with `DOVO_PHOTO_EDITOR` off, or
  /// when an item is a video, adds them all to one new project and opens the timeline (v1.1). An
  /// empty list does nothing ([EditorLaunchOutcome.cancelled]). Never throws.
  Future<EditorLaunchOutcome> openPhotoBatch(
    List<EditorMediaRef> photos,
    BuildContext context, {
    required EditorRouteOpener openEditor,
    PhotoEditorOpener? openPhotoEditor,
  }) =>
      _guarded(context, () async {
        if (photos.isEmpty) return EditorLaunchOutcome.cancelled;
        final still = modeFor(OpenPhotoBatchIntent(photos), photoEditor: _photoEditorOn) == EditorMode.still;
        final caps = await _deviceGate(context, photos: still);
        if (caps == null) return EditorLaunchOutcome.deviceUnsupported;
        if (!context.mounted) return EditorLaunchOutcome.cancelled;
        if (still) {
          final session = PhotoEditorSession(photos: photos);
          if (kDebugMode) debugPrint('[EditorLauncher] Still Photo Mode: ${photos.length} photo(s)');
          final PhotoEditorOpener opener = openPhotoEditor ?? (s) => pushPhotoEditor(context, s);
          await opener(session);
          return EditorLaunchOutcome.opened;
        }
        return _createAndOpen(
          context,
          items: photos,
          name: projectNameFor(photos.length == 1 ? baseNameOf(photos.first.displayName) : PhotoLaunchStrings.montageName),
          openEditor: openEditor,
        );
      });

  /// Makes a video from [items] (photos and videos, ARCH v1.2 §6.1): a new project with the items
  /// in chronological order (items without a date keep their place after the dated ones), opened
  /// in the v1.1 timeline. An empty list does nothing. Never throws.
  Future<EditorLaunchOutcome> newMontage(List<EditorMediaRef> items, BuildContext context, {required EditorRouteOpener openEditor}) =>
      _guarded(context, () async {
        if (items.isEmpty) return EditorLaunchOutcome.cancelled;
        final caps = await _deviceGate(context, photos: false);
        if (caps == null) return EditorLaunchOutcome.deviceUnsupported;
        if (!context.mounted) return EditorLaunchOutcome.cancelled;
        return _createAndOpen(context, items: montageOrder(items), name: PhotoLaunchStrings.montageName, openEditor: openEditor);
      });

  /// Opens project [id] in the v1.1 timeline at [at] (µs) and completes when it closes.
  Future<EditorLaunchOutcome> openProject(ProjectId id, {required EditorRouteOpener openEditor, TimeUs at = 0}) async {
    if (_running) return EditorLaunchOutcome.busy;
    _running = true;
    try {
      await openEditor(id, at < 0 ? 0 : at);
      return EditorLaunchOutcome.opened;
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Opening a project failed: ${e.runtimeType}');
      return EditorLaunchOutcome.failed;
    } finally {
      _running = false;
    }
  }

  /// Pushes Still Photo Mode on [session] over [context]'s navigator, with the providers of
  /// [context]'s container, and completes when it pops.
  static Future<void> pushPhotoEditor(BuildContext context, PhotoEditorSession session) => Navigator.of(context).push<void>(
        PhotoEditorScreen.route(container: ProviderScope.containerOf(context, listen: false), session: session),
      );

  /// [items] in montage order: dated items by date (stable), then undated ones in their order.
  static List<EditorMediaRef> montageOrder(List<EditorMediaRef> items) {
    final dated = [
      for (var i = 0; i < items.length; i++)
        if (items[i].takenAt != null) (i, items[i]),
    ]..sort((a, b) {
        final c = a.$2.takenAt!.compareTo(b.$2.takenAt!);
        return c != 0 ? c : a.$1.compareTo(b.$1);
      });
    return [for (final d in dated) d.$2, for (final item in items) if (item.takenAt == null) item];
  }

  /// [displayName] without its extension ("IMG_4210.HEIC" → "IMG_4210").
  static String baseNameOf(String displayName) {
    final name = displayName.trim();
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  Future<EditorLaunchOutcome> _guarded(BuildContext context, Future<EditorLaunchOutcome> Function() body) async {
    if (_running) return EditorLaunchOutcome.busy;
    _running = true;
    try {
      return await body();
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Launch failed: ${e.runtimeType}');
      if (context.mounted) await _explainFailure(context, EditorFailures.fromError(e));
      return EditorLaunchOutcome.failed;
    } finally {
      _running = false;
    }
  }

  /// The device gate of the 1.2.0 intents: the capabilities, or null after explaining why the
  /// editor can't run here ([photos] picks the photo title).
  Future<EditorCapabilities?> _deviceGate(BuildContext context, {required bool photos}) async {
    EditorCapabilities? caps;
    try {
      caps = await capabilities();
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Capabilities failed: ${e.runtimeType}');
    }
    if (caps != null && caps.supported) return caps;
    final reason = caps?.unsupportedReason ?? UnsupportedReasons.engineNotAvailable;
    if (context.mounted) {
      await _explain(
        context,
        title: photos ? PhotoLaunchStrings.unsupportedDeviceTitle : LauncherStrings.unsupportedDeviceTitle,
        message: LauncherStrings.unsupportedDeviceMessage(reason),
      );
    }
    return null;
  }

  /// "Add to new project" (v1.1): a project made from [items], opened in the timeline. Items that
  /// need a managed copy go through UX-06's import sheet (progress, free-space refusal, Cancel).
  Future<EditorLaunchOutcome> _createAndOpen(
    BuildContext context, {
    required List<EditorMediaRef> items,
    required String name,
    required EditorRouteOpener openEditor,
  }) async {
    final picks = [for (final item in items) item.toPick()];
    var copies = false;
    try {
      final check = spaceCheck();
      for (final pick in picks) {
        if (await check.needsCopy(pick)) {
          copies = true;
          break;
        }
      }
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Copy decision failed: ${e.runtimeType}');
    }
    if (!context.mounted) return EditorLaunchOutcome.cancelled;
    final spec = FromMediaProjectSpec(picks: picks, name: name);
    final ProjectId id;
    if (copies) {
      final result = await showImportMediaSheet(
        context,
        picks: picks,
        job: createProjectImportJob(repository: repository, spec: spec),
        title: LauncherStrings.copyTitle,
      );
      final created = result?.projectId;
      if (created == null) {
        final cancelled = result == null || result.job == null || (result.job?.cancelled ?? false);
        return cancelled ? EditorLaunchOutcome.cancelled : EditorLaunchOutcome.failed;
      }
      id = created;
    } else {
      final prepared = await _withPreparing(context, () async => (await repository.create(spec), 0));
      switch (prepared) {
        case _Prepared(:final value):
          id = value.$1;
        case _PrepareFailed(:final error):
          if (context.mounted) await _explainFailure(context, _failureOf(error));
          return EditorLaunchOutcome.failed;
      }
    }
    if (kDebugMode) debugPrint('[EditorLauncher] New project from ${picks.length} item(s); opening the timeline');
    if (!context.mounted) return EditorLaunchOutcome.cancelled;
    await openEditor(id, 0);
    return EditorLaunchOutcome.opened;
  }

  Future<EditorLaunchOutcome> _run(EditorLaunchRequest request, BuildContext context, PlayerHandoff player, EditorRouteOpener openEditor) async {
    final platform = _platform ?? Theme.of(context).platform;
    // 1. Pause.
    _trace('start');
    await _quietly(player.pause);
    final fileName = _fileNameOf(request);

    // 2. Device gate.
    EditorCapabilities? caps;
    try {
      caps = await capabilities();
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Capabilities failed: ${e.runtimeType}');
    }
    _trace('capabilities supported=${caps?.supported} lowMemory=${caps?.lowMemoryDevice}');
    if (caps == null || !caps.supported) {
      final reason = caps?.unsupportedReason ?? UnsupportedReasons.engineNotAvailable;
      if (context.mounted) {
        await _explain(context, title: LauncherStrings.unsupportedDeviceTitle, message: LauncherStrings.unsupportedDeviceMessage(reason));
      }
      return EditorLaunchOutcome.deviceUnsupported;
    }

    // 3. Compatibility pre-check (≤ 300 ms each).
    final path = ImportPolicy.pathOf(request.pathOrUri);
    final isContent = request.pathOrUri.startsWith('content://');
    if (!isContent) {
      final exists = path == null ? false : await _bounded(_fileExists(path), fallback: true);
      if (!exists) {
        if (context.mounted) player.showToast(LauncherStrings.missing);
        return EditorLaunchOutcome.fileMissing;
      }
    }
    final compat = await _bounded<EditCompatibility>(engine.compatibility(request.pathOrUri), fallback: const Editable());
    // An MKV, WebM, TS, AVI or FLV the app can rewrap into an MP4 goes through the import sheet,
    // which converts it.
    if (!context.mounted) return EditorLaunchOutcome.cancelled;
    final rewrap = ProviderScope.containerOf(context, listen: false).read(mediaRewrapPortProvider);
    final converts = compat is NotEditable &&
        compat.code == EditCompatibilityCodes.containerUnsupportedIos &&
        path != null &&
        (rewrap?.handles(path) ?? false);
    _trace('compatibility ${compat is NotEditable ? compat.code : 'editable'} converts=$converts rewrapPort=${rewrap != null}');
    if (compat case NotEditable(:final code) when !converts) {
      if (code == EditCompatibilityCodes.notFound) {
        if (context.mounted) player.showToast(LauncherStrings.missing);
        return EditorLaunchOutcome.fileMissing;
      }
      if (context.mounted) {
        await _explain(
          context,
          title: LauncherStrings.notEditableTitle,
          message: LauncherStrings.notEditableMessage(code, platform: platform, fileName: fileName),
        );
      }
      return EditorLaunchOutcome.notEditable;
    }
    if (!context.mounted) return EditorLaunchOutcome.cancelled;

    // 4. Reuse or create.
    final at = request.position.isNegative ? 0 : request.position.inMicroseconds;
    final pick = PickedMedia(
      uri: request.pathOrUri,
      displayName: fileName,
      origin: MediaOrigin.player,
      sizeBytes: path == null ? null : await _fileSize(path),
    );
    var copies = converts;
    if (!copies) {
      try {
        copies = await spaceCheck().needsCopy(pick);
      } on Object catch (e) {
        debugPrint('[EditorLauncher] Copy decision failed: ${e.runtimeType}');
      }
    }
    if (!context.mounted) return EditorLaunchOutcome.cancelled;

    final ProjectId id;
    TimeUs? gridAt;
    if (copies) {
      final reused = await repository.findUntouchedProjectFor(request.pathOrUri);
      _trace('copy route, reusing=${reused != null}');
      if (reused != null) {
        if (kDebugMode) debugPrint('[EditorLauncher] Handoff: reusing an untouched project (copy route), at $at us');
        id = reused;
      } else {
        if (!context.mounted) return EditorLaunchOutcome.cancelled;
        final spec = await _specFor(request, pick, at);
        if (!context.mounted) return EditorLaunchOutcome.cancelled;
        _trace('showing the import sheet');
        if (kDebugMode) debugPrint('[EditorLauncher] Handoff: creating a project through the import job (copy route), at $at us');
        final result = await showImportMediaSheet(
          context,
          picks: [pick],
          job: createProjectImportJob(repository: repository, spec: spec),
          title: LauncherStrings.copyTitle,
        );
        final created = result?.projectId;
        _trace('import sheet closed: project=${created != null} job=${result?.job != null} cancelled=${result?.job?.cancelled}');
        if (created == null) {
          final cancelled = result == null || result.job == null || (result.job?.cancelled ?? false);
          return cancelled ? EditorLaunchOutcome.cancelled : EditorLaunchOutcome.failed;
        }
        id = created;
      }
    } else {
      final prepared = await _withPreparing(context, () async {
        final reused = await repository.findUntouchedProjectFor(request.pathOrUri);
        if (kDebugMode) debugPrint('[EditorLauncher] Handoff: ${reused == null ? 'creating a project' : 'reusing an untouched project'}, at $at us');
        final made = reused ?? await repository.create(await _specFor(request, pick, at));
        return (made, await _gridTimeOf(made, at));
      });
      switch (prepared) {
        case _Prepared(:final value):
          (id, gridAt) = value;
        case _PrepareFailed(:final error):
          if (context.mounted) await _explainFailure(context, _failureOf(error));
          return EditorLaunchOutcome.failed;
      }
    }

    final openAt = gridAt ?? await _gridTimeOf(id, at);
    if (kDebugMode) debugPrint('[EditorLauncher] Handoff: opening the editor at $openAt us');
    if (!context.mounted) return EditorLaunchOutcome.cancelled;

    // 5. Hand the decoders over.
    await _quietly(() => player.suspend(release: caps!.lowMemoryDevice));

    // 6. Open the editor; restore the player when it closes.
    _trace('opening the editor');
    try {
      await openEditor(id, openAt);
    } finally {
      await _quietly(player.resume);
    }
    return EditorLaunchOutcome.opened;
  }

  /// [position] (a platform time, µs) on the frame grid of project [id]: the start of the nearest
  /// frame (D-35), or [position] unchanged when the project's rate can't be read.
  ///
  /// FIX-M9 (QA-02 M-9): the project itself is left on that frame too. A new project's store
  /// floors `initialPlayhead` onto the grid (one frame early for a platform time) and a reused
  /// untouched project keeps the playhead it was last closed on (0 for one never moved), so any
  /// open that does not get the route's `t` (or falls back to the saved view state) started
  /// elsewhere. When the saved `view.playhead` differs, it is set to the grid time (clamped to a
  /// non-empty project's end) and saved before the editor opens; read-only projects and projects with a pending
  /// recovery are left alone. Logs `at`, the grid time and the saved playhead (debug only).
  Future<TimeUs> _gridTimeOf(ProjectId id, TimeUs position) async {
    final LoadedProject loaded;
    try {
      loaded = await repository.open(id);
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Frame rate unavailable: ${e.runtimeType}; opening at $position us');
      return position;
    }
    try {
      final project = loaded.project;
      final rate = project.timeline.settings.frameRate;
      final at = gridTimeFor(position, rate);
      final saved = project.view.playhead;
      // Past the end the editor clamps on open; an empty (or not yet measured) project keeps it.
      final end = project.duration > 0 ? rate.quantize(project.duration) : null;
      final target = end != null && at > end ? end : at;
      if (kDebugMode) {
        debugPrint('[EditorLauncher] Handoff: at $position us -> frame ${rate.frameIndexOf(at)} ($at us); '
            'saved view.playhead $saved us; duration ${project.duration} us');
      }
      if (saved != target && !loaded.readOnly && loaded.pendingRecovery == null) {
        final session = EditSession(project)..updateView((v) => v.copyWith(playhead: target));
        try {
          await repository.save(session, reason: SaveReason.manual);
          if (kDebugMode) debugPrint('[EditorLauncher] Handoff: view.playhead $saved us -> $target us');
        } on Object catch (e) {
          debugPrint('[EditorLauncher] Saving the handoff playhead failed: ${e.runtimeType}');
        }
      }
      return at;
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Frame rate unavailable: ${e.runtimeType}; opening at $position us');
      return position;
    } finally {
      await _quietly(() => repository.close(id));
    }
  }

  /// The plan-grid time the editor opens at for the player's [position] (a platform time, µs) in
  /// a project at [rate]: `timeOfFrame(frameIndexNearest(position))` (D-35, FIX-UX-41-1).
  static TimeUs gridTimeFor(TimeUs position, FrameRate rate) =>
      position <= 0 ? 0 : rate.timeOfFrame(rate.frameIndexNearest(position));

  Future<FromMediaProjectSpec> _specFor(EditorLaunchRequest request, PickedMedia pick, TimeUs at) async {
    final origin = await _originOf(request.pathOrUri, pick.displayName);
    return FromMediaProjectSpec(picks: [pick], name: projectNameFor(request.title), initialPlayhead: at, origin: origin);
  }

  Future<ProjectOrigin> _originOf(String pathOrUri, String displayName) async {
    final custom = _playerOrigin;
    if (custom != null) return custom(pathOrUri, displayName);
    final port = access;
    if (port == null) return ProjectOrigin.projects;
    final MediaLocator locator;
    if (pathOrUri.startsWith('content://')) {
      locator = ContentUriLocator(pathOrUri);
    } else {
      final path = ImportPolicy.pathOf(pathOrUri);
      if (path == null) return ProjectOrigin.projects;
      locator = FileLocator(path);
    }
    try {
      final stat = await port.stat(locator);
      if (stat == null) return ProjectOrigin.projects;
      final hash = await port.quickHash(locator);
      return FromPlayerOrigin(quickHash: hash, sizeBytes: stat.sizeBytes, displayName: displayName);
    } on MediaAccessFailure {
      return ProjectOrigin.projects;
    }
  }

  /// The project name for a player title: trimmed, at most 80 characters, never empty.
  static String projectNameFor(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return 'Untitled project';
    final chars = trimmed.characters;
    return chars.length <= 80 ? trimmed : chars.take(80).toString().trim();
  }

  static String _fileNameOf(EditorLaunchRequest request) {
    final path = ImportPolicy.pathOf(request.pathOrUri);
    if (path != null) {
      final slash = path.lastIndexOf('/');
      final name = slash < 0 ? path : path.substring(slash + 1);
      if (name.isNotEmpty) return name;
    }
    return request.title.trim().isEmpty ? 'Video' : request.title.trim();
  }

  Future<T> _bounded<T>(Future<T> future, {required T fallback}) async {
    try {
      return await future.timeout(checkTimeout);
    } on TimeoutException {
      future.ignore();
      return fallback;
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Pre-check failed: ${e.runtimeType}');
      return fallback;
    }
  }

  static Future<void> _quietly(Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (e) {
      debugPrint('[EditorLauncher] Player handoff step failed: ${e.runtimeType}');
    }
  }

  /// Runs [work]; when it takes longer than [preparingDelay], a non-dismissible "Preparing
  /// editor…" shows until it ends (and is closed before this returns).
  Future<_PrepareResult> _withPreparing(BuildContext context, Future<(ProjectId, TimeUs)> Function() work) async {
    final done = ValueNotifier<bool>(false);
    Future<void>? shown;
    final timer = Timer(preparingDelay, () {
      if (!context.mounted || done.value) return;
      shown = showDovoDialog<void>(
        context,
        barrierDismissible: false,
        builder: (_) => _PreparingView(done: done),
      );
    });
    _PrepareResult result;
    try {
      result = _Prepared(await work());
    } on Object catch (e) {
      result = _PrepareFailed(e);
    } finally {
      timer.cancel();
      done.value = true;
    }
    await shown;
    done.dispose();
    return result;
  }

  static EditorFailure _failureOf(Object error) => switch (error) {
        ProjectCreateFailure(:final outcomes) => ImportFailed(
            outcomes.whereType<ImportRejected>().map((r) => r.reason).firstOrNull ?? 'unsupported',
          ),
        _ => EditorFailures.fromError(error),
      };

  Future<void> _explainFailure(BuildContext context, EditorFailure failure) {
    final message = EditorMessages.forFailure(failure);
    return _explain(
      context,
      title: LauncherStrings.failedTitle,
      message: message.detail == null ? message.title : '${message.title} ${message.detail}',
    );
  }

  static Future<void> _explain(BuildContext context, {required String title, required String message}) => showDovoDialog<void>(
        context,
        builder: (dialogContext) => DovoDialog(
          icon: DovoIcons.project,
          title: title,
          message: message,
          actions: [
            DovoButton.primary(label: LauncherStrings.ok, onPressed: () => Navigator.of(dialogContext).pop()),
          ],
        ),
      );
}

sealed class _PrepareResult {
  const _PrepareResult();
}

final class _Prepared extends _PrepareResult {
  const _Prepared(this.value);
  final (ProjectId, TimeUs) value;
}

final class _PrepareFailed extends _PrepareResult {
  const _PrepareFailed(this.error);
  final Object error;
}

/// The non-dismissible "Preparing editor…" wait; closes itself once [done] turns true.
class _PreparingView extends StatefulWidget {
  const _PreparingView({required this.done});

  final ValueListenable<bool> done;

  @override
  State<_PreparingView> createState() => _PreparingViewState();
}

class _PreparingViewState extends State<_PreparingView> {
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    widget.done.addListener(_onDone);
    _onDone();
  }

  @override
  void dispose() {
    widget.done.removeListener(_onDone);
    super.dispose();
  }

  void _onDone() {
    if (!widget.done.value || _closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Semantics(
        liveRegion: true,
        child: DovoDialog(
          key: const ValueKey('editor-launcher-preparing'),
          content: Row(
            children: [
              const DovoSpinner(size: 24),
              const SizedBox(width: DovoSpacing.md),
              Expanded(
                child: Text(
                  LauncherStrings.preparing,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: DovoTextStyles.body,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The launcher the router uses: `ref.read(editorLauncherProvider).openFromPlayer(r, context,
/// player: …, openEditor: …)`.
///
/// See ARCH §17.1.
final editorLauncherProvider = Provider<EditorLauncher>((ref) {
  final repository = ref.watch(projectRepositoryProvider);
  final pool = ref.watch(mediaPoolServiceProvider);
  return EditorLauncher(
    engine: ref.watch(editorEngineProvider),
    repository: repository,
    capabilities: () => ref.read(editorCapabilitiesProvider.future),
    spaceCheck: () => ref.read(importSpaceCheckProvider),
    access: switch ((pool, repository)) {
      (final FileMediaPoolService p, _) => p.access,
      (_, final FileProjectRepository r) => r.access,
      _ => null,
    },
  );
}, name: 'editorLauncherProvider');
