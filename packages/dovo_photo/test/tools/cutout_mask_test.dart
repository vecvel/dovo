// Remove background's touch-ups as pure maths: a brush stroke's coverage (hard inside, a smooth fade
// over its soft edge, nothing past its radius), erase and restore laid over the subject's matte,
// undo and redo per step with start over, and which thing a tap of magic cutout picks.

import 'dart:typed_data';

import 'package:dovo_photo/tools.dart';
import 'package:flutter_test/flutter_test.dart';

const _w = 100, _h = 50;

Uint8List _full() => Uint8List(_w * _h)..fillRange(0, _w * _h, 255);

int _at(Uint8List m, int x, int y) => m[y * _w + x];

/// A matte of [_w] x [_h] that is 255 inside [x0]..[x1] across.
Uint8List _band(int x0, int x1) {
  final m = Uint8List(_w * _h);
  for (var y = 0; y < _h; y++) {
    m.fillRange(y * _w + x0, y * _w + x1, 255);
  }
  return m;
}

void main() {
  group('a stroke', () {
    test('a hard erase clears its disc and nothing past it', () {
      // A dot at the middle, radius 10 pixels of the 100-wide photo.
      final m = cutoutMask(_full(), _w, _h, const [
        CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.1),
      ]);
      expect(_at(m, 50, 25), 0);
      expect(_at(m, 58, 25), 0, reason: 'inside the radius');
      expect(_at(m, 61, 25), 255, reason: 'past the radius');
      expect(_at(m, 50, 0), 255);
    });

    test('a soft edge fades smoothly from the hard part to nothing at the radius', () {
      final m = cutoutMask(_full(), _w, _h, const [
        CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.2, softness: 0.5),
      ]);
      // Radius 20, hard out to 10, then a fade.
      expect(_at(m, 55, 25), 0);
      final ramp = [for (var x = 61; x < 70; x++) _at(m, x, 25)];
      for (var i = 1; i < ramp.length; i++) {
        expect(ramp[i], greaterThanOrEqualTo(ramp[i - 1]), reason: 'the fade only rises outward');
      }
      expect(ramp.first, lessThan(40));
      expect(ramp.last, greaterThan(215));
      expect(_at(m, 71, 25), 255);
    });

    test('a stroke covers the line between its points, not only its ends', () {
      final m = cutoutMask(_full(), _w, _h, const [
        CutoutStroke(points: [Offset(0.1, 0.5), Offset(0.9, 0.5)], radius: 0.03),
      ]);
      for (final x in [10, 30, 50, 70, 90]) {
        expect(_at(m, x, 25), 0, reason: 'x $x');
      }
      expect(_at(m, 50, 10), 255);
    });

    test('restore gives back what erase took; a soft restore only partly', () {
      const erase = CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.1);
      const restore = CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.1, restores: true);
      expect(cutoutMask(_full(), _w, _h, const [erase, restore]), _full());
      final half = cutoutMask(Uint8List(_w * _h), _w, _h, const [
        CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.2, softness: 1, restores: true),
      ]);
      expect(_at(half, 50, 25), greaterThan(250), reason: 'a fully soft brush: nearly whole at its middle');
      expect(_at(half, 60, 25), inExclusiveRange(0, 255), reason: 'half way out: part of the pixel');
    });

    test('the base matte is never changed', () {
      final base = _full();
      cutoutMask(base, _w, _h, const [
        CutoutStroke(points: [Offset(0.5, 0.5)], radius: 0.1),
      ]);
      expect(base, _full());
    });

    test('a stroke off the photo, or with no points, changes nothing', () {
      expect(
        cutoutMask(_full(), _w, _h, const [
          CutoutStroke(points: [Offset(3, 3)], radius: 0.05),
          CutoutStroke(points: [], radius: 0.5),
        ]),
        _full(),
      );
    });
  });

  group('undo and redo', () {
    const a = CutoutStroke(points: [Offset(0.2, 0.5)], radius: 0.05);
    const b = CutoutStroke(points: [Offset(0.8, 0.5)], radius: 0.05, restores: true);

    test('each step is undone and redone on its own; a new step drops what was undone', () {
      var e = CutoutEdits.none.add(a).add(b);
      expect(e.strokes, [a, b]);
      expect(e.canRedo, isFalse);
      e = e.undo();
      expect(e.strokes, [a]);
      expect(e.canRedo, isTrue);
      expect(e.redo().strokes, [a, b]);
      e = e.undo();
      expect(e.strokes, isEmpty);
      expect(e.isAutomatic, isTrue);
      expect(e.canUndo, isFalse);
      expect(e.undo(), e);
      e = e.add(b);
      expect(e.strokes, [b]);
      expect(e.canRedo, isFalse, reason: 'the undone stroke is gone');
    });

    test('a pick keeps its things; start over goes back to the automatic cut-out and is undone like a step', () {
      var e = CutoutEdits.none.add(a).add(const CutoutPick({2}));
      expect(e.kept, {2});
      expect(e.isAutomatic, isFalse);
      e = e.add(const CutoutStartOver());
      expect(e.kept, isNull);
      expect(e.strokes, isEmpty);
      expect(e.isAutomatic, isTrue);
      e = e.undo();
      expect(e.kept, {2});
      expect(e.strokes, [a]);
      e = e.redo().add(b);
      expect(e.kept, isNull);
      expect(e.strokes, [b], reason: 'strokes after start over only');
    });
  });

  group('magic cutout', () {
    // Thing 1 the left third, thing 2 the right third; the whole subject both.
    final whole = Uint8List.fromList([for (var i = 0; i < _w * _h; i++) (i % _w < 33 || i % _w >= 67) ? 255 : 0]);
    final things = CutoutThings(_w, _h, [whole, _band(0, 33), _band(67, 100)]);

    test('a tap picks the thing under it, else the nearest within reach, else none', () {
      expect(things.count, 2);
      expect(things.pick(const Offset(0.1, 0.5)), 1);
      expect(things.pick(const Offset(0.9, 0.5)), 2);
      expect(things.pick(const Offset(0.34, 0.5)), 1, reason: 'just off its edge');
      expect(things.pick(const Offset(0.5, 0.5)), isNull, reason: 'nothing near the middle');
      expect(things.pick(const Offset(-1, 0.5)), isNull);
      expect(CutoutThings(_w, _h, [whole]).pick(const Offset(0.1, 0.5)), isNull, reason: 'no things of their own');
    });

    test('the first tap keeps only that thing; later taps add or drop one; a miss changes nothing', () {
      var kept = cutoutPickAfterTap(null, 2);
      expect(kept, {2});
      kept = cutoutPickAfterTap(kept, 1);
      expect(kept, {1, 2});
      kept = cutoutPickAfterTap(kept, 2);
      expect(kept, {1});
      expect(cutoutPickAfterTap(kept, null), {1});
      expect(cutoutPickAfterTap(null, null), isNull);
    });

    test('the matte of the things kept: all of the subject, one thing, both, or nothing', () {
      expect(things.matteOf(null), whole);
      final one = things.matteOf({2});
      expect((_at(one, 10, 5), _at(one, 80, 5)), (0, 255));
      expect(things.matteOf({1, 2}), whole);
      expect(things.matteOf(<int>{}), Uint8List(_w * _h));
      expect(things.matteOf({9}), Uint8List(_w * _h), reason: 'a thing that isn’t there');
    });
  });

  test('the editor\'s white overlay is premultiplied: clear where the matte is, faint where it is weak', () {
    final matte = Uint8List.fromList([0, 128, 255]);
    expect(cutoutWhite(matte), [0, 0, 0, 0, 128, 128, 128, 128, 255, 255, 255, 255]);
    expect(cutoutWhite(matte, most: 90), [0, 0, 0, 0, 45, 45, 45, 45, 90, 90, 90, 90]);
  });
}
