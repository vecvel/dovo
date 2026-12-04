// OWNER: AIS-16
//
// Dragging a caption on the preview to place it (AI_STUDIO_PLAN AIS-16, U13, §4.5). Pure geometry
// in canvas px; `ManipulationOverlay` (UX-22, extended by AIS-16) runs it inside one
// `EditTransaction` and commits one `SetCuePlacement`.
//
// * Applies to a selected cue whose placement is not "track default" ([CueDragController.canDrag]:
//   the cue has its own vertical position or x). A cue on the track default keeps v1's gesture
//   (the whole track moves to a custom Y).
// * The block centre follows the finger. Horizontally it stays inside the subtitle safe margin
//   (the clamp AIS-12's `cueAnchorOf` applies, so what is stored is what is shown); vertically the
//   centre stays on the canvas.
// * Snapping (unless off): the block snaps to the top, middle and bottom safe positions (the
//   placements Top, Middle = custom 0.5 and Bottom, exactly as `cueAnchorOf` places them) and its
//   centre to the horizontal centre (x inherits again), within 8 view px with a pointer and 12 on
//   touch. Guides are the safe lines (top/bottom), the centre lines (middle, centre x); the overlay
//   fires the v1 snap haptic (`SnapEngagement`) when one engages.
// * The alignment of the cue's placement is kept.
// * Semantics (§4.5): "Move caption up / down / to top / to middle / to bottom" through
//   [CueDragController.stepped].

/// Dragging a caption on the preview to place it (AI_STUDIO_PLAN §4.4, AIS-16).
library;

import 'package:flutter/foundation.dart';
import 'package:dovo_editor_core/eval.dart' show subtitleSafeMargin;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show SetCuePlacement;
import 'package:dovo_render/plan.dart';

import 'snap_guides.dart';

/// History label and semantics of the cue drag (AIS-16, §4.5).
abstract final class CueDragStrings {
  /// History label of a drag or a semantics step.
  static const String moveCaption = 'Move caption';

  /// Semantics label of a selected caption with its own placement.
  static const String selectedCaption = 'Selected caption, drag to place it';

  /// Semantics action: move up.
  static const String moveUp = 'Move caption up';

  /// Semantics action: move down.
  static const String moveDown = 'Move caption down';

  /// Semantics action: to the top safe position.
  static const String toTop = 'Move caption to top';

  /// Semantics action: to the middle.
  static const String toMiddle = 'Move caption to middle';

  /// Semantics action: to the bottom safe position.
  static const String toBottom = 'Move caption to bottom';
}

/// Snap tolerances of the cue drag (AIS-16: 8/12 px).
abstract final class CueDragSnap {
  /// Tolerance in view px with a mouse, trackpad or stylus.
  static const double pointerTolerance = 8;

  /// Tolerance in view px on touch.
  static const double touchTolerance = 12;

  /// The view-px tolerance for the input kind.
  static double toleranceFor({required bool touch}) => touch ? touchTolerance : pointerTolerance;

  /// Step of "Move caption up / down" as a canvas-height fraction.
  static const double step = 0.02;
}

/// The vertical snap positions of a caption.
enum CueSnapPosition {
  /// The top safe position (`TopSubtitlePosition`).
  top,

  /// The middle (`CustomSubtitlePosition(0.5)`).
  middle,

  /// The bottom safe position (`BottomSubtitlePosition`).
  bottom,
}

/// One state of a cue drag: where the block centre is, the placement to store and the guides.
@immutable
final class CueDragFrame {
  /// Creates a frame.
  const CueDragFrame({required this.center, required this.placement, this.guides = const {}, this.vertical, this.centredX = false});

  /// Block centre in canvas px.
  final Offset2 center;

  /// The placement to store (`SetCuePlacement`).
  final CuePlacement placement;

  /// Guides to draw while snapped.
  final Set<SnapGuide> guides;

  /// The vertical snap position held, or null.
  final CueSnapPosition? vertical;

  /// Whether the centre snapped to the horizontal centre.
  final bool centredX;

  @override
  String toString() => 'CueDragFrame($center, ${vertical?.name ?? 'free'}${centredX ? ', centred' : ''})';
}

/// The cue drag of one gesture (file header).
class CueDragController {
  /// Creates the drag of [cue] (block of [block] canvas px whose centre starts at [start]) on a
  /// canvas of [canvas] px.
  CueDragController({required this.cue, required this.canvas, required this.block, required this.start})
      : initial = cue.placement ?? const CuePlacement();

  /// Whether a drag of [cue] places the cue itself: its placement is not "track default".
  static bool canDrag(TimelineItem? cue) {
    if (cue is! SubtitleCue) return false;
    final p = cue.placement;
    return p != null && (p.vertical != null || p.x != null);
  }

  /// The cue.
  final SubtitleCue cue;

  /// Canvas size in px.
  final Size2 canvas;

  /// Block size in canvas px.
  final Size2 block;

  /// Block centre at the start of the drag (canvas px).
  final Offset2 start;

  /// The placement before the drag.
  final CuePlacement initial;

  /// The centre y of the block at [position] (as `cueAnchorOf` places it).
  double yOf(CueSnapPosition position) {
    final margin = subtitleSafeMargin * canvas.height;
    return switch (position) {
      CueSnapPosition.top => margin + block.height / 2,
      CueSnapPosition.middle => canvas.height / 2,
      CueSnapPosition.bottom => canvas.height - margin - block.height / 2,
    };
  }

  /// The guide shown while snapped to [position].
  SnapGuide guideOf(CueSnapPosition position) {
    final margin = subtitleSafeMargin * canvas.height;
    return switch (position) {
      CueSnapPosition.top => SnapGuide(SnapAxis.horizontal, margin, SnapTargetKind.safeMargin),
      CueSnapPosition.middle => SnapGuide(SnapAxis.horizontal, canvas.height / 2, SnapTargetKind.center),
      CueSnapPosition.bottom => SnapGuide(SnapAxis.horizontal, canvas.height - margin, SnapTargetKind.safeMargin),
    };
  }

  /// The guide of the horizontal centre.
  SnapGuide get centreGuide => SnapGuide(SnapAxis.vertical, canvas.width / 2, SnapTargetKind.center);

  /// The horizontal range of the block centre (inside the safe margin; the centre when the block is
  /// wider than the safe area).
  (double, double) get xRange {
    final margin = subtitleSafeMargin * canvas.width;
    final lo = margin + block.width / 2;
    final hi = canvas.width - margin - block.width / 2;
    return lo <= hi ? (lo, hi) : (canvas.width / 2, canvas.width / 2);
  }

  /// The frame for the unsnapped block centre [raw] with snapping within [tolerance] canvas px
  /// (none when [snapping] is false or the tolerance is not positive).
  CueDragFrame frameAt(Offset2 raw, {required double tolerance, bool snapping = true}) {
    final snap = snapping && tolerance > 0;
    final (lo, hi) = xRange;
    var cx = raw.dx.clamp(lo, hi).toDouble();
    var cy = raw.dy.clamp(0.0, canvas.height).toDouble();
    final guides = <SnapGuide>{};
    var centred = false;
    CueSnapPosition? vertical;
    if (snap) {
      final mid = canvas.width / 2;
      if ((raw.dx - mid).abs() <= tolerance && lo <= mid && mid <= hi) {
        cx = mid;
        centred = true;
        guides.add(centreGuide);
      }
      double? best;
      for (final p in CueSnapPosition.values) {
        final d = (yOf(p) - raw.dy).abs();
        if (d <= tolerance && (best == null || d < best)) {
          best = d;
          vertical = p;
        }
      }
      if (vertical != null) {
        cy = yOf(vertical);
        guides.add(guideOf(vertical));
      }
    }
    final SubtitlePosition v = switch (vertical) {
      CueSnapPosition.top => SubtitlePosition.top,
      CueSnapPosition.middle => const CustomSubtitlePosition(0.5),
      CueSnapPosition.bottom => SubtitlePosition.bottom,
      null => CustomSubtitlePosition((cy / canvas.height).clamp(0.0, 1.0)),
    };
    final double? x = centred ? null : (cx / canvas.width).clamp(minCuePlacementX, maxCuePlacementX).toDouble();
    return CueDragFrame(
      center: Offset2(cx, cy),
      placement: CuePlacement(vertical: v, x: x, align: initial.align),
      guides: guides,
      vertical: vertical,
      centredX: centred,
    );
  }

  /// The frame after moving the start centre by [delta] canvas px.
  CueDragFrame frameBy(Offset2 delta, {required double tolerance, bool snapping = true}) =>
      frameAt(start + delta, tolerance: tolerance, snapping: snapping);

  /// The placement of a semantics step: to [to], or by [dy] canvas-height fractions (custom Y),
  /// keeping x and the alignment.
  CuePlacement stepped({CueSnapPosition? to, double dy = 0}) {
    final SubtitlePosition v = switch (to) {
      CueSnapPosition.top => SubtitlePosition.top,
      CueSnapPosition.middle => const CustomSubtitlePosition(0.5),
      CueSnapPosition.bottom => SubtitlePosition.bottom,
      null => CustomSubtitlePosition((start.dy / canvas.height + dy).clamp(0.0, 1.0)),
    };
    return CuePlacement(vertical: v, x: initial.x, align: initial.align);
  }

  /// The command storing [placement] on the cue.
  SetCuePlacement commandFor(CuePlacement placement) => SetCuePlacement({cue.id}, placement);
}
