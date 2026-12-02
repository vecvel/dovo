// Files whose only video (or audio) track is marked forced get none selected by mpv's automatic
// selection; the engine selects the first real one after loading (cover art never counts).
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeMpv {
  _FakeMpv(this.tracks);

  final List<Map<String, String>> tracks;
  final Map<String, String> set = {};

  Future<String> getProperty(String name) async {
    if (name == 'track-list/count') return '${tracks.length}';
    final m = RegExp(r'^track-list/(\d+)/(\w+)$').firstMatch(name);
    if (m != null) return tracks[int.parse(m[1]!)][m[2]!] ?? 'no';
    return '';
  }

  Future<void> setProperty(String name, String value) async => set[name] = value;
}

Map<String, String> _t(String type, String id, {bool selected = false, bool albumart = false}) =>
    {'type': type, 'id': id, 'selected': selected ? 'yes' : 'no', 'albumart': albumart ? 'yes' : 'no'};

void main() {
  test('forced-only video and audio: the first real tracks are selected, cover art skipped', () async {
    final mpv = _FakeMpv([_t('video', '2', albumart: true), _t('video', '1'), _t('audio', '1'), _t('sub', '1')]);
    await selectUnselectedTracks(mpv);
    expect(mpv.set, {'vid': '1', 'aid': '1'});
  });

  test('already selected tracks are left alone; audio can be skipped (thumbnails)', () async {
    final mpv = _FakeMpv([_t('video', '1', selected: true), _t('audio', '1'), _t('audio', '2', selected: true)]);
    await selectUnselectedTracks(mpv);
    expect(mpv.set, isEmpty);

    final thumbs = _FakeMpv([_t('video', '1'), _t('audio', '1')]);
    await selectUnselectedTracks(thumbs, audio: false);
    expect(thumbs.set, {'vid': '1'});
  });

  test('an audio file with only cover art gets no video track', () async {
    final mpv = _FakeMpv([_t('video', '1', albumart: true), _t('audio', '1', selected: true)]);
    await selectUnselectedTracks(mpv);
    expect(mpv.set, isEmpty);
  });
}
