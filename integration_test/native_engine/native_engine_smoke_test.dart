// Native engine smoke on the iOS simulator (docs/v1.2/player/NATIVE_ENGINE.md, phase 1): the real
// hybrid engine with the native engine on plays local MKVs through Dovo's Matroska reader and
// Apple's renderers. Run with the media folder (generated test files) as a define:
//
//   flutter test integration_test/native_engine/native_engine_smoke_test.dart -d <simulator> \
//     --dart-define=NATIVE_MEDIA_DIR=/path/to/native-media
//
// It holds a few seconds on the picture at each check so screenshots can be taken.
// ignore_for_file: avoid_print


import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_engine/dovo_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _dir = String.fromEnvironment('NATIVE_MEDIA_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('native engine plays local MKVs (H.264/AAC/SRT, HEVC/AC3) and leaves Opus to libmpv', (tester) async {
    expect(_dir, isNotEmpty, reason: 'pass --dart-define=NATIVE_MEDIA_DIR');
    final engine = HybridPlaybackEngine(createMpv: () => MpvPlaybackEngine(), nativeEngine: true);
    await engine.initialize();
    PlayerSnapshot? last;
    final sub = engine.snapshots.listen((s) => last = s);
    final handle = ValueNotifier<int?>(null);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        backgroundColor: Colors.black,
        body: ValueListenableBuilder<int?>(
          valueListenable: handle,
          builder: (context, id, _) => id == null
              ? const SizedBox.expand()
              : Center(child: AspectRatio(aspectRatio: 16 / 9, child: AvPlayerSurface(playerId: id))),
        ),
      ),
    ));

    Future<void> waitFor(bool Function(PlayerSnapshot s) test, String what, {int seconds = 10}) async {
      for (var i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        final s = last;
        if (s != null && test(s)) return;
      }
      fail('timed out waiting for $what (last: ${last?.status} ${last?.position} ${last?.engineKind} ${last?.error})');
    }

    Future<void> hold(String label, {int seconds = 3}) async {
      print('NATIVE_SMOKE hold: $label');
      for (var i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    // 1. H.264 + AAC + SRT.
    await engine.open(MediaSource.file('$_dir/native_h264_aac.mkv'));
    expect(engine.activeKind, PlaybackEngineKind.avPlayer, reason: 'the native engine took the MKV');
    handle.value = (engine.videoController as AvVideoHandle).playerId;
    await engine.play();
    await waitFor((s) => s.status == PlaybackStatus.playing && s.position > const Duration(milliseconds: 1500),
        'H.264 playing');
    final s1 = last!;
    print('NATIVE_SMOKE h264: ${s1.status} pos=${s1.position} dur=${s1.duration} '
        'audio=${s1.tracks.audioTracks.length} subs=${s1.tracks.subtitleTracks.length} sub=${s1.tracks.selectedSubtitleTrackId}');
    expect(s1.duration.inSeconds, inInclusiveRange(29, 30));
    expect(s1.tracks.audioTracks, hasLength(1));
    expect(s1.tracks.subtitleTracks, hasLength(1));
    expect(s1.tracks.selectedSubtitleTrackId, isNotNull, reason: 'the default SRT track shows');
    await waitFor((s) => s.position > const Duration(milliseconds: 2000), 'subtitle one on screen');
    await hold('h264 playing, subtitle one');

    // Position advances at 1x.
    final a = last!.position;
    await hold('1x', seconds: 2);
    final b = last!.position;
    final advanced = (b - a).inMilliseconds;
    print('NATIVE_SMOKE 1x advanced ${advanced}ms in 2s');
    expect(advanced, inInclusiveRange(1500, 2600));

    // Exact seek while playing.
    await engine.seek(const Duration(seconds: 13), mode: SeekMode.exact);
    await waitFor((s) => s.position >= const Duration(seconds: 13) && s.position < const Duration(seconds: 15),
        'seek to 13 s');
    await hold('after seek to 13s (third subtitle)');

    // Pause keeps the position; the snapshot is a PNG of the frame.
    await engine.pause();
    await waitFor((s) => s.status == PlaybackStatus.paused, 'paused');
    final paused = last!.position;
    await hold('paused', seconds: 1);
    expect((last!.position - paused).inMilliseconds.abs(), lessThan(150));
    final png = await engine.screenshot(includeSubtitles: false);
    print('NATIVE_SMOKE snapshot bytes=${png?.length}');
    expect(png, isNotNull);
    expect(png!.length, greaterThan(2000));
    expect(png.sublist(1, 4), [0x50, 0x4E, 0x47], reason: 'PNG signature');

    // 2x speed.
    await engine.setSpeed(2);
    await engine.play();
    await waitFor((s) => s.status == PlaybackStatus.playing, 'playing at 2x');
    final c = last!.position;
    await hold('2x', seconds: 2);
    final fast = (last!.position - c).inMilliseconds;
    print('NATIVE_SMOKE 2x advanced ${fast}ms in 2s');
    expect(fast, greaterThan(3000));
    await engine.setSpeed(1);

    // Subtitles off.
    await engine.setSubtitleTrack(null);
    await waitFor((s) => s.tracks.selectedSubtitleTrackId == null, 'subtitles off');

    // 2. HEVC + two AC3 tracks: switch to the second.
    await engine.open(MediaSource.file('$_dir/native_hevc_ac3.mkv'));
    expect(engine.activeKind, PlaybackEngineKind.avPlayer);
    handle.value = (engine.videoController as AvVideoHandle).playerId;
    await engine.play();
    await waitFor((s) => s.status == PlaybackStatus.playing && s.position > const Duration(seconds: 1), 'HEVC playing');
    final hevc = last!;
    print('NATIVE_SMOKE hevc: audio=${hevc.tracks.audioTracks.map((t) => '${t.id}/${t.language}').toList()} '
        'selected=${hevc.tracks.selectedAudioTrackId}');
    expect(hevc.tracks.audioTracks, hasLength(2));
    final second = hevc.tracks.audioTracks[1].id;
    await engine.setAudioTrack(second);
    await waitFor((s) => s.tracks.selectedAudioTrackId == second && s.status == PlaybackStatus.playing,
        'second audio track');
    await hold('hevc playing, second audio');
    await engine.seek(const Duration(seconds: 28), mode: SeekMode.exact);
    await waitFor((s) => s.status == PlaybackStatus.ended, 'ended', seconds: 8);
    print('NATIVE_SMOKE hevc ended at ${last!.position}');

    // 3. Opus audio: the native probe refuses it, so the hybrid gives the file to libmpv (libmpv
    // itself needs its video view on screen, which this bare page doesn't show).
    final opus = await PigeonAvPlayerHost.instance.canPlay(Uri.file('$_dir/native_h264_opus.mkv').toString());
    print('NATIVE_SMOKE opus playable=${opus.playable} reason=${opus.reason}');
    expect(opus.playable, isFalse);
    final h264 = await PigeonAvPlayerHost.instance.canPlay(Uri.file('$_dir/native_h264_aac.mkv').toString());
    expect(h264.playable, isTrue);

    await sub.cancel();
    await engine.dispose();
    handle.value = null;
    await tester.pump();
    print('NATIVE_SMOKE done');
  });
}
