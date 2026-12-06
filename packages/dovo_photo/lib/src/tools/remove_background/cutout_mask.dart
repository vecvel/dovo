// The hand-made part of Remove background's cut-out: the things the system found in front of the
// photo (its subject as a whole and each thing on its own), which of them the user kept by tapping
// (magic cutout), and the brush strokes that erase or restore, each undone and redone on its own.
//
// Everything here is pure maths over 8-bit mattes, the size of the copy the things were found in:
// 255 keeps a pixel, 0 removes it. A stroke is stored in shares of the photo (points 0 to 1, the
// radius a share of the longer side), so it lands on the same part at any size. The mask is the
// kept things' matte with the strokes laid over it in order: an erase takes its coverage away, a
// restore gives it back up to the whole pixel, and a soft brush fades over its outer part.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset;

import 'package:meta/meta.dart';

/// One step the user took on the cut-out.
@immutable
sealed class CutoutAction {
  const CutoutAction();
}

/// A brush stroke along [points] (shares of the photo, 0 to 1 across and down), [radius] a share of
/// the photo's longer side, fading over the outer [softness] of it (0 hard to 1 soft); it
/// [restores] the photo's pixels, or erases them.
final class CutoutStroke extends CutoutAction {
  /// The stroke.
  const CutoutStroke({required this.points, required this.radius, this.softness = 0, this.restores = false});

  /// Where the brush went.
  final List<Offset> points;

  /// Its radius.
  final double radius;

  /// How soft its edge is.
  final double softness;

  /// Whether it brings pixels back.
  final bool restores;
}

/// The things kept after a tap of magic cutout: their numbers (1 on), or null for all the system
/// found (the automatic cut-out).
final class CutoutPick extends CutoutAction {
  /// The pick.
  const CutoutPick(this.kept);

  /// The things kept.
  final Set<int>? kept;
}

/// Back to the automatic cut-out: every thing kept, no strokes (undone like any other step).
final class CutoutStartOver extends CutoutAction {
  /// The step.
  const CutoutStartOver();
}

/// The steps taken on one photo's cut-out, the first [applied] of them in effect (the rest are
/// there to redo).
@immutable
final class CutoutEdits {
  /// [actions], the first [applied] in effect.
  const CutoutEdits(this.actions, this.applied);

  /// [actions], all in effect.
  factory CutoutEdits.all(List<CutoutAction> actions) => CutoutEdits(actions, actions.length);

  /// No edits: the automatic cut-out.
  static const none = CutoutEdits([], 0);

  /// Every step taken, the undone ones last.
  final List<CutoutAction> actions;

  /// How many are in effect.
  final int applied;

  /// The steps in effect.
  Iterable<CutoutAction> get done => actions.take(applied);

  /// Whether the steps in effect leave the automatic cut-out as it is.
  bool get isAutomatic => kept == null && strokes.isEmpty;

  /// Whether a step can be undone, or redone.
  bool get canUndo => applied > 0;
  bool get canRedo => applied < actions.length;

  /// These edits with [action] taken (what was undone is dropped).
  CutoutEdits add(CutoutAction action) => CutoutEdits.all(List.unmodifiable([...actions.take(applied), action]));

  /// The last step undone.
  CutoutEdits undo() => canUndo ? CutoutEdits(actions, applied - 1) : this;

  /// The last undone step taken again.
  CutoutEdits redo() => canRedo ? CutoutEdits(actions, applied + 1) : this;

  /// The things kept now (null: all).
  Set<int>? get kept {
    Set<int>? kept;
    for (final a in done) {
      if (a is CutoutPick) kept = a.kept;
      if (a is CutoutStartOver) kept = null;
    }
    return kept;
  }

  /// The strokes in effect, in order (none from before the last start over).
  List<CutoutStroke> get strokes {
    final out = <CutoutStroke>[];
    for (final a in done) {
      if (a is CutoutStroke) out.add(a);
      if (a is CutoutStartOver) out.clear();
    }
    return out;
  }

  @override
  bool operator ==(Object other) => other is CutoutEdits && identical(other.actions, actions) && other.applied == applied;

  @override
  int get hashCode => Object.hash(identityHashCode(actions), applied);
}

/// The things the system found in front of a photo, as 8-bit mattes of [width] x [height]:
/// [mattes] first holds the whole subject, then each thing on its own (thing 1 is `mattes[1]`).
@immutable
final class CutoutThings {
  /// The mattes.
  const CutoutThings(this.width, this.height, this.mattes);

  /// The mattes' size.
  final int width, height;

  /// The whole subject, then each thing.
  final List<Uint8List> mattes;

  /// How many things there are.
  int get count => mattes.length - 1;

  /// The matte of the things [kept] (null: the whole subject, as the automatic cut-out has it).
  Uint8List matteOf(Set<int>? kept) {
    if (kept == null) return Uint8List.fromList(mattes.first);
    final out = Uint8List(width * height);
    for (final k in kept) {
      if (k < 1 || k >= mattes.length) continue;
      final m = mattes[k];
      for (var i = 0; i < out.length; i++) {
        final v = out[i] + m[i];
        out[i] = v > 255 ? 255 : v;
      }
    }
    return out;
  }

  /// The thing a tap at [at] (shares of the photo) picks: the one that covers that point most,
  /// else the nearest within [reach] (a share of the longer side), else none.
  int? pick(Offset at, {double reach = 0.03}) {
    if (count < 1) return null;
    final x = (at.dx * width).floor(), y = (at.dy * height).floor();
    int? best;
    var most = 127;
    if (x >= 0 && y >= 0 && x < width && y < height) {
      for (var k = 1; k < mattes.length; k++) {
        final v = mattes[k][y * width + x];
        if (v > most) {
          most = v;
          best = k;
        }
      }
    }
    if (best != null) return best;
    // Nothing under the finger: the nearest thing around it, so a tap just off an edge still picks.
    final r = math.max(1, (reach * math.max(width, height)).round());
    var nearest = r * r + 1;
    for (var dy = -r; dy <= r; dy++) {
      final yy = y + dy;
      if (yy < 0 || yy >= height) continue;
      for (var dx = -r; dx <= r; dx++) {
        final xx = x + dx;
        final d = dx * dx + dy * dy;
        if (xx < 0 || xx >= width || d >= nearest) continue;
        for (var k = 1; k < mattes.length; k++) {
          if (mattes[k][yy * width + xx] > 127) {
            nearest = d;
            best = k;
            break;
          }
        }
      }
    }
    return best;
  }
}

/// The things kept after a tap on [thing] when [kept] were (null: all): the first tap keeps only
/// the thing tapped; later taps add a thing or drop it. None tapped changes nothing.
Set<int>? cutoutPickAfterTap(Set<int>? kept, int? thing) {
  if (thing == null) return kept;
  if (kept == null) return {thing};
  return kept.contains(thing) ? ({...kept}..remove(thing)) : {...kept, thing};
}

/// [base] (a [width] x [height] matte, not changed) with [strokes] laid over it in order.
Uint8List cutoutMask(Uint8List base, int width, int height, Iterable<CutoutStroke> strokes) {
  final mask = Uint8List.fromList(base);
  for (final s in strokes) {
    applyCutoutStroke(mask, width, height, s);
  }
  return mask;
}

/// Lays [stroke] over [mask] ([width] x [height]) in place.
void applyCutoutStroke(Uint8List mask, int width, int height, CutoutStroke stroke) {
  if (stroke.points.isEmpty || width <= 0 || height <= 0) return;
  final long = math.max(width, height);
  final r = math.max(0.5, stroke.radius * long);
  // Full strength out to the hard part, then a smooth fade to nothing at the radius.
  final hard = r * (1 - stroke.softness.clamp(0.0, 1.0));
  final pts = [for (final p in stroke.points) Offset(p.dx * width, p.dy * height)];
  // The stroke's coverage over its bounds, the most of each piece of it.
  var x0 = width, y0 = height, x1 = 0, y1 = 0;
  for (final p in pts) {
    x0 = math.min(x0, (p.dx - r).floor());
    y0 = math.min(y0, (p.dy - r).floor());
    x1 = math.max(x1, (p.dx + r).ceil());
    y1 = math.max(y1, (p.dy + r).ceil());
  }
  x0 = math.max(0, x0);
  y0 = math.max(0, y0);
  x1 = math.min(width, x1);
  y1 = math.min(height, y1);
  if (x1 <= x0 || y1 <= y0) return;
  final bw = x1 - x0, bh = y1 - y0;
  final cover = Uint8List(bw * bh);
  int strength(double d) {
    if (d <= hard) return 255;
    if (d >= r) return 0;
    final t = (r - d) / (r - hard);
    return (t * t * (3 - 2 * t) * 255).round();
  }

  void piece(Offset a, Offset b) {
    final ax = math.max(x0, (math.min(a.dx, b.dx) - r).floor()), ay = math.max(y0, (math.min(a.dy, b.dy) - r).floor());
    final bx = math.min(x1, (math.max(a.dx, b.dx) + r).ceil()), by = math.min(y1, (math.max(a.dy, b.dy) + r).ceil());
    final ab = b - a;
    final len2 = ab.distanceSquared;
    for (var y = ay; y < by; y++) {
      final py = y + 0.5;
      for (var x = ax; x < bx; x++) {
        final px = x + 0.5;
        // The distance from the pixel's centre to the piece.
        var t = len2 == 0 ? 0.0 : ((px - a.dx) * ab.dx + (py - a.dy) * ab.dy) / len2;
        t = t < 0 ? 0 : (t > 1 ? 1 : t);
        final dx = px - (a.dx + ab.dx * t), dy = py - (a.dy + ab.dy * t);
        final c = strength(math.sqrt(dx * dx + dy * dy));
        final i = (y - y0) * bw + (x - x0);
        if (c > cover[i]) cover[i] = c;
      }
    }
  }

  if (pts.length == 1) {
    piece(pts.first, pts.first);
  } else {
    for (var i = 1; i < pts.length; i++) {
      piece(pts[i - 1], pts[i]);
    }
  }
  for (var y = 0; y < bh; y++) {
    var m = (y + y0) * width + x0;
    var c = y * bw;
    for (var x = 0; x < bw; x++, m++, c++) {
      final k = cover[c];
      if (k == 0) continue;
      final v = mask[m];
      mask[m] = stroke.restores ? v + (((255 - v) * k + 127) ~/ 255) : v - ((v * k + 127) ~/ 255);
    }
  }
}

/// [matte] as white seen through as much as it says, at most [most], in the premultiplied RGBA raw
/// pixels are drawn from: the mask and the wash the editor lays over the photo. White left at full
/// strength where the matte is clear would turn everything under it white.
Uint8List cutoutWhite(Uint8List matte, {int most = 255}) {
  final rgba = Uint8List(matte.length * 4);
  for (var i = 0, o = 0; i < matte.length; i++, o += 4) {
    final a = most == 255 ? matte[i] : matte[i] * most ~/ 255;
    rgba[o] = a;
    rgba[o + 1] = a;
    rgba[o + 2] = a;
    rgba[o + 3] = a;
  }
  return rgba;
}
