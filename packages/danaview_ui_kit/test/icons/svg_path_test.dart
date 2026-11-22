import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records the absolute commands the parser emits, rounded to 3 decimals.
class _Recorder implements SvgPathSink {
  final List<String> commands = [];

  String _n(double v) {
    final r = (v * 1000).round() / 1000;
    return r == r.roundToDouble() ? r.toInt().toString() : r.toString();
  }

  @override
  void moveTo(double x, double y) => commands.add('M ${_n(x)} ${_n(y)}');

  @override
  void lineTo(double x, double y) => commands.add('L ${_n(x)} ${_n(y)}');

  @override
  void cubicTo(double x1, double y1, double x2, double y2, double x, double y) =>
      commands.add('C ${_n(x1)} ${_n(y1)} ${_n(x2)} ${_n(y2)} ${_n(x)} ${_n(y)}');

  @override
  void quadraticTo(double x1, double y1, double x, double y) => commands.add('Q ${_n(x1)} ${_n(y1)} ${_n(x)} ${_n(y)}');

  @override
  void arcTo(double rx, double ry, double rotation, bool largeArc, bool clockwise, double x, double y) =>
      commands.add('A ${_n(rx)} ${_n(ry)} ${_n(rotation)} ${largeArc ? 1 : 0} ${clockwise ? 1 : 0} ${_n(x)} ${_n(y)}');

  @override
  void close() => commands.add('Z');
}

List<String> _parse(String data) {
  final recorder = _Recorder();
  parseSvgPathData(data, recorder);
  return recorder.commands;
}

void main() {
  group('parseSvgPathData', () {
    test('M and L, absolute and relative', () {
      expect(_parse('M1 2L3 4'), ['M 1 2', 'L 3 4']);
      expect(_parse('m1 2l3 4'), ['M 1 2', 'L 4 6']);
    });

    test('extra pairs after M are lines (relative after m)', () {
      expect(_parse('M1 1 2 2 3 3'), ['M 1 1', 'L 2 2', 'L 3 3']);
      expect(_parse('m1 1 2 2 3 3'), ['M 1 1', 'L 3 3', 'L 6 6']);
    });

    test('implicit repeats of every command', () {
      expect(_parse('M0 0L1 1 2 2'), ['M 0 0', 'L 1 1', 'L 2 2']);
      expect(_parse('M0 0h1 2v3 4'), ['M 0 0', 'L 1 0', 'L 3 0', 'L 3 3', 'L 3 7']);
      expect(_parse('M0 0H1 2V3 4'), ['M 0 0', 'L 1 0', 'L 2 0', 'L 2 3', 'L 2 4']);
      expect(_parse('M0 0q1 1 2 0 1 -1 2 0'), ['M 0 0', 'Q 1 1 2 0', 'Q 3 -1 4 0']);
      expect(_parse('M0 0c0 1 1 1 1 0 0 1 1 1 1 0'), ['M 0 0', 'C 0 1 1 1 1 0', 'C 1 1 2 1 2 0']);
      expect(_parse('M0 0a1 1 0 0 1 2 0 1 1 0 0 1 2 0'), ['M 0 0', 'A 1 1 0 0 1 2 0', 'A 1 1 0 0 1 4 0']);
    });

    test('H and V, absolute and relative', () {
      expect(_parse('M1 2H5V7'), ['M 1 2', 'L 5 2', 'L 5 7']);
      expect(_parse('M1 2h5v7'), ['M 1 2', 'L 6 2', 'L 6 9']);
    });

    test('C and c', () {
      expect(_parse('M1 1C2 2 3 3 4 4'), ['M 1 1', 'C 2 2 3 3 4 4']);
      expect(_parse('M1 1c1 1 2 2 3 3'), ['M 1 1', 'C 2 2 3 3 4 4']);
    });

    test('S reflects the last cubic control point, or uses the current point', () {
      expect(_parse('M0 0C1 2 3 2 4 0S7 -2 8 0'), ['M 0 0', 'C 1 2 3 2 4 0', 'C 5 -2 7 -2 8 0']);
      expect(_parse('M0 0C1 2 3 2 4 0s3 -2 4 0'), ['M 0 0', 'C 1 2 3 2 4 0', 'C 5 -2 7 -2 8 0']);
      expect(_parse('M0 0S2 2 4 0'), ['M 0 0', 'C 0 0 2 2 4 0']);
      // After a line the first control point is the current point.
      expect(_parse('M0 0L1 0S2 2 4 0'), ['M 0 0', 'L 1 0', 'C 1 0 2 2 4 0']);
    });

    test('Q and q', () {
      expect(_parse('M0 0Q1 2 3 0'), ['M 0 0', 'Q 1 2 3 0']);
      expect(_parse('M1 1q1 2 3 0'), ['M 1 1', 'Q 2 3 4 1']);
    });

    test('T reflects the last quadratic control point, or uses the current point', () {
      expect(_parse('M0 0Q1 2 2 0T4 0'), ['M 0 0', 'Q 1 2 2 0', 'Q 3 -2 4 0']);
      expect(_parse('M0 0Q1 2 2 0t2 0t2 0'), ['M 0 0', 'Q 1 2 2 0', 'Q 3 -2 4 0', 'Q 5 2 6 0']);
      expect(_parse('M0 0T4 0'), ['M 0 0', 'Q 0 0 4 0']);
      // A cubic before T doesn't count.
      expect(_parse('M0 0C1 1 2 1 3 0T5 0'), ['M 0 0', 'C 1 1 2 1 3 0', 'Q 3 0 5 0']);
    });

    test('A and a', () {
      expect(_parse('M2 2A3 4 30 1 0 8 9'), ['M 2 2', 'A 3 4 30 1 0 8 9']);
      expect(_parse('M2 2a3 4 30 0 1 6 7'), ['M 2 2', 'A 3 4 30 0 1 8 9']);
    });

    test('arc flags may run together and radii are made positive', () {
      expect(_parse('M0 0a2 2 0 102 2'), ['M 0 0', 'A 2 2 0 1 0 2 2']);
      expect(_parse('M0 0a2,2,0,1,1,2,2'), ['M 0 0', 'A 2 2 0 1 1 2 2']);
      expect(_parse('M0 0a-2 -3 0 0 1 2 2'), ['M 0 0', 'A 2 3 0 0 1 2 2']);
    });

    test('an arc with a zero radius is a line, one ending where it starts is dropped', () {
      expect(_parse('M0 0A0 2 0 0 1 3 4'), ['M 0 0', 'L 3 4']);
      expect(_parse('M1 1A2 2 0 0 1 1 1L2 2'), ['M 1 1', 'L 2 2']);
    });

    test('Z returns to the subpath start; later relative commands start there', () {
      expect(_parse('M1 1l2 0l0 2zl1 1'), ['M 1 1', 'L 3 1', 'L 3 3', 'Z', 'L 2 2']);
      expect(_parse('M1 1h2zm1 1h1Z'), ['M 1 1', 'L 3 1', 'Z', 'M 2 2', 'L 3 2', 'Z']);
    });

    test('numbers in every SVG spelling', () {
      expect(_parse('M.5.5L-1-2'), ['M 0.5 0.5', 'L -1 -2']);
      expect(_parse('M1.5.25l1e1 2E-1'), ['M 1.5 0.25', 'L 11.5 0.45']);
      expect(_parse('M+1,2\n\tL 3 , 4'), ['M 1 2', 'L 3 4']);
      expect(_parse('M1-2'), ['M 1 -2']);
    });

    test('empty data draws nothing', () {
      expect(_parse(''), isEmpty);
      expect(_parse('  '), isEmpty);
    });

    test('bad data throws SvgPathFormatException', () {
      for (final bad in ['L1 1', '1 1', 'M1', 'M1 1L', 'M0 0a1 1 0 2 0 1 1', 'M0 0Z1', 'M1 1X2 2', 'M1 .']) {
        expect(() => _parse(bad), throwsA(isA<SvgPathFormatException>()), reason: bad);
      }
    });
  });

  group('svgArcToCubics', () {
    List<List<double>> cubics(double x0, double y0, double rx, double ry, double rot, bool large, bool sweep, double x, double y) {
      final out = <List<double>>[];
      svgArcToCubics(x0, y0, rx, ry, rot, large, sweep, x, y, (a, b, c, d, e, f) => out.add([a, b, c, d, e, f]),
          (lx, ly) => out.add([lx, ly]));
      return out;
    }

    test('a half circle is two quarter curves on the circle, ending exactly at the end point', () {
      // From (0,0) to (2,0) with r 1, sweep 1 (clockwise on a y-down canvas): through (1,-1).
      final c = cubics(0, 0, 1, 1, 0, false, true, 2, 0);
      expect(c, hasLength(2));
      expect(c.first[4], closeTo(1, 1e-9));
      expect(c.first[5], closeTo(-1, 1e-9));
      expect(c.last.sublist(4), [2, 0]);
    });

    test('sweep 0 goes the other way', () {
      final c = cubics(0, 0, 1, 1, 0, false, false, 2, 0);
      expect(c.first[5], closeTo(1, 1e-9));
    });

    test('the large-arc flag picks the long way round', () {
      // A circle of radius 2 through both points is centred on (0,2) (the short way, clockwise)
      // or on (2,0) (the long way).
      final small = cubics(0, 0, 2, 2, 0, false, true, 2, 2);
      final large = cubics(0, 0, 2, 2, 0, true, true, 2, 2);
      expect(small, hasLength(1));
      expect(large, hasLength(3));
      // Every end point lies on the circle around the centre the flags choose.
      for (final (segments, cx, cy) in [(small, 0.0, 2.0), (large, 2.0, 0.0)]) {
        for (final seg in segments) {
          expect(math.sqrt(math.pow(seg[4] - cx, 2) + math.pow(seg[5] - cy, 2)), closeTo(2, 1e-9));
        }
      }
    });

    test('radii too small for the chord are scaled up', () {
      final c = cubics(0, 0, 0.5, 0.5, 0, false, true, 4, 0);
      expect(c, hasLength(2));
      expect(c.first[5], closeTo(-2, 1e-9));
    });

    test('rotation turns the ellipse', () {
      // A horizontal ellipse (rx 2, ry 1) turned 90 degrees is a vertical one.
      final c = cubics(0, 0, 2, 1, 90, false, true, 0, 4);
      expect(c.first[4], closeTo(1, 1e-9));
      expect(c.first[5], closeTo(2, 1e-9));
    });

    test('a zero radius is a line', () {
      expect(cubics(0, 0, 0, 1, 0, false, true, 3, 4), [
        [3, 4]
      ]);
    });
  });

  test('parseSvgPath builds the path the data describes', () {
    final path = parseSvgPath('M2 2h20v20H2z');
    expect(path.getBounds(), const Rect.fromLTRB(2, 2, 22, 22));
    final circle = parseSvgPath('M3 12a9 9 0 1 0 18 0 9 9 0 1 0-18 0z');
    final b = circle.getBounds();
    expect(b.left, closeTo(3, 0.01));
    expect(b.top, closeTo(3, 0.05));
    expect(b.right, closeTo(21, 0.01));
    expect(b.bottom, closeTo(21, 0.05));
  });
}
