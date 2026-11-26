// Native engine smoke on the iOS simulator (docs/v1.2/player/NATIVE_ENGINE.md, phase 1, the
// foundation, phase 2 and 2b): the real hybrid engine with the native engine on plays generated
// MKVs through Dovo's Matroska reader and Apple's renderers, and rewraps MKVs into MP4s. Run with
// the media folder as a define and, for the link step, a range-capable server on 127.0.0.1:8765
// serving that folder:
//
//   flutter test integration_test/native_engine/native_engine_smoke_test.dart -d <simulator> \
//     --dart-define=NATIVE_MEDIA_DIR=/path/to/native-media
//
// It holds a few seconds on the picture at each visual check so screenshots can be taken.
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:dovo_player_ios/dovo_player_ios.dart' show RewrapRequest;
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

const _dir = String.fromEnvironment('NATIVE_MEDIA_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('native engine: subtitles, audio decoders, HDR, links and the MP4 rewrap', (tester) async {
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

    Future<void> waitFor(bool Function(PlayerSnapshot s) test, String what, {int seconds = 12}) async {
      for (var i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        final s = last;
        if (s != null && test(s)) return;
      }
      fail('timed out waiting for $what (last: ${last?.status} ${last?.position} ${last?.engineKind} ${last?.error})');
    }

    Future<void> hold(String label, {int seconds = 4}) async {
      print('NATIVE_SMOKE hold: $label');
      for (var i = 0; i < seconds * 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> open(String source, {bool network = false}) async {
      await engine.open(network ? MediaSource.network(source) : MediaSource.file('$_dir/$source'));
      expect(engine.activeKind, PlaybackEngineKind.avPlayer, reason: '$source plays natively');
      handle.value = (engine.videoController as AvVideoHandle).playerId;
    }

    /// Opens [file], shows the picture at [atSeconds] paused, and holds for a screenshot.
    Future<PlayerSnapshot> still(String file, double atSeconds, String label) async {
      await open(file);
      await waitFor((s) => s.duration > Duration.zero, '$file loaded');
      await engine.seek(Duration(milliseconds: (atSeconds * 1000).round()), mode: SeekMode.exact);
      await waitFor((s) => (s.position.inMilliseconds - atSeconds * 1000).abs() < 300, '$file at $atSeconds s');
      await hold(label);
      return last!;
    }

    // 1. SSA/ASS with styles, positions, rotation, a box style, karaoke and an attached font.
    final ass = await still('native_ass.mkv', 3, 'ass styled');
    print('NATIVE_SMOKE ass subs=${ass.tracks.subtitleTracks.map((t) => t.id).toList()} sel=${ass.tracks.selectedSubtitleTrackId}');
    expect(ass.tracks.selectedSubtitleTrackId, isNotNull);

    // 2. PGS picture subtitles.
    final pgs = await still('native_pgs.mkv', 2, 'pgs picture');
    expect(pgs.tracks.selectedSubtitleTrackId, isNotNull, reason: 'the default PGS track shows');

    // 3. A subtitle file next to the video.
    final side = await still('side.mkv', 2, 'sidecar srt');
    final sidecar = side.tracks.subtitleTracks.where((t) => t.id.startsWith('x')).toList();
    print('NATIVE_SMOKE sidecar=${sidecar.map((t) => '${t.id}/${t.title}').toList()} sel=${side.tracks.selectedSubtitleTrackId}');
    expect(sidecar, hasLength(1));
    expect(side.tracks.selectedSubtitleTrackId, sidecar.single.id);

    // 4. FLAC, Opus and ALAC through AudioToolbox, TrueHD through Dovo's own decoder.
    for (final file in ['native_flac.mkv', 'native_opus.mkv', 'native_alac.mkv', 'native_truehd.mkv']) {
      await open(file);
      await engine.play();
      await waitFor((s) => s.status == PlaybackStatus.playing && s.position > const Duration(milliseconds: 1500), '$file playing');
      final a = last!.position;
      await hold('$file audio', seconds: 2);
      final advanced = (last!.position - a).inMilliseconds;
      print('NATIVE_SMOKE $file audio=${last!.tracks.audioTracks.length} advanced=${advanced}ms');
      expect(last!.tracks.audioTracks, hasLength(1));
      expect(advanced, inInclusiveRange(1500, 2700));
    }

    // 5. HDR10 HEVC (10-bit, PQ, mastering display and content light levels).
    await open('native_hdr10.mkv');
    await engine.play();
    await waitFor((s) => s.status == PlaybackStatus.playing && s.position > const Duration(seconds: 1), 'HDR10 playing');
    await hold('hdr10');

    // 6. A link read through range requests: play, seek, 2× speed.
    await open('http://127.0.0.1:8765/native_h264_aac.mkv', network: true);
    await engine.play();
    await waitFor((s) => s.status == PlaybackStatus.playing && s.position > const Duration(seconds: 2), 'link playing');
    await engine.seek(const Duration(seconds: 12), mode: SeekMode.exact);
    await waitFor((s) => s.position >= const Duration(seconds: 12) && s.status == PlaybackStatus.playing, 'link after seek');
    await engine.setSpeed(2);
    final c = last!.position;
    await hold('link 2x', seconds: 2);
    print('NATIVE_SMOKE link 2x advanced ${(last!.position - c).inMilliseconds}ms buffered=${last!.cacheEnd}');
    expect((last!.position - c).inMilliseconds, greaterThan(3000));
    await engine.setSpeed(1);
    await engine.stop();
    handle.value = null;

    // 7. The MP4 rewrap: HEVC + AC3 (audio re-encoded to AAC) and H.264 + AAC (copied).
    final host = PigeonAvPlayerHost.instance;
    final out = await Directory.systemTemp.createTemp('rewrap_smoke_');
    for (final (file, job) in [('native_hevc_ac3.mkv', 'smoke-1'), ('native_h264_aac.mkv', 'smoke-2')]) {
      final target = '${out.path}/${file.replaceAll('.mkv', '.mp4')}';
      var progress = 0.0;
      final r = await host.rewrap(RewrapRequest(jobId: job, inputPath: '$_dir/$file', outputPath: target),
          onProgress: (f) => progress = f);
      final playable = await host.canPlay(Uri.file(target).toString());
      final size = File(target).existsSync() ? File(target).lengthSync() : 0;
      print('NATIVE_SMOKE rewrap $file ok=${r.ok} err=${r.errorCode} ${r.width}x${r.height} '
          'dur=${r.durationMs} progress=$progress size=$size playable=${playable.playable} audio=${playable.hasAudio}');
      expect(r.ok, isTrue);
      expect(playable.playable, isTrue);
      expect(playable.hasAudio, isTrue);
      expect(progress, 1.0);
    }
    await out.delete(recursive: true);

    await sub.cancel();
    await engine.dispose();
    await tester.pump();
    print('NATIVE_SMOKE done');
  });
}
