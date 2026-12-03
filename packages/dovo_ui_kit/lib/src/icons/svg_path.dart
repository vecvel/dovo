import 'dart:math' as math;
import 'dart:ui' as ui;

/// Receives the commands of an SVG path, every one in absolute coordinates.
///
/// [parseSvgPathData] resolves relative commands, the shorthand curves (S, T), H and V before it
/// calls the sink, so a sink only handles these six.
abstract interface class SvgPathSink {
  void moveTo(double x, double y);

  void lineTo(double x, double y);

  void cubicTo(double x1, double y1, double x2, double y2, double x, double y);

  void quadraticTo(double x1, double y1, double x, double y);

  /// An elliptical arc from the current point to ([x], [y]), as the SVG `A` command gives it:
  /// [rotation] is in degrees and [clockwise] is the sweep flag (positive angle direction, which is
  /// clockwise on a y-down canvas). The radii are the absolute values given in the data, not yet
  /// scaled up when they are too small to reach the end point.
  void arcTo(double rx, double ry, double rotation, bool largeArc, bool clockwise, double x, double y);

  void close();
}

/// Thrown by [parseSvgPathData] for path data it can't read.
class SvgPathFormatException extends FormatException {
  const SvgPathFormatException(super.message, [super.source, super.offset]);
}

/// Parses SVG path data (the `d` attribute) into [sink].
///
/// Supports every path command: M, L, H, V, C, S, Q, T, A and Z, absolute and relative, with
/// implicit repeats (extra coordinates after M are line segments). Numbers may run together the
/// way SVG allows (`1.5.5`, `2-3`, `1e-2`) and arc flags may be written without separators.
void parseSvgPathData(String data, SvgPathSink sink) => _SvgPathParser(data, sink).parse();

/// Parses SVG path data into a [ui.Path]. Arcs become cubic curves (see [svgArcToCubics]).
ui.Path parseSvgPath(String data) {
  final sink = SvgPathBuilder();
  parseSvgPathData(data, sink);
  return sink.path;
}

/// An [SvgPathSink] that builds a [ui.Path].
class SvgPathBuilder implements SvgPathSink {
  SvgPathBuilder([ui.Path? path]) : path = path ?? ui.Path();

  final ui.Path path;
  double _x = 0, _y = 0;

  @override
  void moveTo(double x, double y) {
    path.moveTo(x, y);
    _x = x;
    _y = y;
  }

  @override
  void lineTo(double x, double y) {
    path.lineTo(x, y);
    _x = x;
    _y = y;
  }

  @override
  void cubicTo(double x1, double y1, double x2, double y2, double x, double y) {
    path.cubicTo(x1, y1, x2, y2, x, y);
    _x = x;
    _y = y;
  }

  @override
  void quadraticTo(double x1, double y1, double x, double y) {
    path.quadraticBezierTo(x1, y1, x, y);
    _x = x;
    _y = y;
  }

  @override
  void arcTo(double rx, double ry, double rotation, bool largeArc, bool clockwise, double x, double y) {
    svgArcToCubics(_x, _y, rx, ry, rotation, largeArc, clockwise, x, y, path.cubicTo, path.lineTo);
    _x = x;
    _y = y;
  }

  @override
  void close() => path.close();
}

/// Converts an SVG arc from ([x0], [y0]) to ([x], [y]) into cubic curves, at most a quarter turn
/// each, following the SVG implementation notes (F.6): zero radii make a straight line, radii too
/// small to reach the end point are scaled up, and an arc that ends where it starts draws nothing.
void svgArcToCubics(
  double x0,
  double y0,
  double rx,
  double ry,
  double rotation,
  bool largeArc,
  bool clockwise,
  double x,
  double y,
  void Function(double x1, double y1, double x2, double y2, double x, double y) cubicTo,
  void Function(double x, double y) lineTo,
) {
  if (x0 == x && y0 == y) return;
  rx = rx.abs();
  ry = ry.abs();
  if (rx == 0 || ry == 0) {
    lineTo(x, y);
    return;
  }
  final phi = rotation * math.pi / 180;
  final cosPhi = math.cos(phi), sinPhi = math.sin(phi);

  // F.6.5.1: the start point in the ellipse's own axes, centred on the chord's midpoint.
  final dx2 = (x0 - x) / 2, dy2 = (y0 - y) / 2;
  final x1p = cosPhi * dx2 + sinPhi * dy2;
  final y1p = -sinPhi * dx2 + cosPhi * dy2;

  // F.6.6: grow radii that can't span the chord.
  final lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
  if (lambda > 1) {
    final s = math.sqrt(lambda);
    rx *= s;
    ry *= s;
  }

  // F.6.5.2: the centre in the ellipse's axes.
  final rx2 = rx * rx, ry2 = ry * ry;
  final num = rx2 * ry2 - rx2 * y1p * y1p - ry2 * x1p * x1p;
  final den = rx2 * y1p * y1p + ry2 * x1p * x1p;
  var coef = den == 0 ? 0.0 : math.sqrt(math.max(0, num / den));
  if (largeArc == clockwise) coef = -coef;
  final cxp = coef * rx * y1p / ry;
  final cyp = -coef * ry * x1p / rx;

  // F.6.5.3: the centre in user space.
  final cx = cosPhi * cxp - sinPhi * cyp + (x0 + x) / 2;
  final cy = sinPhi * cxp + cosPhi * cyp + (y0 + y) / 2;

  // F.6.5.5 and F.6.5.6: the start angle and the sweep.
  final theta1 = math.atan2((y1p - cyp) / ry, (x1p - cxp) / rx);
  var delta = math.atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx) - theta1;
  if (clockwise && delta < 0) {
    delta += 2 * math.pi;
  } else if (!clockwise && delta > 0) {
    delta -= 2 * math.pi;
  }

  final segments = math.max(1, (delta.abs() / (math.pi / 2) - 1e-9).ceil());
  final step = delta / segments;
  // The control-point distance for a circular arc of `step` radians on a unit circle.
  final k = 4 / 3 * math.tan(step / 4);
  var t = theta1;
  for (var i = 0; i < segments; i++) {
    final t2 = t + step;
    final cos1 = math.cos(t), sin1 = math.sin(t);
    final cos2 = math.cos(t2), sin2 = math.sin(t2);
    // Points on the unit circle, scaled by the radii, then rotated and moved to the centre.
    (double, double) map(double ux, double uy) =>
        (cx + cosPhi * rx * ux - sinPhi * ry * uy, cy + sinPhi * rx * ux + cosPhi * ry * uy);
    final (c1x, c1y) = map(cos1 - k * sin1, sin1 + k * cos1);
    final (c2x, c2y) = map(cos2 + k * sin2, sin2 - k * cos2);
    final (ex, ey) = i == segments - 1 ? (x, y) : map(cos2, sin2);
    cubicTo(c1x, c1y, c2x, c2y, ex, ey);
    t = t2;
  }
}

class _SvgPathParser {
  _SvgPathParser(this.data, this.sink);

  final String data;
  final SvgPathSink sink;
  int _i = 0;

  // The current point and the start of the current subpath.
  double _x = 0, _y = 0, _startX = 0, _startY = 0;

  // The last control point, for reflecting into S (after C/S) and T (after Q/T).
  double _ctrlX = 0, _ctrlY = 0;
  int _previous = 0;

  void parse() {
    int? command;
    var first = true;
    while (true) {
      _skipSeparators();
      if (_i >= data.length) break;
      final c = data.codeUnitAt(_i);
      if (_isCommand(c)) {
        command = c;
        _i++;
        if (first && command != _M && command != _m) _fail('Path data must start with M or m');
        first = false;
        if (command == _Z || command == _z) {
          _closePath();
          continue;
        }
        _segment(command);
      } else if (command == null) {
        _fail('Path data must start with a command');
      } else if (command == _Z || command == _z) {
        _fail('Unexpected number after Z');
      } else {
        // An implicit repeat: after M, extra pairs are lines (relative after m).
        if (command == _M) command = _L;
        if (command == _m) command = _l;
        _segment(command);
      }
    }
  }

  void _closePath() {
    sink.close();
    _x = _startX;
    _y = _startY;
    _previous = _Z;
  }

  void _segment(int command) {
    final relative = command >= _a;
    final upper = relative ? command - 32 : command;
    final ox = relative ? _x : 0.0, oy = relative ? _y : 0.0;
    switch (upper) {
      case _M:
        _x = ox + _number();
        _y = oy + _number();
        _startX = _x;
        _startY = _y;
        sink.moveTo(_x, _y);
      case _L:
        _x = ox + _number();
        _y = oy + _number();
        sink.lineTo(_x, _y);
      case _H:
        _x = ox + _number();
        sink.lineTo(_x, _y);
      case _V:
        _y = oy + _number();
        sink.lineTo(_x, _y);
      case _C:
        final x1 = ox + _number(), y1 = oy + _number();
        final x2 = ox + _number(), y2 = oy + _number();
        _x = ox + _number();
        _y = oy + _number();
        sink.cubicTo(x1, y1, x2, y2, _x, _y);
        _ctrlX = x2;
        _ctrlY = y2;
      case _S:
        final cubic = _previous == _C || _previous == _S;
        final x1 = cubic ? 2 * _x - _ctrlX : _x, y1 = cubic ? 2 * _y - _ctrlY : _y;
        final x2 = ox + _number(), y2 = oy + _number();
        _x = ox + _number();
        _y = oy + _number();
        sink.cubicTo(x1, y1, x2, y2, _x, _y);
        _ctrlX = x2;
        _ctrlY = y2;
      case _Q:
        final x1 = ox + _number(), y1 = oy + _number();
        _x = ox + _number();
        _y = oy + _number();
        sink.quadraticTo(x1, y1, _x, _y);
        _ctrlX = x1;
        _ctrlY = y1;
      case _T:
        final quad = _previous == _Q || _previous == _T;
        final x1 = quad ? 2 * _x - _ctrlX : _x, y1 = quad ? 2 * _y - _ctrlY : _y;
        _x = ox + _number();
        _y = oy + _number();
        sink.quadraticTo(x1, y1, _x, _y);
        _ctrlX = x1;
        _ctrlY = y1;
      case _A:
        final rx = _number().abs(), ry = _number().abs(), rotation = _number();
        final largeArc = _flag(), sweep = _flag();
        final x = ox + _number(), y = oy + _number();
        // SVG F.6.2: an arc that ends where it starts is omitted; zero radii make a line.
        if (x != _x || y != _y) {
          if (rx == 0 || ry == 0) {
            sink.lineTo(x, y);
          } else {
            sink.arcTo(rx, ry, rotation, largeArc, sweep, x, y);
          }
        }
        _x = x;
        _y = y;
    }
    _previous = upper;
  }

  void _skipSeparators() {
    while (_i < data.length) {
      final c = data.codeUnitAt(_i);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C || c == 0x2C) {
        _i++;
      } else {
        break;
      }
    }
  }

  double _number() {
    _skipSeparators();
    final start = _i;
    if (_i < data.length && (data.codeUnitAt(_i) == _plus || data.codeUnitAt(_i) == _minus)) _i++;
    var digits = 0;
    while (_i < data.length && _isDigit(data.codeUnitAt(_i))) {
      _i++;
      digits++;
    }
    if (_i < data.length && data.codeUnitAt(_i) == _dot) {
      _i++;
      while (_i < data.length && _isDigit(data.codeUnitAt(_i))) {
        _i++;
        digits++;
      }
    }
    if (digits == 0) _fail('Expected a number', start);
    if (_i < data.length && (data.codeUnitAt(_i) | 0x20) == _e) {
      var j = _i + 1;
      if (j < data.length && (data.codeUnitAt(j) == _plus || data.codeUnitAt(j) == _minus)) j++;
      if (j < data.length && _isDigit(data.codeUnitAt(j))) {
        _i = j;
        while (_i < data.length && _isDigit(data.codeUnitAt(_i))) {
          _i++;
        }
      }
    }
    return double.parse(data.substring(start, _i));
  }

  bool _flag() {
    _skipSeparators();
    if (_i < data.length) {
      final c = data.codeUnitAt(_i);
      if (c == _zero || c == _one) {
        _i++;
        return c == _one;
      }
    }
    _fail('Expected an arc flag (0 or 1)');
  }

  Never _fail(String message, [int? offset]) => throw SvgPathFormatException(message, data, offset ?? _i);

  static bool _isDigit(int c) => c >= _zero && c <= _nine;

  static bool _isCommand(int c) => switch (c | 0x20) {
        _m || _l || _h || _v || _c || _s || _q || _t || _a || _z => true,
        _ => false,
      };

  static const _plus = 0x2B, _minus = 0x2D, _dot = 0x2E, _zero = 0x30, _one = 0x31, _nine = 0x39;
  static const _e = 0x65;
  static const _A = 0x41, _C = 0x43, _H = 0x48, _L = 0x4C, _M = 0x4D, _Q = 0x51, _S = 0x53, _T = 0x54;
  static const _V = 0x56, _Z = 0x5A;
  static const _a = 0x61, _c = 0x63, _h = 0x68, _l = 0x6C, _m = 0x6D, _q = 0x71, _s = 0x73, _t = 0x74;
  static const _v = 0x76, _z = 0x7A;
}
