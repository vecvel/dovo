// HYB-GATE simulator smoke (temporary; deleted after the gate run). Media come from a temp folder
// passed with --dart-define=HYB_SMOKE_DIR=...; nothing here prints a path (rule 30).
import 'dart:async';
import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_engine/dovo_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// The libmpv video widget creates media_kit's texture, which libmpv's property calls wait for
// (as DovoVideoViewport does in the app).
// ignore: depend_on_referenced_packages
import 'package:media_kit_video/media_kit_video.dart' as mkvid;

const _dir = String.fromEnvironment('HYB_SMOKE_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('hybrid player smoke', (tester) async {
    expect(_dir, isNotEmpty, reason: 'pass --dart-define=HYB_SMOKE_DIR');
    const mp4 = '$_dir/smoke.mp4';
    const mkv = '$_dir/smoke.mkv';
    expect(File(mp4).existsSync(), isTrue, reason: 'the MP4 is readable from the simulator');

    final handle = ValueNotifier<Object?>(null);
    final engine = HybridPlaybackEngine();
    await engine.initialize();
    var last = const PlayerSnapshot();
    final sub = engine.snapshots.listen((s) {
      last = s;
      final c = engine.videoController;
      if (!identical(handle.value, c)) handle.value = c;
    });
    final errors = <PlayerError>[];
    final errSub = engine.errors.listen(errors.add);

    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(
          width: 320,
          height: 180,
          child: ValueListenableBuilder<Object?>(
            valueListenable: handle,
            builder: (_, h, __) => h is AvVideoHandle
                ? AvPlayerSurface(playerId: h.playerId)
                : h is mkvid.VideoController
                    ? mkvid.Video(controller: h, controls: mkvid.NoVideoControls)
                    : const SizedBox.expand(),
          ),
        ),
      ),
    ));

    // The integration binding draws frames only when pumped: keep pumping while an engine call
    // runs, so the video widgets mount (libmpv's property calls wait for media_kit's texture).
    Future<void> pumping(Future<void> call, String what) async {
      var done = false;
      Object? error;
      unawaited(call.then((_) => done = true, onError: (Object e) {
        error = e;
        done = true;
      }));
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (!done) {
        if (DateTime.now().isAfter(end)) fail('$what hung');
        await tester.pump(const Duration(milliseconds: 50));
      }
      if (error != null) fail('$what threw $error');
    }

    Future<void> waitFor(bool Function(PlayerSnapshot) ok, String what, {int seconds = 15}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!ok(last)) {
        if (DateTime.now().millisecondsSinceEpoch % 3000 < 100) {
          // ignore: avoid_print
          print('HYB-SMOKE wait $what: ${last.engineKind} ${last.status} ${last.position.inMilliseconds} ms');
        }
        if (DateTime.now().isAfter(end)) fail('timed out waiting for $what (status ${last.status}, engine ${last.engineKind}, pos ${last.position}, pipPossible ${last.pipPossible}, errors ${errors.map((e) => e.runtimeType).toList()})');
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    // 1. MP4 (H.264 + AAC) opens on AVPlayer, plays and seeks.
    await engine.open(MediaSource.file(mp4));
    handle.value = engine.videoController;
    await tester.pump();
    expect(engine.activeKind, PlaybackEngineKind.avPlayer, reason: 'the MP4 routes to AVPlayer');
    expect(engine.videoController, isA<AvVideoHandle>());
    await engine.play();
    await waitFor((s) => s.engineKind == PlaybackEngineKind.avPlayer && (s.status == PlaybackStatus.playing) && s.position > const Duration(seconds: 1), 'AVPlayer playing');
    expect(last.duration.inSeconds, inInclusiveRange(29, 30));
    await engine.seek(const Duration(seconds: 12), mode: SeekMode.exact);
    await waitFor((s) => s.position >= const Duration(seconds: 12) && s.position < const Duration(seconds: 15), 'the seek to 12 s');
    // ignore: avoid_print
    print('HYB-SMOKE mp4 avPlayer playing, seek ok at ${last.position.inMilliseconds} ms');

    // 2. Picture in Picture starts and stops.
    // Some simulator runtimes report AVPictureInPictureController.isPictureInPictureSupported() NO;
    // then pipPossible must stay false and start / stop must be harmless no-ops.
    final pipEnd = DateTime.now().add(const Duration(seconds: 6));
    while (!last.pipPossible && DateTime.now().isBefore(pipEnd)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    if (last.pipPossible) {
      await engine.startPictureInPicture();
      await waitFor((s) => s.pipActive, 'PiP active', seconds: 10);
      // ignore: avoid_print
      print('HYB-SMOKE pip started');
      await tester.pump(const Duration(seconds: 2));
      await engine.stopPictureInPicture();
      await waitFor((s) => !s.pipActive, 'PiP stopped', seconds: 10);
      // ignore: avoid_print
      print('HYB-SMOKE pip stopped');
    } else {
      await engine.startPictureInPicture();
      await tester.pump(const Duration(seconds: 1));
      expect(last.pipActive, isFalse);
      await engine.stopPictureInPicture();
      await tester.pump(const Duration(milliseconds: 300));
      expect(last.status, PlaybackStatus.playing, reason: 'the no-op PiP calls leave playback alone');
      // ignore: avoid_print
      print('HYB-SMOKE pip unsupported here: pipPossible false, start/stop no-ops, still playing');
    }

    // 3. A libmpv-only feature hands the MP4 over to libmpv at about the same position.
    await engine.seek(const Duration(seconds: 18), mode: SeekMode.exact);
    await waitFor((s) => s.position >= const Duration(seconds: 18), 'the seek to 18 s');
    final before = last.position;
    // ignore: avoid_print
    print('HYB-SMOKE step setDeinterlace(true)');
    await pumping(engine.setDeinterlace(true), 'setDeinterlace(true)');
    // ignore: avoid_print
    print('HYB-SMOKE step setDeinterlace returned (engine ${engine.activeKind})');
    handle.value = engine.videoController;
    await waitFor((s) => s.engineKind == PlaybackEngineKind.mpv && s.duration > Duration.zero && s.position > Duration.zero, 'the handoff to libmpv', seconds: 20);
    expect(engine.activeKind, PlaybackEngineKind.mpv);
    final drift = (last.position - before).abs();
    // ignore: avoid_print
    print('HYB-SMOKE handoff to mpv: before ${before.inMilliseconds} ms, after ${last.position.inMilliseconds} ms, playing ${(last.status == PlaybackStatus.playing)}');
    expect(drift, lessThan(const Duration(seconds: 3)), reason: 'the handoff keeps the position');
    await waitFor((s) => (s.status == PlaybackStatus.playing), 'libmpv playing after the handoff');

    // 4. An MKV opens on libmpv and plays.
    await pumping(engine.setDeinterlace(false), 'setDeinterlace(false)');
    await pumping(engine.open(MediaSource.file(mkv)), 'open MKV');
    handle.value = engine.videoController;
    expect(engine.activeKind, PlaybackEngineKind.mpv, reason: 'the MKV routes to libmpv');
    await pumping(engine.play(), 'play MKV');
    await waitFor((s) => s.engineKind == PlaybackEngineKind.mpv && (s.status == PlaybackStatus.playing) && s.position > const Duration(seconds: 1) && s.duration.inSeconds >= 19, 'libmpv playing the MKV');
    // ignore: avoid_print
    print('HYB-SMOKE mkv on mpv playing at ${last.position.inMilliseconds} ms');

    // 5. The next MP4 goes back to AVPlayer.
    await engine.open(MediaSource.file(mp4));
    handle.value = engine.videoController;
    expect(engine.activeKind, PlaybackEngineKind.avPlayer, reason: 'the next open returns to AVPlayer');
    await engine.play();
    await waitFor((s) => s.engineKind == PlaybackEngineKind.avPlayer && (s.status == PlaybackStatus.playing), 'AVPlayer playing again');
    // ignore: avoid_print
    print('HYB-SMOKE back on avPlayer');
    // libmpv has no audio device on the simulator (known since 1.1, S2-QA); anything else fails.
    final audioMisses = errors.whereType<AudioOutputUnavailable>().length;
    // ignore: avoid_print
    print('HYB-SMOKE libmpv simulator audio-device errors (known): $audioMisses');
    expect(errors.where((e) => e is! AudioOutputUnavailable), isEmpty);

    handle.value = null;
    await tester.pump();
    await sub.cancel();
    await errSub.cancel();
    await engine.dispose();
  });
}
