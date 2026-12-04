// OWNER: AIS-12
//
// AIS-12 acceptance: placement for top/middle/bottom/custom/x with the 0.06 safe margins
// (`cueAnchorOf`); a cue without placement is placed exactly as v1's `cueCenter`.

import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

import 'support.dart';

const _canvas = Size2(1920, 1080);
const _sprite = Size2(400, 100);
const _m = subtitleSafeMargin;

CueAnchor _at(CuePlacement? p, {SubtitleTrackData track = const SubtitleTrackData(), Size2 sprite = _sprite, Size2 canvas = _canvas}) =>
    cueAnchorOf(cueOf('Hi', placement: p), track, sprite, canvas);

void main() {
  test('no placement: v1 cueCenter for every track position, track alignment', () {
    for (final pos in const [SubtitlePosition.bottom, SubtitlePosition.top, CustomSubtitlePosition(0.3)]) {
      final track = SubtitleTrackData(position: pos, style: const SubtitleStyle(align: TextAlignH.left));
      final a = _at(null, track: track);
      expect(a.center, cueCenter(_sprite, pos, _canvas));
      expect(a.align, TextAlignH.left);
    }
    expect(_at(const CuePlacement()).center, cueCenter(_sprite, SubtitlePosition.bottom, _canvas));
  });

  test('bottom keeps the bottom edge 6% of the height above the canvas bottom', () {
    final a = _at(const CuePlacement(vertical: SubtitlePosition.bottom), track: const SubtitleTrackData(position: SubtitlePosition.top));
    expect(a.center.dy + _sprite.height / 2, closeTo(1080 * (1 - _m), 1e-9));
    expect(a.center.dx, 960);
  });

  test('top keeps the top edge 6% of the height below the canvas top', () {
    final a = _at(const CuePlacement(vertical: SubtitlePosition.top));
    expect(a.center.dy - _sprite.height / 2, closeTo(1080 * _m, 1e-9));
  });

  test('middle is custom(0.5), custom(y) centres at y·H', () {
    expect(_at(const CuePlacement(vertical: CustomSubtitlePosition(0.5))).center, const Offset2(960, 540));
    expect(_at(const CuePlacement(vertical: CustomSubtitlePosition(0.25))).center, const Offset2(960, 270));
  });

  test('x places the block centre at x·W inside the horizontal safe margin', () {
    expect(_at(const CuePlacement(x: 0.3)).center.dx, closeTo(0.3 * 1920, 1e-9));
    final left = _at(const CuePlacement(x: 0.05));
    expect(left.center.dx - _sprite.width / 2, closeTo(1920 * _m, 1e-9), reason: 'clamped to the left margin');
    final right = _at(const CuePlacement(x: 0.95));
    expect(right.center.dx + _sprite.width / 2, closeTo(1920 * (1 - _m), 1e-9), reason: 'clamped to the right margin');
    expect(left.center.dy, cueCenter(_sprite, SubtitlePosition.bottom, _canvas).dy, reason: 'x does not move vertically');
  });

  test('a block wider than the safe area is centred', () {
    final a = _at(const CuePlacement(x: 0.2), sprite: const Size2(1900, 100));
    expect(a.center.dx, 960);
  });

  test('x with a vertical placement and alignment on a portrait canvas', () {
    const portrait = Size2(1080, 1920);
    final a = _at(const CuePlacement(vertical: SubtitlePosition.top, x: 0.7, align: TextAlignH.right), canvas: portrait);
    expect(a.center.dx, closeTo(0.7 * 1080, 1e-9));
    expect(a.center.dy - _sprite.height / 2, closeTo(1920 * _m, 1e-9));
    expect(a.align, TextAlignH.right);
    expect(a, CueAnchor(Offset2(0.7 * 1080, 1920 * _m + 50), TextAlignH.right));
  });
}
