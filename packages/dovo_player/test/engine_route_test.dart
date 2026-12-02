// The hybrid player's route table: what AVPlayer may try and what goes straight to libmpv.
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('routeFor', () {
    const avFiles = ['mp4', 'MOV', 'm4v', '3gp', '3G2', 'm4a', 'mp3', 'aac', 'wav', 'caf', 'ac3', 'flac', 'aiff'];
    for (final ext in avFiles) {
      test('local .$ext may play on AVPlayer', () {
        expect(routeFor(MediaSource.file('/media/clip.$ext')), EngineRoute.avPlayerIfPlayable);
      });
    }

    const mpvFiles = ['mkv', 'avi', 'webm', 'flv', 'wmv', 'ts', 'ogg', 'dts'];
    for (final ext in mpvFiles) {
      test('local .$ext goes to libmpv', () {
        expect(routeFor(MediaSource.file('/media/clip.$ext')), EngineRoute.mpv);
      });
    }

    test('native engine on: files its readers know ask the native side first; links and other files do not', () {
      const nativeFiles = ['mkv', 'MKV', 'webm', 'ts', 'm2ts', 'MTS', 'avi', 'flv', 'ogv', 'wmv', 'mpg', 'mpeg', 'VOB'];
      for (final ext in [...nativeFiles, 'rm', 'RMVB', 'ra']) {
        expect(routeFor(MediaSource.file('/media/clip.$ext'), nativeEngine: true), EngineRoute.avPlayerIfPlayable,
            reason: ext);
      }
      expect(routeFor(const MediaSource(uri: 'file:///media/a.mkv'), nativeEngine: true), EngineRoute.avPlayerIfPlayable);
      expect(routeFor(MediaSource.network('https://cdn.example/v/clip.mkv?t=1'), nativeEngine: true),
          EngineRoute.avPlayerIfPlayable, reason: 'links read through range requests');
      expect(routeFor(const MediaSource(uri: 'https://cdn.example/v/clip.mkv', httpHeaders: {'Cookie': 'a'}), nativeEngine: true),
          EngineRoute.mpv, reason: 'links with headers stay on libmpv');
      // New readers: MXF, WTV / DVR-MS, raw elementary streams, audio files; the native probe
      // refuses what it can't play yet and libmpv takes it.
      for (final ext in [
        'mxf', 'MXF', 'wtv', 'dvr-ms', 'h264', '264', 'avc', 'hevc', 'h265', '265', 'vvc', '266', 'ivf', 'obu', //
        'y4m', 'm2v', 'mpv', 'vc1', 'rcv', 'h263', '263', 'rm', 'rmvb', 'dv', 'bik', 'bk2', 'smk', 'dts', 'mlp', 'thd', //
        'w64', 'rf64', 'ogg', 'oga', 'opus', 'ra', 'amr', 'awb', 'ape', 'wv', 'tta', //
        'mpc', 'dsf', 'dff', 'at3', 'oma', 'aa3',
      ]) {
        expect(routeFor(MediaSource.file('/media/clip.$ext'), nativeEngine: true), EngineRoute.avPlayerIfPlayable,
            reason: ext);
      }
      for (final ext in ['srt', 'mid', 'txt', 'ram']) {
        expect(routeFor(MediaSource.file('/media/clip.$ext'), nativeEngine: true), EngineRoute.mpv, reason: ext);
      }
      expect(routeFor(MediaSource.file('/media/clip.mkv')), EngineRoute.mpv, reason: 'off by default');
    });

    test('native engine on: discs (an image, index.bdmv, VIDEO_TS.IFO) ask the native side first', () {
      for (final path in ['/media/Movie.iso', '/media/Movie/BDMV/index.bdmv', '/media/Show/VIDEO_TS/VIDEO_TS.IFO']) {
        expect(routeFor(MediaSource.file(path), nativeEngine: true), EngineRoute.avPlayerIfPlayable, reason: path);
        expect(routeFor(MediaSource.file(path)), EngineRoute.mpv, reason: '$path, native engine off');
      }
      expect(discExtensions, {'iso', 'bdmv', 'ifo'});
    });

    test('MP4, MOV, M4V, 3GP / 3G2 and the audio files iOS plays may fall back from AVPlayer to the native engine', () {
      for (final ext in ['mp4', 'm4v', 'MOV', '3gp', '3g2', 'mp3', 'aac', 'ac3', 'eac3', 'wav', 'aiff', 'caf', 'flac']) {
        expect(nativeFallbackFor(MediaSource.file('/media/clip.$ext'), nativeEngine: true), isTrue, reason: ext);
        expect(nativeFallbackFor(MediaSource.file('/media/clip.$ext'), nativeEngine: false), isFalse, reason: ext);
      }
      expect(nativeFallbackFor(MediaSource.file('/media/clip.mkv'), nativeEngine: true), isFalse);
    });

    test('a file without an extension goes to libmpv', () {
      expect(routeFor(MediaSource.file('/media/clip')), EngineRoute.mpv);
      expect(routeFor(MediaSource.file('/media/.mp4')), EngineRoute.mpv);
    });

    test('file:// URLs route by their path', () {
      expect(routeFor(const MediaSource(uri: 'file:///media/a%20b.mp4')), EngineRoute.avPlayerIfPlayable);
      expect(routeFor(const MediaSource(uri: 'file:///media/a.mkv')), EngineRoute.mpv);
    });

    test('http(s) streams route by URL path extension, ignoring query and fragment', () {
      expect(routeFor(MediaSource.network('https://cdn.example/v/clip.MP4?token=1#t=3')), EngineRoute.avPlayerIfPlayable);
      expect(routeFor(MediaSource.network('http://cdn.example/live/index.m3u8')), EngineRoute.avPlayerIfPlayable);
      expect(routeFor(MediaSource.network('https://cdn.example/v/clip.mkv?x=.mp4')), EngineRoute.mpv);
      expect(routeFor(MediaSource.network('https://www.example/watch?v=abc')), EngineRoute.mpv);
    });

    test('RTSP, RTMP and unknown schemes go to libmpv', () {
      expect(routeFor(MediaSource.network('rtsp://cam.local/stream.mp4')), EngineRoute.mpv);
      expect(routeFor(MediaSource.network('rtmp://live.example/app/key.mp4')), EngineRoute.mpv);
      expect(routeFor(MediaSource.network('smb://nas/movies/a.mp4')), EngineRoute.mpv);
      expect(routeFor(MediaSource.network('ytdl://abc')), EngineRoute.mpv);
    });

    test('streams with HTTP headers go to libmpv (AVPlayer gets none)', () {
      expect(
        routeFor(MediaSource.network('https://cdn.example/a.mp4', headers: const {'Authorization': 'x'})),
        EngineRoute.mpv,
      );
    });

    test('a relative path is not a file AVPlayer can open', () {
      expect(routeFor(const MediaSource(uri: 'clip.mp4')), EngineRoute.mpv);
    });
  });

  test('resolveEngine needs both the route and AVFoundation', () {
    expect(resolveEngine(EngineRoute.avPlayerIfPlayable, playable: true), PlaybackEngineKind.avPlayer);
    expect(resolveEngine(EngineRoute.avPlayerIfPlayable, playable: false), PlaybackEngineKind.mpv);
    expect(resolveEngine(EngineRoute.mpv, playable: true), PlaybackEngineKind.mpv);
  });

  test('avPlayerUrlFor makes file:// URLs from paths and keeps URLs', () {
    expect(avPlayerUrlFor(MediaSource.file('/a b/c.mp4')), 'file:///a%20b/c.mp4');
    expect(avPlayerUrlFor(const MediaSource(uri: 'file:///a/c.mp4')), 'file:///a/c.mp4');
    expect(avPlayerUrlFor(MediaSource.network('https://x.example/a.m3u8')), 'https://x.example/a.m3u8');
    expect(avPlayerUrlFor(MediaSource.network('rtsp://x/a.mp4')), isNull);
  });

  test('mediaExtension is lower case and path-only', () {
    expect(mediaExtension(MediaSource.file('/a/B.MOV')), 'mov');
    expect(mediaExtension(MediaSource.network('https://x.example/a.b/c?d.mkv')), isNull);
  });

  test('avGravityFor follows the aspect override', () {
    expect(avGravityFor(VideoTransform.normal), 'aspect');
    expect(avGravityFor(const VideoTransform(aspectOverride: '16:9')), 'fill');
    expect(avGravityFor(const VideoTransform(aspectOverride: '2.35:1')), 'fill');
    expect(avGravityFor(const VideoTransform(aspectOverride: 'nonsense')), 'aspect');
    expect(parseAspectRatio('4:3'), closeTo(4 / 3, 1e-9));
    expect(parseAspectRatio('fill'), isNull);
    expect(parseAspectRatio(null), isNull);
    expect(avGravityFor(const VideoTransform(aspectOverride: 'fill')), 'fill');
    expect(avGravityFor(const VideoTransform(aspectOverride: 'cover')), 'cover');
  });

  group('sidecar subtitles', () {
    test('localPathOf: plain paths and file:// URLs only', () {
      expect(localPathOf(MediaSource.file('/m/a.mp4')), '/m/a.mp4');
      expect(localPathOf(const MediaSource(uri: 'file:///m/a%20b.mp4')), '/m/a b.mp4');
      expect(localPathOf(MediaSource.network('https://cdn.example/a.mp4')), isNull);
      expect(localPathOf(const MediaSource(uri: 'relative/a.mp4')), isNull);
    });

    test("folders: the file's own, then sub-file-paths relative to it or absolute", () {
      expect(sidecarSubtitleDirs('/m/movie.mp4', const ['Subs', '/abs/subs', '']), ['/m', '/m/Subs', '/abs/subs']);
      expect(sidecarSubtitleDirs('/movie.mp4', const ['subs']), ['/', '/subs']);
    });

    test('fuzzy (the default) matches names containing the stem, any case', () {
      expect(isSidecarSubtitle('Movie.mp4', 'movie.srt'), isTrue);
      expect(isSidecarSubtitle('movie.mp4', 'movie.en.SRT'), isTrue);
      expect(isSidecarSubtitle('movie.mp4', 'The movie (forced).ass'), isTrue);
      for (final ext in ['ssa', 'vtt', 'sub']) {
        expect(isSidecarSubtitle('movie.mp4', 'movie.$ext'), isTrue);
      }
      expect(isSidecarSubtitle('movie.mp4', 'other.srt'), isFalse);
      expect(isSidecarSubtitle('movie.mp4', 'movie.txt'), isFalse);
      expect(isSidecarSubtitle('movie.mp4', 'movie.mp4'), isFalse);
    });

    test('exact, all and no follow libmpv\'s sub-auto', () {
      expect(isSidecarSubtitle('movie.mp4', 'movie.en.srt', subAuto: 'exact'), isTrue);
      expect(isSidecarSubtitle('movie.mp4', 'my movie.srt', subAuto: 'exact'), isFalse);
      expect(isSidecarSubtitle('movie.mp4', 'other.srt', subAuto: 'all'), isTrue);
      expect(isSidecarSubtitle('movie.mp4', 'movie.srt', subAuto: 'no'), isFalse);
    });
  });
}
