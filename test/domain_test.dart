import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_domain/dovo_domain.dart';

void main() {
  group('op_domain Model Tests', () {
    test('MediaSource creates local and network sources correctly', () {
      final fileSource = MediaSource.file('/path/to/movie.mkv', title: 'movie.mkv');
      expect(fileSource.isLocalFile, isTrue);
      expect(fileSource.title, 'movie.mkv');

      final netSource = MediaSource.network('https://example.com/live.m3u8');
      expect(netSource.isLocalFile, isFalse);
      expect(netSource.uri, 'https://example.com/live.m3u8');
    });

    test('VideoAdjust immutability and JSON serialization', () {
      const adjust = VideoAdjust(brightness: 10.0, contrast: -5.0, saturation: 20.0);
      final json = adjust.toJson();
      final fromJson = VideoAdjust.fromJson(json);

      expect(fromJson.brightness, 10.0);
      expect(fromJson.contrast, -5.0);
      expect(fromJson.saturation, 20.0);
    });

    test('AudioFilter presets application', () {
      const filter = AudioFilter();
      final rockFilter = filter.applyPreset('Rock');

      expect(rockFilter.equalizerBands[0].gain, 4.5);
      expect(rockFilter.equalizerBands[9].gain, 4.5);
    });

    test('QueueState navigation and mutations', () {
      final items = [
        const MediaRef(id: '1', title: 'Ep 1', pathOrUri: '/1.mkv'),
        const MediaRef(id: '2', title: 'Ep 2', pathOrUri: '/2.mkv'),
        const MediaRef(id: '3', title: 'Ep 3', pathOrUri: '/3.mkv'),
      ];

      final queue = QueueState(items: items, currentIndex: 0);
      expect(queue.hasCurrent, isTrue);
      expect(queue.currentItem?.title, 'Ep 1');
      expect(queue.hasNext, isTrue);
      expect(queue.nextItem?.title, 'Ep 2');
      expect(queue.hasPrevious, isFalse);
    });
  });

  test('track labels prefer resolved language over container site titles and disambiguate duplicates', () {
    expect(const MediaTrack(id: '2', type: TrackType.audio).displayName, 'Audio 2');
    expect(const MediaTrack(id: '3', type: TrackType.subtitle).displayName, 'Subtitle 3');
    expect(const MediaTrack(id: 's6', type: TrackType.subtitle).displayName, 'Subtitle');
    expect(const MediaTrack(id: 'auto', type: TrackType.subtitle).displayName, 'Auto');
    expect(const MediaTrack(id: 'no', type: TrackType.audio).displayName, 'Off');
    expect(const MediaTrack(id: '1', type: TrackType.audio, language: 'eng').displayName, 'ENG');

    const tracks = TrackSelection(
      audioTracks: [
        MediaTrack(id: 'a1', type: TrackType.audio, title: 'HDHub4u.Ag', language: 'hin', languageName: 'Hindi', channelLayout: '5.1'),
        MediaTrack(id: 'a2', type: TrackType.audio, title: 'HDHub4u.Ag', language: 'tam', languageName: 'Tamil', channelLayout: 'Stereo'),
        MediaTrack(id: 'a3', type: TrackType.audio, title: 'Commentary', language: 'hin', languageName: 'Hindi', channelLayout: 'Stereo'),
        MediaTrack(id: 'a4', type: TrackType.audio, title: 'Release', language: 'hin', languageName: 'Hindi', channelLayout: 'Stereo'),
        MediaTrack(id: 'a5', type: TrackType.audio, title: 'Director Audio', language: 'und'),
      ],
      subtitleTracks: [
        MediaTrack(id: 's1', type: TrackType.subtitle, title: 'HDHub4u.Ag', language: 'eng', languageName: 'English'),
        MediaTrack(id: 's2', type: TrackType.subtitle, title: 'HDHub4u.Ag', language: 'eng', languageName: 'English', isForced: true),
        MediaTrack(id: 's3', type: TrackType.subtitle, title: 'Signs & Songs', language: 'mul'),
      ],
    );
    expect(tracks.trackLabel(tracks.audioTracks[0]), 'Hindi · 5.1');
    expect(tracks.trackLabel(tracks.audioTracks[1]), 'Tamil');
    expect(tracks.trackLabel(tracks.audioTracks[2]), 'Hindi · Stereo');
    expect(tracks.trackLabel(tracks.audioTracks[3]), 'Hindi · Stereo 2');
    expect(tracks.trackLabel(tracks.audioTracks[4]), 'Director Audio');
    expect(tracks.trackLabel(tracks.subtitleTracks[0]), 'English');
    expect(tracks.trackLabel(tracks.subtitleTracks[1]), 'English · Forced');
    expect(tracks.trackLabel(tracks.subtitleTracks[2]), 'Signs & Songs');
  });

  test('subtitles use Figtree, including styles saved while the default was Inter', () {
    expect(const SubtitleStyle().fontFamily, 'Figtree');
    final legacy = SubtitleStyle.fromJson({...const SubtitleStyle().toJson(), 'fontFamily': 'Inter'});
    expect(legacy.fontFamily, 'Figtree');
    final custom = SubtitleStyle.fromJson({...const SubtitleStyle().toJson(), 'fontFamily': 'Georgia'});
    expect(custom.fontFamily, 'Georgia');
  });
}
