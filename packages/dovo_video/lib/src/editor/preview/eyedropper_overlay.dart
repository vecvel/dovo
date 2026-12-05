// OWNER: UX-23
//
// Colour sampling on the preview (ux.md §7.5). The eyedropper is started by a caller (the chroma
// key panel, a colour field's eyedropper button) through `PreviewToolController.pickColor`; this
// overlay covers the preview while it runs. The reticle, the swatch, the banner with Cancel and the
// 15 Hz throttle are the kit's eyedropper (DovoEyedropperLayer); this file adds the editor's part:
//
// * The view point maps through the clip's box at the playhead and its crop to a normalized
//   **source** point (`eyedropperSourcePoint`); `preview.sampleColor(item, point)` averages 3×3
//   source pixels before the chroma key (D-08), so the key and the eyedropper agree. Points outside
//   the clip are skipped.
// * Esc/back (the cancel-gesture step) cancels; assistive technology samples the clip's centre.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_video/core/eval.dart' show boxAt;
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../app/editor_providers.dart';
import '../editor_lifecycle.dart';
import '../editor_scope.dart';
import 'canvas_geometry.dart';

/// The normalized, display-oriented source point of [item] under the view point [view] at
/// timeline time [t]: through the clip's box (position, scale, rotation and flips at [t]) and its
/// crop. Null when the point is outside the clip or the clip has no box.
Offset? eyedropperSourcePoint(EditProject project, ItemId item, TimeUs t, CanvasGeometry geometry, Offset view) {
  final clip = project.index.item(item);
  if (clip is! MediaClip || clip.visual == null || geometry.isEmpty) return null;
  final box = boxAt(project, item, t);
  final n = box?.toLocalNormalized(geometry.toCanvas2(view));
  if (n == null) return null;
  const eps = 1e-9;
  if (n.dx < -eps || n.dx > 1 + eps || n.dy < -eps || n.dy > 1 + eps) return null;
  final crop = clip.visual!.crop;
  return Offset(
    crop.left + n.dx.clamp(0.0, 1.0) * (crop.right - crop.left),
    crop.top + n.dy.clamp(0.0, 1.0) * (crop.bottom - crop.top),
  );
}

/// Colour sampling on the preview (ux.md §7.5).
class EyedropperOverlay extends ConsumerStatefulWidget {
  /// Creates the overlay sampling [item]; [onDone] receives the picked colour (null: cancelled).
  const EyedropperOverlay({super.key, required this.geometry, required this.item, required this.onDone, this.onSample});

  /// The canvas mapping of the preview.
  final CanvasGeometry geometry;

  /// The clip whose source is sampled.
  final ItemId item;

  /// Receives the picked colour, or null when cancelled.
  final ValueChanged<Color?> onDone;

  /// Receives every colour sampled while dragging.
  final ValueChanged<Color>? onSample;

  @override
  ConsumerState<EyedropperOverlay> createState() => _EyedropperOverlayState();
}

class _EyedropperOverlayState extends ConsumerState<EyedropperOverlay> {
  final GlobalKey<DovoEyedropperLayerState> _layer = GlobalKey();
  late final EditorBackHandler _back = EditorBackHandler(EditorBackStep.cancelGesture, () => _layer.currentState?.cancel() ?? false);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _back.attach(context);
  }

  @override
  void dispose() {
    _back.dispose();
    super.dispose();
  }

  Future<Color?> _sample(Offset view) async {
    final source = _sourceAt(view);
    final preview = ref.read(editorSessionProvider(EditorScope.idOf(context))).preview;
    if (source == null || preview == null) return null;
    return preview.sampleColor(widget.item, source);
  }

  Offset? _sourceAt(Offset view) {
    final id = EditorScope.idOf(context);
    final project = ref.read(editorControllerProvider(id)).project;
    if (project == null) return null;
    return eyedropperSourcePoint(project, widget.item, ref.read(playheadProvider(id)).value, widget.geometry, view);
  }

  Offset? _clipCentre(Size _) {
    final id = EditorScope.idOf(context);
    final project = ref.read(editorControllerProvider(id)).project;
    final box = project == null ? null : boxAt(project, widget.item, ref.read(playheadProvider(id)).value);
    return box == null ? null : widget.geometry.toView2(box.center);
  }

  @override
  Widget build(BuildContext context) => DovoEyedropperLayer(
        key: _layer,
        sample: _sample,
        onDone: widget.onDone,
        onSample: widget.onSample,
        centre: _clipCentre,
      );
}
