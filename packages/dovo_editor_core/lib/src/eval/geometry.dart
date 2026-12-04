// OWNER: CORE-07
// EXTENDED: AIS-16 (cue boxes follow the per-cue placement through AIS-12's `cueAnchorOf`)
//
// The single implementation of placement math (ARCH §6.1, §11.6 "Place", domain.md §8) used by the
// preview handles (UX-22), the RenderPlan compiler (CORE-30/31), the Dart reference renderer
// (API-03) and the AI tools:
//
// * canvas ↔ normalized conversions: positions are canvas fractions with (0, 0) at the canvas
//   centre; text sizes are points at a 1,080 px canvas short side;
// * [baseSize]: the size in canvas px of the cropped, display-oriented source after the fit mode,
//   before the transform (the plan's `base`);
// * the placement matrix
//   `M = T(cx, cy) · R(r° clockwise, y down) · S(s·(fx ? −1 : 1), s·(fy ? −1 : 1)) · T(−base.w/2, −base.h/2)`
//   ([placementMatrix]), which maps base-local px `[0, base.w] × [0, base.h]` to canvas px;
// * [boxAt]: the oriented box of an item at a timeline time (keyframes and text animation
//   evaluated), its inverse mapping and hit tests.
//
// Pure Dart: no Flutter types. The UI converts [Offset2]/[Size2] to `Offset`/`Size` at its edge.

import 'package:meta/meta.dart';

import 'package:dovo_render/plan.dart';

import '../model/items.dart';
import '../model/keyframes/property_keys.dart';
import '../model/pool/media_asset.dart';
import '../model/pool/media_pool.dart';
import '../model/project.dart';
import '../model/settings.dart';
import '../model/subtitle.dart';
import '../model/track.dart';
import 'evaluate.dart';
import 'text_animation_eval.dart';
import 'text_layout_spec.dart';

/// Vertical safe margin of subtitle cues placed at the bottom or top, as a fraction of the canvas
/// height (ARCH §6.6 `SubtitlePosition`).
const double subtitleSafeMargin = 0.06;

// ---------------------------------------------------------------------------------------------
// Value types.
// ---------------------------------------------------------------------------------------------

/// The oriented box of an item on the canvas at one time (domain.md §8, ux.md §7.2), in canvas px.
///
/// The box is the [base] rectangle placed by [matrix]: scaled by [scale], flipped, rotated
/// [rotationDeg] clockwise about its centre and centred at [center]. [opacity] is the evaluated
/// layer opacity (it does not affect hit testing).
@immutable
final class ItemBox {
  /// Creates a box.
  const ItemBox({
    required this.center,
    required this.base,
    this.scale = 1,
    this.rotationDeg = 0,
    this.flipH = false,
    this.flipV = false,
    this.opacity = 1,
  });

  /// Centre in canvas px.
  final Offset2 center;

  /// Size before the transform (the plan's `base`), canvas px.
  final Size2 base;

  /// Uniform scale.
  final double scale;

  /// Clockwise rotation in degrees (y down).
  final double rotationDeg;

  /// Horizontal mirror.
  final bool flipH;

  /// Vertical mirror.
  final bool flipV;

  /// Evaluated opacity in [0, 1].
  final double opacity;

  /// The placed size `base × |scale|` (before rotation).
  Size2 get size => base * scale.abs();

  /// The placement matrix from base-local px to canvas px ([placementMatrix]).
  Affine2 get matrix => placementMatrix(
        center: center,
        base: base,
        scale: scale,
        rotationDeg: rotationDeg,
        flipH: flipH,
        flipV: flipV,
      );

  /// The four corners in canvas px, in base-local order: (0, 0), (w, 0), (w, h), (0, h).
  List<Offset2> get corners {
    final m = matrix;
    return [
      m.apply(Offset2.zero),
      m.apply(Offset2(base.width, 0)),
      m.apply(Offset2(base.width, base.height)),
      m.apply(Offset2(0, base.height)),
    ];
  }

  /// The axis-aligned bounds of the rotated box.
  Rect2 get bounds {
    final cs = corners;
    var l = cs[0].dx, r = cs[0].dx, t = cs[0].dy, b = cs[0].dy;
    for (final p in cs.skip(1)) {
      if (p.dx < l) l = p.dx;
      if (p.dx > r) r = p.dx;
      if (p.dy < t) t = p.dy;
      if (p.dy > b) b = p.dy;
    }
    return Rect2(l, t, r, b);
  }

  /// The base-local px of the canvas point [p] (inverse of [matrix]), or null when the box is
  /// degenerate (zero scale or base).
  Offset2? toLocal(Offset2 p) {
    if (!(base.width > 0 && base.height > 0)) return null;
    return matrix.inverse()?.apply(p);
  }

  /// The layer-normalized coordinates (`[0, 1]²` over [base], the coordinates of item masks) of the
  /// canvas point [p], or null when the box is degenerate.
  Offset2? toLocalNormalized(Offset2 p) {
    final l = toLocal(p);
    return l == null ? null : Offset2(l.dx / base.width, l.dy / base.height);
  }

  /// The canvas point of the layer-normalized coordinates [n] (inverse of [toLocalNormalized]).
  Offset2 fromLocalNormalized(Offset2 n) => matrix.apply(Offset2(n.dx * base.width, n.dy * base.height));

  /// Whether the canvas point [p] lies inside the box, edges included (to within floating-point
  /// rounding), grown by [slop] canvas px on every side.
  bool contains(Offset2 p, {double slop = 0}) {
    final l = toLocal(p);
    if (l == null) return false;
    final s = scale.abs();
    final ls = (s == 0 ? 0.0 : slop / s) + 1e-9 * (base.width > base.height ? base.width : base.height);
    return l.dx >= -ls && l.dx <= base.width + ls && l.dy >= -ls && l.dy <= base.height + ls;
  }

  @override
  bool operator ==(Object other) =>
      other is ItemBox &&
      other.center == center &&
      other.base == base &&
      other.scale == scale &&
      other.rotationDeg == rotationDeg &&
      other.flipH == flipH &&
      other.flipV == flipV &&
      other.opacity == opacity;

  @override
  int get hashCode => Object.hash(center, base, scale, rotationDeg, flipH, flipV, opacity);

  @override
  String toString() =>
      'ItemBox(center: $center, base: $base, scale: $scale, rotation: $rotationDeg, flipH: $flipH, flipV: $flipV)';
}

/// The canvas-px centre of a subtitle cue block of [measured] size placed at [position] on a
/// canvas of [canvas] px: horizontally centred; `bottom` puts the block's bottom edge
/// [subtitleSafeMargin]·H above the canvas bottom, `top` its top edge that far below the top,
/// `custom(y)` its centre at `y·H`.
Offset2 cueCenter(Size2 measured, SubtitlePosition position, Size2 canvas) {
  final x = canvas.width / 2;
  final margin = subtitleSafeMargin * canvas.height;
  return switch (position) {
    BottomSubtitlePosition() => Offset2(x, canvas.height - margin - measured.height / 2),
    TopSubtitlePosition() => Offset2(x, margin + measured.height / 2),
    CustomSubtitlePosition(:final yFraction) => Offset2(x, yFraction * canvas.height),
  };
}

/// The box of [item] at timeline time [t] (absolute µs) on a project with [settings] and [pool],
/// or null when it has no visual box:
///
/// * media clips: null without visual props (audio lanes) or when the asset is missing or has no
///   picture size (a derived still or rendition without its own size uses its source's);
///   otherwise `baseSize(fit, crop, source)` placed by the keyframe-evaluated transform
///   (position, scale, rotation, opacity at `t − item.start`);
/// * text items: null without [text]; the base is the measured [textLayoutSpecOf], the transform
///   is keyframe-evaluated, and the text animation ([evaluateTextAnimation]) adds its offset and
///   multiplies scale and opacity; flips are ignored;
/// * subtitle cues: null without [text] or [subtitle]; the measured [cueLayoutSpecOf] block placed
///   by [cueAnchorOf] (the cue's own placement, else the track's position as [cueCenter]).
///
/// [t] is not clamped to the item (keyframes hold outside their range).
ItemBox? itemBoxAt(
  TimelineItem item,
  TimeUs t, {
  required ProjectSettings settings,
  MediaPool pool = MediaPool.empty,
  SubtitleTrackData? subtitle,
  TextMetricsProvider? text,
}) {
  final canvas = settings.canvas.sizePx;
  final local = t - item.start;
  switch (item) {
    case MediaClip(:final visual):
      if (visual == null) return null;
      final asset = pool[item.media];
      if (asset == null) return null;
      final source = _pictureSize(asset, pool);
      if (source == null) return null;
      final crop = visual.crop;
      if (!(crop.right > crop.left && crop.bottom > crop.top)) return null;
      final base = baseSize(fit: visual.fit, crop: crop, source: source, canvas: canvas);
      return ItemBox(
        center: positionToCanvas(evaluate(item, PropertyKeys.position, local), canvas),
        base: base,
        scale: evaluate(item, PropertyKeys.scale, local),
        rotationDeg: evaluate(item, PropertyKeys.rotation, local),
        flipH: visual.transform.flipH,
        flipV: visual.transform.flipV,
        opacity: evaluate(item, PropertyKeys.opacity, local),
      );
    case TextItem():
      if (text == null) return null;
      final base = text.measure(textLayoutSpecOf(item, settings.canvas));
      final anim = evaluateTextAnimation(item, t, settings.canvas);
      return ItemBox(
        center: positionToCanvas(evaluate(item, PropertyKeys.position, local), canvas) + anim.offset,
        base: base,
        scale: evaluate(item, PropertyKeys.scale, local) * anim.scale,
        rotationDeg: evaluate(item, PropertyKeys.rotation, local),
        opacity: evaluate(item, PropertyKeys.opacity, local) * anim.opacity,
      );
    case SubtitleCue():
      if (text == null || subtitle == null) return null;
      final base = text.measure(cueLayoutSpecOf(item, subtitle, settings.canvas));
      return ItemBox(center: cueAnchorOf(item, subtitle, base, canvas).center, base: base);
  }
}

/// The picture size of [asset], falling back to the source of a derived asset (a pending
/// freeze still or reversed rendition has the size of the media it is made from).
Size2? _pictureSize(MediaAsset asset, MediaPool pool) {
  final own = sourceDisplaySize(asset.probe);
  if (own != null) return own;
  final source = switch (asset.derived) {
    StillSpec(:final media) => pool[media],
    ReversedSpec(:final media) => pool[media],
    null => null,
  };
  return source == null ? null : sourceDisplaySize(source.probe);
}

/// The box of the item [id] of [project] at timeline time [t] (absolute µs), or null when the
/// item does not exist or has no visual box ([itemBoxAt]). Keyframes and the text animation are
/// evaluated at `t` (domain.md §8, ux.md §7.2).
ItemBox? boxAt(EditProject project, ItemId id, TimeUs t, {TextMetricsProvider? text}) {
  final loc = project.index.locate(id);
  if (loc == null) return null;
  return itemBoxAt(
    loc.item,
    t,
    settings: project.settings,
    pool: project.pool,
    subtitle: loc.track.subtitle,
    text: text,
  );
}

/// The items whose box contains the canvas point [p] at timeline time [t], topmost first
/// (subtitle, text, overlay and video lanes from top to bottom of the composite, ARCH §11.4).
///
/// Only items active at `t` (`start ≤ t < end`) on visible lanes are considered; text items and
/// cues need [text]. [slop] grows every box by that many canvas px.
List<ItemId> hitTestAll(EditProject project, Offset2 p, TimeUs t, {TextMetricsProvider? text, double slop = 0}) {
  final out = <ItemId>[];
  final tracks = project.tracks;
  for (var i = tracks.length - 1; i >= 0; i--) {
    final track = tracks[i];
    if (!track.kind.isVisual || track.hidden) continue;
    final item = activeItemOf(track, t);
    if (item == null) continue;
    final box = itemBoxAt(
      item,
      t,
      settings: project.settings,
      pool: project.pool,
      subtitle: track.subtitle,
      text: text,
    );
    if (box != null && box.contains(p, slop: slop)) out.add(item.id);
  }
  return out;
}

/// The topmost item whose box contains the canvas point [p] at timeline time [t] ([hitTestAll]),
/// or null.
ItemId? hitTest(EditProject project, Offset2 p, TimeUs t, {TextMetricsProvider? text, double slop = 0}) {
  final all = hitTestAll(project, p, t, text: text, slop: slop);
  return all.isEmpty ? null : all.first;
}

/// The item of [track] active at [t] (`start ≤ t < end`; binary search, items are sorted and
/// non-overlapping), or null.
TimelineItem? activeItemOf(Track track, TimeUs t) {
  final items = track.items;
  var lo = 0;
  var hi = items.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (items[mid].start <= t) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  if (lo == 0) return null;
  final item = items[lo - 1];
  return t < item.end ? item : null;
}
