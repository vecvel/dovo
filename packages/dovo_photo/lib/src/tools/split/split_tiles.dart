// Split into tiles (ENGINE_TODO §3D photo tools): each photo cut into tiles, one file per tile,
// named in reading order ("beach 1", "beach 2"…; "beach 01" from ten tiles on, so they sort).
// Two ways: a grid of rows and columns (optionally square tiles, the photo's middle cropped to fit),
// or a carousel: slices in a row for a swipeable post, each square or 4:5, from the photo's middle.
// The preview shows the cut lines and dims what is cropped away.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../combine/photo_layout.dart' show quickNameWith;
import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_result.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';

/// Split into tiles, for the catalog.
const splitTilesTool = QuickToolDefinition(
  id: QuickToolId.splitTiles,
  title: 'Split into tiles',
  description: 'A grid or a carousel of slices',
  icon: DovoIcons.splitTiles,
  keywords: ['split', 'tiles', 'grid', 'cut', 'slice', 'carousel', 'panorama', 'instagram', 'post', 'pieces'],
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<SplitSettings>(tool: tool, spec: const SplitTilesSpec(), inputs: inputs);

/// How a photo is cut.
enum SplitMode {
  /// Rows and columns.
  grid('Grid'),

  /// Slices in a row.
  carousel('Carousel');

  const SplitMode(this.label);

  /// The chip label.
  final String label;
}

/// A carousel slice's shape.
enum SplitSlice {
  /// Square.
  square('Square', 1),

  /// 4:5, upright.
  portrait('Portrait 4:5', 0.8);

  const SplitSlice(this.label, this.ratio);

  /// The chip label.
  final String label;

  /// Width over height.
  final double ratio;
}

/// Split's settings.
@immutable
final class SplitSettings {
  /// The settings.
  const SplitSettings({this.mode = SplitMode.grid, this.rows = 3, this.columns = 3, this.square = false, this.slices = 3, this.slice = SplitSlice.square});

  /// Grid or carousel.
  final SplitMode mode;

  /// A grid's rows.
  final int rows;

  /// A grid's columns.
  final int columns;

  /// Whether a grid's tiles are square (the photo's middle cropped to fit).
  final bool square;

  /// A carousel's slices.
  final int slices;

  /// A carousel slice's shape.
  final SplitSlice slice;

  /// The tiles each photo is cut into.
  int get count => mode == SplitMode.grid ? rows * columns : slices;

  /// A copy with the fields given.
  SplitSettings copyWith({SplitMode? mode, int? rows, int? columns, bool? square, int? slices, SplitSlice? slice}) => SplitSettings(
        mode: mode ?? this.mode,
        rows: rows ?? this.rows,
        columns: columns ?? this.columns,
        square: square ?? this.square,
        slices: slices ?? this.slices,
        slice: slice ?? this.slice,
      );
}

/// Keys of Split's options (tests).
abstract final class SplitKeys {
  /// A mode chip.
  static ValueKey<String> mode(SplitMode m) => ValueKey('split-mode-${m.name}');

  /// The grid's sliders and switch.
  static const rows = ValueKey('split-rows');
  static const columns = ValueKey('split-columns');
  static const square = ValueKey('split-square');

  /// The carousel's slider and shapes.
  static const slices = ValueKey('split-slices');
  static ValueKey<String> slice(SplitSlice s) => ValueKey('split-slice-${s.name}');

  /// The line saying what the tiles are.
  static const summary = ValueKey('split-summary');
}

/// A tile, in pixels of the upright photo.
typedef SplitTile = ({int x, int y, int w, int h});

/// What a [width] x [height] (upright) photo is cut into with [s]: the part used and its tiles in
/// reading order.
({SplitTile area, List<SplitTile> tiles}) splitTiles(int width, int height, SplitSettings s) {
  final (cols, rows) = s.mode == SplitMode.grid ? (s.columns, s.rows) : (s.slices, 1);
  // The aspect the used part must have (null: the whole photo).
  final ratio = switch (s.mode) {
    SplitMode.grid => s.square ? cols / rows : null,
    SplitMode.carousel => s.slices * s.slice.ratio,
  };
  var (aw, ah) = (width, height);
  if (ratio != null) {
    if (width / height > ratio) {
      aw = math.max(cols, (height * ratio).round());
    } else {
      ah = math.max(rows, (width / ratio).round());
    }
  }
  final area = (x: (width - aw) ~/ 2, y: (height - ah) ~/ 2, w: aw, h: ah);
  int at(int i, int n, int size) => (i * size / n).round();
  return (
    area: area,
    tiles: [
      for (var r = 0; r < rows; r++)
        for (var c = 0; c < cols; c++)
          (
            x: area.x + at(c, cols, aw),
            y: area.y + at(r, rows, ah),
            w: math.max(1, at(c + 1, cols, aw) - at(c, cols, aw)),
            h: math.max(1, at(r + 1, rows, ah) - at(r, rows, ah)),
          ),
    ],
  );
}

/// The name of [source]'s tile [index] (from 0) of [count]: "beach 3", or "beach 03" from ten.
String splitTileName(String source, int index, int count) {
  return quickNameWith(source, '${index + 1}'.padLeft(count >= 10 ? '$count'.length : 1, '0'));
}

/// Split's logic.
final class SplitTilesSpec extends QuickToolSpec<SplitSettings> {
  /// The spec.
  const SplitTilesSpec();

  @override
  SplitSettings initialSettings(QuickToolContext context) => const SplitSettings();

  /// A JPEG or PNG stays one; anything else becomes a JPEG.
  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => QuickOutputSettings(
        format: QuickOutputFormat.ofSource(context.info?.format ?? '') == QuickOutputFormat.png ? QuickOutputFormat.png : QuickOutputFormat.jpeg,
      );

  @override
  String actionLabel(int photos) => photos == 1 ? 'Split photo' : 'Split ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Saving tiles';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, SplitSettings settings, ValueChanged<SplitSettings> update) {
    final s = settings;
    final info = tool.info;
    final first = info == null ? null : splitTiles(info.displayWidth, info.displayHeight, s).tiles.first;
    final grid = s.mode == SplitMode.grid;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Cut into',
          child: DovoExportChoices(
            choices: [
              for (final m in SplitMode.values)
                DovoExportChoice(key: SplitKeys.mode(m), label: m.label, selected: m == s.mode, onTap: () => update(s.copyWith(mode: m))),
            ],
          ),
        ),
        if (grid) ...[
          QuickSliderRow(
            key: SplitKeys.rows,
            label: 'Rows',
            value: s.rows.toDouble(),
            min: 1,
            max: 10,
            divisions: 9,
            onChanged: (v) => update(s.copyWith(rows: v.round())),
          ),
          QuickSliderRow(
            key: SplitKeys.columns,
            label: 'Columns',
            value: s.columns.toDouble(),
            min: 1,
            max: 10,
            divisions: 9,
            onChanged: (v) => update(s.copyWith(columns: v.round())),
          ),
          const SizedBox(height: DovoSpacing.xs),
          DovoGroupedList(children: [
            DovoSwitchRow(
              key: SplitKeys.square,
              title: 'Square tiles',
              subtitle: 'Crops the photo’s middle so every tile is square',
              value: s.square,
              onChanged: (v) => update(s.copyWith(square: v)),
            ),
          ]),
          const SizedBox(height: DovoSpacing.md),
        ] else ...[
          QuickSliderRow(
            key: SplitKeys.slices,
            label: 'Slices',
            value: s.slices.toDouble(),
            min: 2,
            max: 10,
            divisions: 8,
            onChanged: (v) => update(s.copyWith(slices: v.round())),
          ),
          DovoExportOptionRow(
            label: 'Each slice',
            caption: 'Post them in order and they join up as people swipe.',
            child: DovoExportChoices(
              choices: [
                for (final sl in SplitSlice.values)
                  DovoExportChoice(key: SplitKeys.slice(sl), label: sl.label, selected: sl == s.slice, onTap: () => update(s.copyWith(slice: sl))),
              ],
            ),
          ),
        ],
        if (first != null)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: Text(
              '${s.count == 1 ? '1 tile' : '${s.count} tiles'} of about ${first.w} × ${first.h} from each photo',
              key: SplitKeys.summary,
              style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, SplitSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    final (w, h) = (info.displayWidth, info.displayHeight);
    final (:area, :tiles) = splitTiles(w, h, settings);
    final line = math.max(2.0, math.max(w, h) / 300);
    final cuts = ImagePath();
    for (final t in tiles) {
      // Each tile's left and top edge inside the used part.
      if (t.x > area.x) cuts.rect(t.x - line / 2, t.y.toDouble(), line, t.h.toDouble());
      if (t.y > area.y) cuts.rect(t.x.toDouble(), t.y - line / 2, t.w.toDouble(), line);
    }
    return QuickPreviewRequest(
      inputs: [context.photo],
      chain: ImageChain.input(ops: [
        const ImageOrient.upright(),
        if (area.w < w || area.h < h)
          ImageShape(
            ImagePath()
              ..rect(0, 0, w.toDouble(), h.toDouble())
              ..rect(area.x.toDouble(), area.y.toDouble(), area.w.toDouble(), area.h.toDouble()),
            const ImageColour(0, 0, 0, 0.6),
            rule: ImageFillRule.evenOdd,
          ),
        if (cuts.length > 0) ImageShape(cuts, const ImageColour(1, 1, 1, 0.9)),
      ]),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, SplitSettings settings, QuickOutputSettings output) => [
        for (var i = 0; i < context.photos.length; i++)
          for (var t = 0; t < settings.count; t++)
            QuickToolJob.single(
              i,
              name: splitTileName(context.photos[i].name, t, settings.count),
              chain: (info) {
                final tile = splitTiles(info.displayWidth, info.displayHeight, settings).tiles[t];
                return output.chainFor(info, ops: [ImageCrop(tile.x, tile.y, tile.w, tile.h)]);
              },
            ),
      ];
}
