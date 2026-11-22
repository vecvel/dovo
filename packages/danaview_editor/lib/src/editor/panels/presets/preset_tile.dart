// OWNER: AIS-26
//
// One tile of the style presets sheet (AI_STUDIO_PLAN §4.3 U17, D-62):
//
// * [PresetPreview]: a sample caption laid out by API-04's `TextLayoutEngine` (the app's preview
//   engine, `previewTextEngineProvider`, whose layout cache keeps every tile's block) from
//   `cueLayoutSpecOf` of the preset's values on a 1080p canvas, exactly as the preview overlay and
//   the export sprites lay a caption out. It is drawn over a neutral gradient, placed vertically as
//   the preset places captions; a karaoke preset shows its highlight on the first word.
// * [PresetTile]: the preview, the name, the "Built-in" badge, the "In use" / "Modified" /
//   "Updated since applied" chips of the track's preset, the missing-font warning badge, and the
//   tile menu (Apply to track, Rename…, Duplicate, Update with current style, Delete…). Tapping the
//   tile applies the preset.
//
// Owner rules: neutral hairline borders only, no hover or press effects, 44 px targets, the preview
// clipped to its rounded rect. Preset names are user text and never logged (rule 30).

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show CueLayoutVariant, Size2, cueAnchorOf, cueLayoutSpecOf;
import 'package:danaview_editor_core/model.dart' hide AspectRatio;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show TextLayoutEngine;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/presets_strings.dart';
import '../../contracts/content_text.dart';
import '../../preview/text_overlay_layer.dart' show previewTextEngineProvider;

/// The keys of the presets sheet (tests).
abstract final class PresetsKeys {
  /// The sheet.
  static const ValueKey<String> sheet = ValueKey<String>('presets.sheet');

  /// The tile of preset [id].
  static ValueKey<String> tile(String id) => ValueKey<String>('presets.tile.$id');

  /// The menu of preset [id].
  static ValueKey<String> menu(String id) => ValueKey<String>('presets.menu.$id');

  /// The preview of preset [id].
  static ValueKey<String> preview(String id) => ValueKey<String>('presets.preview.$id');

  /// The "Modified" chip of preset [id].
  static ValueKey<String> modified(String id) => ValueKey<String>('presets.modified.$id');

  /// The "In use" chip of preset [id].
  static ValueKey<String> inUse(String id) => ValueKey<String>('presets.inUse.$id');

  /// The "Updated since applied" chip of preset [id].
  static ValueKey<String> updated(String id) => ValueKey<String>('presets.updated.$id');

  /// The missing-font badge of preset [id].
  static ValueKey<String> missingFont(String id) => ValueKey<String>('presets.missingFont.$id');

  /// The built-in grid.
  static const ValueKey<String> builtInGrid = ValueKey<String>('presets.grid.builtIn');

  /// The user grid.
  static const ValueKey<String> userGrid = ValueKey<String>('presets.grid.user');

  /// The empty "My presets" line.
  static const ValueKey<String> empty = ValueKey<String>('presets.empty');

  /// The load failure line.
  static const ValueKey<String> error = ValueKey<String>('presets.error');

  /// The unavailable line.
  static const ValueKey<String> unavailable = ValueKey<String>('presets.unavailable');

  /// The locked-track notice.
  static const ValueKey<String> locked = ValueKey<String>('presets.locked');

  /// Save current style as preset.
  static const ValueKey<String> save = ValueKey<String>('presets.save');

  /// The style section's row.
  static const ValueKey<String> styleRow = ValueKey<String>('presets.styleRow');

  /// The style section's "Presets…" button.
  static const ValueKey<String> open = ValueKey<String>('presets.open');

  /// The style section's "Modified" chip.
  static const ValueKey<String> styleModified = ValueKey<String>('presets.styleRow.modified');
}

// -------------------------------------------------------------------------------------------------
// Preview
// -------------------------------------------------------------------------------------------------

/// The canvas a preview lays the sample out on (1920×1080).
const CanvasSpec presetPreviewCanvas = CanvasSpec();

/// The canvas width (px) one preview's width shows: a window around the caption, so a 42 pt caption
/// stays readable on a 150 px tile while the presets keep their relative sizes.
const double presetPreviewWindowPx = 640;

/// The sample cue of a preview.
SubtitleCue presetSampleCue(String text) =>
    SubtitleCue(id: const ItemId('cu_presetSample'), start: 0, duration: microsPerSecond, text: text);

/// The track data a preview lays out: [values] on a new track.
SubtitleTrackData presetPreviewData(SubtitlePresetValues values) => values.applyTo(const SubtitleTrackData());

/// Paints a preset's sample caption with [engine] (file header).
class PresetPreviewPainter extends CustomPainter {
  /// Creates the painter.
  PresetPreviewPainter({required this.engine, required this.values, required this.text});

  /// The layout engine (its cache holds the block).
  final TextLayoutEngine engine;

  /// The preset's values.
  final SubtitlePresetValues values;

  /// The sample text.
  final String text;

  /// The neutral gradient behind the caption.
  static const List<Color> gradient = [Color(0xFF55565C), Color(0xFF2A2B30), Color(0xFF15161A)];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas
      ..save()
      ..clipRect(rect)
      ..drawRect(
        rect,
        Paint()
          ..shader = ui.Gradient.linear(rect.topLeft, rect.bottomRight, gradient, const [0, 0.55, 1]),
      );
    final data = presetPreviewData(values);
    final cue = presetSampleCue(text);
    final layout = engine.layoutSpec(cueLayoutSpecOf(cue, data, presetPreviewCanvas));
    final block = layout.blockSize;
    final raster = layout.rasterSize;
    const inset = 6.0;
    final scale = [
      size.width / presetPreviewWindowPx,
      (size.width - 2 * inset) / math.max(1, raster.width),
      (size.height - 2 * inset) / math.max(1, raster.height),
    ].reduce(math.min);
    if (scale <= 0) {
      canvas.restore();
      return;
    }
    final canvasSize = Size2(presetPreviewCanvas.widthPx.toDouble(), presetPreviewCanvas.heightPx.toDouble());
    final anchor = cueAnchorOf(cue, data, Size2(block.width, block.height), canvasSize).center;
    final half = raster.height * scale / 2;
    final lo = inset + half;
    final hi = size.height - inset - half;
    final y = anchor.dy / canvasSize.height * size.height;
    final cy = lo <= hi ? y.clamp(lo, hi).toDouble() : size.height / 2;
    canvas
      ..translate(size.width / 2, cy)
      ..scale(scale);
    final origin = Offset(-block.width / 2, -block.height / 2);
    layout.paint(canvas, origin);
    if (data.karaoke.isOn) {
      final highlight = engine.layoutSpec(cueLayoutSpecOf(cue, data, presetPreviewCanvas, variant: CueLayoutVariant.karaokeHighlight));
      final wordEnd = RegExp(r'^\s*\S+').firstMatch(text)?.end ?? 0;
      highlight.paint(canvas, origin, revealCount: highlight.glyphs.where((g) => g.end <= wordEnd).length);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(PresetPreviewPainter old) => old.engine != engine || old.values != values || old.text != text;
}

/// A preset's preview (16:9), clipped to its rounded rect. Content, not chrome: no semantics.
class PresetPreview extends ConsumerWidget {
  /// Creates the preview.
  const PresetPreview({super.key, required this.values, this.text = PresetsStrings.sample});

  /// The preset's values.
  final SubtitlePresetValues values;

  /// The sample text.
  final String text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final engine = ref.watch(previewTextEngineProvider);
    return ExcludeSemantics(
      child: EditorContentTextRegion(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(DanaviewRadius.thumb),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: RepaintBoundary(
              child: CustomPaint(painter: PresetPreviewPainter(engine: engine, values: values, text: text)),
            ),
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------------------------------------------
// Tile
// -------------------------------------------------------------------------------------------------

/// What the tile menu does.
enum PresetTileAction {
  /// Apply to track.
  apply,

  /// Rename (user presets).
  rename,

  /// Duplicate.
  duplicate,

  /// Update with the track's current style (user presets).
  update,

  /// Delete (user presets).
  delete,
}

/// A preset tile (file header).
class PresetTile extends StatelessWidget {
  /// Creates a tile.
  const PresetTile({
    super.key,
    required this.preset,
    required this.width,
    required this.onAction,
    this.canApply = true,
    this.canManage = true,
    this.inUse = false,
    this.modified = false,
    this.newerRevision = false,
    this.missingFont = false,
  });

  /// The preset.
  final SubtitlePreset preset;

  /// The tile's width.
  final double width;

  /// Runs a menu action (a tap is [PresetTileAction.apply]).
  final ValueChanged<PresetTileAction> onAction;

  /// Whether the track can take the preset (unlocked, editable).
  final bool canApply;

  /// Whether the user presets can be changed (a store is wired).
  final bool canManage;

  /// Whether the track uses this preset.
  final bool inUse;

  /// Whether the track has diverged from it.
  final bool modified;

  /// Whether the preset changed after the track applied it.
  final bool newerRevision;

  /// Whether the preset's imported font is missing.
  final bool missingFont;

  @override
  Widget build(BuildContext context) {
    final id = preset.id;
    final badges = <Widget>[
      if (preset.builtIn) const DanaviewBadge(PresetsStrings.builtInBadge, color: DanaviewColors.textSecondary),
      if (inUse) DanaviewBadge(PresetsStrings.inUse, key: PresetsKeys.inUse(id), color: DanaviewColors.success, icon: DanaviewIcons.check),
      if (inUse && modified) DanaviewBadge(PresetsStrings.modified, key: PresetsKeys.modified(id), color: DanaviewColors.textPrimary),
      if (inUse && newerRevision) DanaviewBadge(PresetsStrings.updated, key: PresetsKeys.updated(id), color: DanaviewColors.textSecondary),
      if (missingFont)
        DanaviewBadge(PresetsStrings.missingFont, key: PresetsKeys.missingFont(id), color: DanaviewColors.warning, icon: DanaviewIcons.warning),
    ];
    final menu = <DanaviewMenuEntry>[
      DanaviewMenuItem(
        label: PresetsStrings.apply,
        icon: DanaviewIcons.captionStyle,
        enabled: canApply,
        onTap: () => onAction(PresetTileAction.apply),
      ),
      if (!preset.builtIn)
        DanaviewMenuItem(
          label: PresetsStrings.rename,
          icon: DanaviewIcons.rename,
          enabled: canManage,
          onTap: () => onAction(PresetTileAction.rename),
        ),
      DanaviewMenuItem(
        label: PresetsStrings.duplicate,
        icon: DanaviewIcons.duplicate,
        enabled: canManage,
        onTap: () => onAction(PresetTileAction.duplicate),
      ),
      if (!preset.builtIn)
        DanaviewMenuItem(
          label: PresetsStrings.updateFromTrack,
          icon: DanaviewIcons.update,
          enabled: canManage,
          onTap: () => onAction(PresetTileAction.update),
        ),
      if (!preset.builtIn) ...[
        const DanaviewMenuDivider(),
        DanaviewMenuItem(
          label: PresetsStrings.delete,
          icon: DanaviewIcons.delete,
          destructive: true,
          enabled: canManage,
          onTap: () => onAction(PresetTileAction.delete),
        ),
      ],
    ];
    return SizedBox(
      key: PresetsKeys.tile(id),
      width: width,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: DanaviewColors.surfaceElevated,
          shape: DanaviewDepth.shape(BorderRadius.circular(DanaviewRadius.media), side: DanaviewBorders.hairline),
        ),
        child: Padding(
          padding: const EdgeInsets.all(DanaviewSpacing.xs),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DanaviewPressable(
                onTap: canApply ? () => onAction(PresetTileAction.apply) : null,
                enabled: canApply,
                borderRadius: BorderRadius.circular(DanaviewRadius.thumb),
                semanticLabel: PresetsStrings.tileSemantics(
                  preset.name,
                  builtIn: preset.builtIn,
                  current: inUse,
                  diverged: modified,
                  fontMissing: missingFont,
                ),
                tooltip: missingFont ? PresetsStrings.missingFontHint : PresetsStrings.apply,
                child: PresetPreview(key: PresetsKeys.preview(id), values: preset.values),
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(start: DanaviewSpacing.xs, top: DanaviewSpacing.sm),
                      child: ExcludeSemantics(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              preset.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: DanaviewTextStyles.rowTitle,
                            ),
                            if (badges.isNotEmpty) ...[
                              const SizedBox(height: DanaviewSpacing.xs),
                              Wrap(spacing: DanaviewSpacing.xs, runSpacing: DanaviewSpacing.xs, children: badges),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  DanaviewMenuIconTrigger(
                    key: PresetsKeys.menu(id),
                    icon: DanaviewIcons.more,
                    size: DanaviewSpacing.minTapTarget,
                    tooltip: PresetsStrings.menuOf(preset.name),
                    semanticLabel: PresetsStrings.menuOf(preset.name),
                    entries: menu,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
