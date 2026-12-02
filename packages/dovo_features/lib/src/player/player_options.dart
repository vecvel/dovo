// The player's extra options, reached from the Playback (⋯) sheet: loop (off, this video, A–B),
// the sleep timer (end of video, 15, 30 or 60 minutes), playing on in the background, saving the
// current frame as a photo and loading an external subtitle file. Loop and "end of video" reuse the
// queue's repeat-one and stop-after-current, and A–B the engine's loop, so the Queue sheet and
// Settings > Playback stay in step with what is chosen here.

import 'dart:async';
import 'dart:io' show Directory, File;

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../controllers/providers.dart';
import '../library/file_actions/file_action_providers.dart';
import '../library/import/import_providers.dart';
import 'dovo_player_actions.dart';

// ---- Loop

enum PlayerLoopMode { off, one, ab }

/// The loop the player is in: an A–B loop wins over repeat-one.
PlayerLoopMode playerLoopModeOf(PlayerState player, QueueState queue) {
  if (player.abLoop != null) return PlayerLoopMode.ab;
  if (queue.repeatMode == RepeatMode.one) return PlayerLoopMode.one;
  return PlayerLoopMode.off;
}

/// Switches the loop. A–B starts with A at the playhead; B is set from the sheet.
Future<void> setPlayerLoopMode(WidgetRef ref, PlayerLoopMode mode) async {
  final playerCtrl = ref.read(playerControllerProvider.notifier);
  final queueCtrl = ref.read(queueControllerProvider.notifier);
  final queue = ref.read(queueControllerProvider);
  final player = ref.read(playerControllerProvider);
  switch (mode) {
    case PlayerLoopMode.off:
      if (player.abLoop != null) await playerCtrl.setAbLoop(null, null);
      if (queue.repeatMode == RepeatMode.one) queueCtrl.setRepeat(RepeatMode.off);
    case PlayerLoopMode.one:
      if (player.abLoop != null) await playerCtrl.setAbLoop(null, null);
      queueCtrl.setRepeat(RepeatMode.one);
    case PlayerLoopMode.ab:
      if (queue.repeatMode == RepeatMode.one) queueCtrl.setRepeat(RepeatMode.off);
      if (player.abLoop == null) await playerCtrl.setAbLoop(playerCtrl.currentPosition, null);
  }
}

/// Sets B at the playhead (after A); a playhead before A starts the loop over from there.
Future<void> setPlayerLoopB(WidgetRef ref) async {
  final playerCtrl = ref.read(playerControllerProvider.notifier);
  final loop = ref.read(playerControllerProvider).abLoop;
  final at = playerCtrl.currentPosition;
  if (loop == null || at <= loop.a) {
    await playerCtrl.setAbLoop(at, null);
  } else {
    await playerCtrl.setAbLoop(loop.a, at);
  }
}

// ---- Sleep timer

enum SleepTimerKind { off, endOfVideo, minutes }

@immutable
class SleepTimerState {
  const SleepTimerState({this.kind = SleepTimerKind.off, this.minutes = 0, this.endsAt});

  static const SleepTimerState off = SleepTimerState();

  final SleepTimerKind kind;
  final int minutes;
  final DateTime? endsAt;

  bool get isOn => kind != SleepTimerKind.off;

  /// The sheet's choice id: 0 off, -1 end of video, otherwise minutes.
  int get choice => switch (kind) {
        SleepTimerKind.off => 0,
        SleepTimerKind.endOfVideo => -1,
        SleepTimerKind.minutes => minutes,
      };
}

/// The sleep timer's choices: 0 off, -1 end of video, minutes otherwise.
const List<int> sleepTimerChoices = [0, -1, 15, 30, 60];

String sleepTimerChoiceLabel(int choice) => switch (choice) {
      0 => 'Off',
      -1 => 'End',
      _ => '$choice min',
    };

/// "Stops in 12 min" / "Stops at the end of this video", or null when off.
String? sleepTimerStatus(SleepTimerState state, DateTime now) {
  switch (state.kind) {
    case SleepTimerKind.off:
      return null;
    case SleepTimerKind.endOfVideo:
      return 'Stops at the end of this video';
    case SleepTimerKind.minutes:
      final left = state.endsAt!.difference(now);
      final minutes = (left.inSeconds / 60).ceil().clamp(1, 1 << 20);
      return minutes == 1 ? 'Stops in 1 min' : 'Stops in $minutes min';
  }
}

class PlayerSleepTimer extends Notifier<SleepTimerState> {
  PlayerSleepTimer({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  Timer? _timer;

  @override
  SleepTimerState build() {
    ref.listen<bool>(playerControllerProvider.select((s) => s.isEnded), (_, ended) {
      if (ended) videoEnded();
    });
    ref.onDispose(() => _timer?.cancel());
    return SleepTimerState.off;
  }

  bool get isOn => state.isOn;
  bool get isMounted => ref.mounted;

  /// Applies a [sleepTimerChoices] value.
  void choose(int choice) {
    _timer?.cancel();
    _timer = null;
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    if (state.kind == SleepTimerKind.endOfVideo && choice != -1) queueCtrl.setStopAfterCurrent(false);
    if (choice == 0) {
      state = SleepTimerState.off;
    } else if (choice == -1) {
      queueCtrl.setStopAfterCurrent(true);
      state = const SleepTimerState(kind: SleepTimerKind.endOfVideo);
    } else {
      final length = Duration(minutes: choice);
      _timer = Timer(length, _fire);
      state = SleepTimerState(kind: SleepTimerKind.minutes, minutes: choice, endsAt: _clock().add(length));
    }
  }

  void _fire() {
    _timer = null;
    if (!ref.mounted) return;
    state = SleepTimerState.off;
    unawaited(ref.read(playerControllerProvider.notifier).pause());
  }

  /// The video ended while "end of video" was set: the queue stopped there; the timer is done.
  void videoEnded() {
    if (state.kind != SleepTimerKind.endOfVideo) return;
    state = SleepTimerState.off;
  }
}

final playerSleepTimerProvider = NotifierProvider<PlayerSleepTimer, SleepTimerState>(PlayerSleepTimer.new);

// ---- Background playback

const String playerBackgroundAudioKey = 'dovo.player.backgroundAudio';

/// Keeps the sound playing when the app goes to the background, on by default (off: the player pauses).
class PlayerBackgroundAudio extends Notifier<bool> {
  PlayerBackgroundAudio({Future<SharedPreferences> Function()? prefs})
      : _prefs = prefs ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _prefs;
  bool _touched = false;

  @override
  bool build() {
    unawaited(_load());
    return true;
  }

  Future<void> _load() async {
    try {
      // On unless the user turned it off (owner 2026-11-23: leaving the app keeps the sound).
      final saved = (await _prefs()).getBool(playerBackgroundAudioKey) ?? true;
      if (ref.mounted && !_touched) state = saved;
    } on Object {
      // No preferences (a test without mocks): stays on.
    }
  }

  Future<void> set(bool on) async {
    _touched = true;
    state = on;
    try {
      await (await _prefs()).setBool(playerBackgroundAudioKey, on);
    } on Object {
      // Kept for this session.
    }
  }
}

final playerBackgroundAudioProvider = NotifierProvider<PlayerBackgroundAudio, bool>(PlayerBackgroundAudio.new);

// ---- Picture in Picture automatically (HYB-03)

const String playerAutoPipKey = 'dovo.player.autoPip';

/// Starts Picture in Picture by itself when the app goes to the background while a video plays on
/// AVPlayer (iOS hybrid player). On by default; the choice goes to the engine at once and again
/// once the saved one has loaded.
class PlayerAutoPip extends Notifier<bool> {
  PlayerAutoPip({Future<void> Function(bool on)? apply, Future<SharedPreferences> Function()? prefs})
      : _overrideApply = apply,
        _prefs = prefs ?? SharedPreferences.getInstance;

  final Future<void> Function(bool on)? _overrideApply;
  late Future<void> Function(bool on) _apply;
  final Future<SharedPreferences> Function() _prefs;
  bool _touched = false;

  @override
  bool build() {
    _apply = _overrideApply ?? ref.watch(playbackEngineProvider).setAutoPictureInPicture;
    unawaited(_load());
    return true;
  }

  Future<void> _load() async {
    var saved = true;
    try {
      saved = (await _prefs()).getBool(playerAutoPipKey) ?? true;
    } on Object {
      // No preferences (a test without mocks): stays on.
    }
    if (!ref.mounted || _touched) return;
    state = saved;
    await _send(saved);
  }

  Future<void> set(bool on) async {
    _touched = true;
    state = on;
    await _send(on);
    try {
      await (await _prefs()).setBool(playerAutoPipKey, on);
    } on Object {
      // Kept for this session.
    }
  }

  Future<void> _send(bool on) async {
    try {
      await _apply(on);
    } on Object {
      // The engine may be shutting down; the next open uses the engine's own default.
    }
  }
}

final playerAutoPipProvider = NotifierProvider<PlayerAutoPip, bool>(PlayerAutoPip.new);

// ---- Save frame

/// Where "Save frame as photo" puts the picture: the Dovo library when it is open, else Photos.
enum FrameDestination { library, photos }

FrameDestination? playerFrameDestination(WidgetRef ref) {
  if (ref.read(importServiceProvider) != null) return FrameDestination.library;
  final port = ref.read(fileOutPortProvider);
  if (port != null && port.capabilities.canSaveToPhotos) return FrameDestination.photos;
  return null;
}

/// "Clip title 01-23.png" for a frame at [position].
String playerFrameFileName(String? title, Duration position) {
  var base = (title ?? 'Frame').trim();
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  base = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (base.isEmpty) base = 'Frame';
  if (base.length > 60) base = base.substring(0, 60).trim();
  final stamp = formatPlaybackDuration(position).replaceAll(':', '-');
  return '$base $stamp.png';
}

/// Grabs the frame on screen (without subtitles) and saves it as a PNG photo.
Future<bool> savePlayerFrame(BuildContext context, WidgetRef ref) async {
  final destination = playerFrameDestination(ref);
  if (destination == null) return false;
  final playerCtrl = ref.read(playerControllerProvider.notifier);
  final state = ref.read(playerControllerProvider);
  final name = playerFrameFileName(state.currentMediaRef?.title, playerCtrl.currentPosition);
  final bytes = await playerCtrl.captureScreenshot(includeSubtitles: false);
  if (bytes == null || bytes.isEmpty) {
    if (context.mounted) showPlayerToast(context, "Couldn't capture this frame.", kind: DovoToastKind.error);
    return false;
  }
  final dir = await Directory.systemTemp.createTemp('dovo_frame_');
  final file = File('${dir.path}/$name');
  await file.writeAsBytes(bytes, flush: true);
  var saved = false;
  try {
    switch (destination) {
      case FrameDestination.library:
        final imports = ref.read(importServiceProvider)!;
        final item = await imports.result(imports.enqueue(
          ImportSource.file(file.path, displayName: name, mime: 'image/png', sourceHint: SourceHint.player, stagedCopy: true),
          duplicates: DuplicatePolicy.keepBoth,
        ));
        saved = item.state == ImportItemState.done;
        if (context.mounted) {
          showPlayerToast(context, saved ? 'Frame saved to Dovo folders' : "Couldn't save this frame.",
              kind: saved ? DovoToastKind.success : DovoToastKind.error);
        }
      case FrameDestination.photos:
        final port = ref.read(fileOutPortProvider)!;
        final outcome = await port.saveOut([OutFile(path: file.path, displayName: name, mime: 'image/png')], SaveOutTarget.photos);
        saved = outcome.saved > 0;
        if (context.mounted && !outcome.cancelled) {
          showPlayerToast(context, saved ? 'Frame saved to Photos' : "Couldn't save this frame.",
              kind: saved ? DovoToastKind.success : DovoToastKind.error);
        }
    }
  } on Object {
    if (context.mounted) showPlayerToast(context, "Couldn't save this frame.", kind: DovoToastKind.error);
  } finally {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } on Object {
      // The temp folder is swept by the system.
    }
  }
  return saved;
}

// ---- External subtitles

/// Picks a subtitle file (SRT, ASS, SSA, VTT, SUB) and shows it on the playing video.
Future<bool> loadExternalSubtitle(BuildContext context, WidgetRef ref) async {
  final String? path;
  try {
    path = await PlatformBridge.pickSubtitleFile();
  } on Object {
    if (context.mounted) showPlayerToast(context, "Couldn't open the subtitle picker.", kind: DovoToastKind.error);
    return false;
  }
  if (path == null) return false;
  // The subtitles show on the video: no toast.
  await ref.read(playbackEngineProvider).addSubtitleFile(path);
  return true;
}
