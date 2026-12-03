// MpvPlaybackEngine's setting helpers: the audio filter chain (built from the one equalizer filter
// every bundled libavfilter has) and libmpv colors.
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player_mpv/dovo_player_mpv.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a flat filter clears the chain', () {
    expect(MpvPlaybackEngine.audioFilterChain(const AudioFilter()), '');
  });

  test('each band that is not flat is one octave-wide equalizer', () {
    final rock = const AudioFilter().applyPreset('Rock');
    final chain = MpvPlaybackEngine.audioFilterChain(rock);
    expect(chain, startsWith('lavfi=[equalizer=f=31:t=o:w=1:g=4.5],lavfi=[equalizer=f=62:t=o:w=1:g=3.5]'));
    // Rock's 250 Hz band is flat: no filter for it.
    expect(chain, isNot(contains('f=250:')));
    expect(chain.split(',').length, 9);
    expect(chain, isNot(contains('superequalizer')));
  });

  test('night mode and loudness only when dynamics are asked for', () {
    const filter = AudioFilter(nightModeDrc: true, loudnessNormalization: true);
    expect(MpvPlaybackEngine.audioFilterChain(filter), 'lavfi=[dynaudnorm],lavfi=[loudnorm=I=-16]');
    expect(MpvPlaybackEngine.audioFilterChain(filter, dynamics: false), '');
  });

  test('colors are #AARRGGBB', () {
    expect(MpvPlaybackEngine.mpvColor(0xFFFFFF00), '#FFFFFF00');
    expect(MpvPlaybackEngine.mpvColor(0x00000000), '#00000000');
    expect(MpvPlaybackEngine.mpvColor(0x80102030), '#80102030');
  });
}
