// Combine photos (ENGINE_TODO §3D photo tools): two or more photos made into one picture, side by
// side, stacked or in a grid, in the order of the strip (hold a photo to move it). Options: the
// cells' shape, whether each photo fills its cell or fits in it, the spacing, the outer margin,
// rounded corners, the background and the size.
//
// The size comes from the photos: cells as large as the photos' typical size (their median), the
// whole at most 50 MP and 16 384 pixels a side; Large, Medium and Small cap the long side. Spacing,
// margin and corners are fractions of that typical size, so they look the same at every size; the
// options show them in pixels of the picture saved.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_framing.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_result.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';
import 'photo_layout.dart';

/// Combine photos, for the catalog.
const combinePhotosTool = QuickToolDefinition(
  id: QuickToolId.combine,
  title: 'Combine photos',
  description: 'Side by side, stacked or a grid',
  icon: DovoIcons.collage,
  keywords: ['collage', 'merge', 'join', 'stitch', 'grid', 'side by side', 'stack', 'layout', 'montage'],
  inputs: QuickToolInputs.several,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<CombineSettings>(tool: tool, spec: const CombinePhotosSpec(), inputs: inputs);

/// How the photos are arranged.
enum CombineArrangement {
  /// In a row.
  sideBySide('Side by side'),

  /// In a column.
  stacked('Stacked'),

  /// Rows and columns.
  grid('Grid');

  const CombineArrangement(this.label);

  /// The chip label.
  final String label;
}

/// The cells' shape.
enum CombineShape {
  /// Each photo's own (a grid takes the first photo's).
  photos('As photos', null),

  /// Square.
  square('Square', 1),

  /// 4:3.
  landscape('4:3', 4 / 3),

  /// 3:4.
  portrait('3:4', 3 / 4),

  /// 16:9.
  wide('16:9', 16 / 9);

  const CombineShape(this.label, this.ratio);

  /// The chip label.
  final String label;

  /// Width over height (null: the photos').
  final double? ratio;
}

/// What shows between and around the photos.
enum CombineBackground {
  /// White.
  white('White', ImageColour.white),

  /// Black.
  black('Black', ImageColour.black),

  /// Mid grey.
  grey('Grey', ImageColour(0.5, 0.5, 0.5)),

  /// A colour of the user's ([CombineSettings.backgroundColour]).
  custom('Colour', ImageColour.white),

  /// Nothing (white in a JPEG).
  clear('Clear', ImageColour.transparent);

  const CombineBackground(this.label, this.colour);

  /// The chip label.
  final String label;

  /// The colour.
  final ImageColour colour;
}

/// The picture's size.
enum CombineSize {
  /// As large as the photos make it.
  full('Full', null),

  /// At most 4096 pixels on the long side.
  large('Large', 4096),

  /// At most 2048.
  medium('Medium', 2048),

  /// At most 1080.
  small('Small', 1080);

  const CombineSize(this.label, this.longSide);

  /// The chip label.
  final String label;

  /// The long side's limit (null: none but the engine's).
  final int? longSide;
}

/// Combine's settings.
@immutable
final class CombineSettings {
  /// The settings; spacing, margin are fractions of the photos' typical size, radius of a cell's
  /// short side (0.5: round).
  const CombineSettings({
    this.arrangement = CombineArrangement.sideBySide,
    this.columns,
    this.shape = CombineShape.photos,
    this.fit = QuickCellFit.fill,
    this.fits = const {},
    this.spacing = 0.02,
    this.margin = 0,
    this.radius = 0,
    this.background = CombineBackground.white,
    this.backgroundColour = const Color(0xFF1C1C1E),
    this.size = CombineSize.full,
    this.framings = const {},
  });

  /// How the photos are arranged.
  final CombineArrangement arrangement;

  /// A grid's columns (null: about square).
  final int? columns;

  /// The cells' shape.
  final CombineShape shape;

  /// How photos sit in their cells unless [fits] says otherwise.
  final QuickCellFit fit;

  /// Photos that sit otherwise.
  final Map<QuickToolInput, QuickCellFit> fits;

  /// The space between photos.
  final double spacing;

  /// The space around them.
  final double margin;

  /// The corners' radius.
  final double radius;

  /// The background.
  final CombineBackground background;

  /// The colour behind, for [CombineBackground.colour].
  final Color backgroundColour;

  /// The colour behind, as the engine paints it.
  ImageColour get backgroundImageColour => background == CombineBackground.custom
      ? ImageColour(backgroundColour.r, backgroundColour.g, backgroundColour.b)
      : background.colour;

  /// The size.
  final CombineSize size;

  /// The part of each filling photo its cell shows, where moved from the middle.
  final Map<QuickToolInput, QuickFraming> framings;

  /// How [photo] sits in its cell.
  QuickCellFit fitOf(QuickToolInput photo) => fits[photo] ?? fit;

  /// The part of [photo] its cell shows when it fills it.
  QuickFraming framingOf(QuickToolInput photo) => framings[photo] ?? QuickFraming.centred;

  /// A copy with the fields given.
  CombineSettings copyWith({
    CombineArrangement? arrangement,
    int? columns,
    CombineShape? shape,
    QuickCellFit? fit,
    Map<QuickToolInput, QuickCellFit>? fits,
    double? spacing,
    double? margin,
    double? radius,
    CombineBackground? background,
    Color? backgroundColour,
    CombineSize? size,
    Map<QuickToolInput, QuickFraming>? framings,
  }) =>
      CombineSettings(
        arrangement: arrangement ?? this.arrangement,
        columns: columns ?? this.columns,
        shape: shape ?? this.shape,
        fit: fit ?? this.fit,
        fits: fits ?? this.fits,
        spacing: spacing ?? this.spacing,
        margin: margin ?? this.margin,
        radius: radius ?? this.radius,
        background: background ?? this.background,
        backgroundColour: backgroundColour ?? this.backgroundColour,
        size: size ?? this.size,
        framings: framings ?? this.framings,
      );
}

/// Keys of Combine's options (tests).
abstract final class CombineKeys {
  /// An arrangement chip.
  static ValueKey<String> arrangement(CombineArrangement a) => ValueKey('combine-arrangement-${a.name}');

  /// The grid's columns.
  static const columns = ValueKey('combine-columns');

  /// A shape chip.
  static ValueKey<String> shape(CombineShape s) => ValueKey('combine-shape-${s.name}');

  /// A fill-or-fit chip: the photo on screen's, or every photo's.
  static ValueKey<String> fit(QuickCellFit f, {bool all = false}) => ValueKey('combine-fit-${all ? 'all-' : ''}${f.name}');

  /// The sliders.
  static const spacing = ValueKey('combine-spacing');
  static const margin = ValueKey('combine-margin');
  static const radius = ValueKey('combine-radius');

  /// A background chip.
  static ValueKey<String> background(CombineBackground b) => ValueKey('combine-background-${b.name}');

  /// The background colour row.
  static const backgroundColour = ValueKey('combine-background-colour');

  /// A size chip.
  static ValueKey<String> size(CombineSize s) => ValueKey('combine-size-${s.name}');

  /// A filled cell on the preview, where its photo is moved (by the photo's place in the strip).
  static ValueKey<String> cell(int photo) => ValueKey('combine-cell-$photo');
}

/// The engine's limits for one picture the tool makes.
const double _maxPixels = 50e6;
const double _maxSide = 16384;

/// A combination: its layout in full-size pixels, the scale it is saved at, and the photos'
/// typical size (what spacing and margin are fractions of).
typedef CombineLayout = ({QuickLayout layout, double scale, double unit});

/// The layout of [photos] (each its chain input, what it says and how it sits) with [s], each
/// filling photo showing the part [framings] gives for its input; null without photos.
CombineLayout? combineLayout(List<(int, ImageFileInfo, QuickCellFit)> photos, CombineSettings s, {Map<int, QuickFraming> framings = const {}}) {
  final usable = [
    for (final p in photos)
      if (p.$2.displayWidth > 0 && p.$2.displayHeight > 0) p
  ];
  final n = usable.length;
  if (n == 0) return null;
  double aspect(ImageFileInfo i) => i.displayWidth / i.displayHeight;
  final unit = quickMedian([for (final (_, i, _) in usable) math.sqrt(i.displayWidth * i.displayHeight.toDouble())]);
  final arrangement = n < 3 && s.arrangement == CombineArrangement.grid ? CombineArrangement.sideBySide : s.arrangement;
  final ratio = s.shape.ratio ?? (arrangement == CombineArrangement.grid ? aspect(usable.first.$2) : null);
  // Uniform cells for a grid or a chosen shape; otherwise each photo's own, at a common height
  // (side by side) or width (stacked).
  final List<(double, double)> cells;
  if (ratio != null) {
    final r = math.sqrt(ratio);
    cells = List.filled(n, (unit * r, unit / r));
  } else if (arrangement == CombineArrangement.sideBySide) {
    final h = quickMedian([for (final (_, i, _) in usable) i.displayHeight.toDouble()]);
    cells = [for (final (_, i, _) in usable) (h * aspect(i), h)];
  } else {
    final w = quickMedian([for (final (_, i, _) in usable) i.displayWidth.toDouble()]);
    cells = [for (final (_, i, _) in usable) (w, w / aspect(i))];
  }
  final gap = s.spacing * unit;
  final margin = s.margin * unit;
  final boxes = <QuickBox>[];
  double width, height;
  switch (arrangement) {
    case CombineArrangement.sideBySide:
      final rowH = cells.map((c) => c.$2).reduce(math.max);
      var x = margin;
      for (final (w, h) in cells) {
        boxes.add((x: x, y: margin + (rowH - h) / 2, w: w, h: h));
        x += w + gap;
      }
      (width, height) = (x - gap + margin, rowH + margin * 2);
    case CombineArrangement.stacked:
      final colW = cells.map((c) => c.$1).reduce(math.max);
      var y = margin;
      for (final (w, h) in cells) {
        boxes.add((x: margin + (colW - w) / 2, y: y, w: w, h: h));
        y += h + gap;
      }
      (width, height) = (colW + margin * 2, y - gap + margin);
    case CombineArrangement.grid:
      final cols = combineColumns(n, s.columns);
      final rows = (n / cols).ceil();
      final (cw, ch) = cells.first;
      for (var i = 0; i < n; i++) {
        final row = i ~/ cols;
        final inRow = math.min(cols, n - row * cols);
        // A short last row sits in the middle.
        final shift = (cols - inRow) * (cw + gap) / 2;
        boxes.add((x: margin + shift + (i % cols) * (cw + gap), y: margin + row * (ch + gap), w: cw, h: ch));
      }
      (width, height) = (margin * 2 + cols * cw + (cols - 1) * gap, margin * 2 + rows * ch + (rows - 1) * gap);
  }
  final shortest = cells.map((c) => math.min(c.$1, c.$2)).reduce(math.min);
  final layout = QuickLayout(
    width: width,
    height: height,
    background: s.backgroundImageColour,
    radius: s.radius * shortest,
    placements: [
      for (var i = 0; i < n; i++)
        QuickPlacement(input: usable[i].$1, info: usable[i].$2, cell: boxes[i], fit: usable[i].$3, framing: framings[usable[i].$1] ?? QuickFraming.centred),
    ],
  );
  final long = math.max(width, height);
  var scale = math.min(1.0, math.min(math.sqrt(_maxPixels / (width * height)), _maxSide / long));
  if (s.size.longSide case final side?) scale = math.min(scale, side / long);
  return (layout: layout, scale: scale, unit: unit);
}

/// A grid's columns for [n] photos: [chosen], or about square; always 2 to n - 1.
int combineColumns(int n, int? chosen) => (chosen ?? math.sqrt(n).ceil()).clamp(2, math.max(2, n - 1));

/// Combine's logic.
final class CombinePhotosSpec extends QuickToolSpec<CombineSettings> {
  /// The spec.
  const CombinePhotosSpec();

  @override
  bool get readsAllPhotos => true;

  @override
  bool get reorderable => true;

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(details: false);

  /// Two or three photos side by side, more in a grid.
  @override
  CombineSettings initialSettings(QuickToolContext context) =>
      CombineSettings(arrangement: context.photos.length > 3 ? CombineArrangement.grid : CombineArrangement.sideBySide);

  @override
  String actionLabel(int photos) => 'Combine ${quickPhotoCount(photos)}';

  @override
  String get runningLabel => 'Combining';

  List<(int, ImageFileInfo, QuickCellFit)> _photos(QuickToolContext context, CombineSettings s) => [
        for (var i = 0; i < context.photos.length; i++)
          if (context.infoOf(i) case final info?) (i, info, s.fitOf(context.photos[i])),
      ];

  /// Each photo's framing by its place in the strip.
  Map<int, QuickFraming> _framings(QuickToolContext context, CombineSettings s) => {
        for (var i = 0; i < context.photos.length; i++)
          if (s.framings[context.photos[i]] case final f?) i: f,
      };

  @override
  Widget? options(BuildContext context, QuickToolContext tool, CombineSettings settings, ValueChanged<CombineSettings> update) {
    final s = settings;
    final photos = _photos(tool, s);
    final combined = combineLayout(photos, s);
    final n = tool.photos.length;
    final grid = s.arrangement == CombineArrangement.grid && n >= 3;
    final uniform = grid || s.shape.ratio != null;
    String px(double fraction) => '${(fraction * (combined?.unit ?? 0) * (combined?.scale ?? 0)).round()} px';
    final current = tool.photo;
    final currentFit = s.fitOf(current);
    final maxColumns = math.max(2, n - 1);
    final columns = combineColumns(n, s.columns);
    final size = combined?.layout.sizeAt(combined.scale);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Layout',
          caption: 'Drag a photo in the preview to move it in its cell, pinch to zoom, double-tap to centre.',
          child: DovoExportChoices(
            choices: [
              for (final a in CombineArrangement.values)
                if (a != CombineArrangement.grid || n >= 3)
                  DovoExportChoice(
                    key: CombineKeys.arrangement(a),
                    label: a.label,
                    selected: a == s.arrangement || (a == CombineArrangement.sideBySide && s.arrangement == CombineArrangement.grid && n < 3),
                    onTap: () => update(s.copyWith(arrangement: a)),
                  ),
            ],
          ),
        ),
        if (grid && maxColumns > 2)
          QuickSliderRow(
            key: CombineKeys.columns,
            label: 'Columns',
            value: columns.toDouble(),
            min: 2,
            max: maxColumns.toDouble(),
            divisions: maxColumns - 2,
            valueText: '$columns × ${(n / columns).ceil()}',
            onChanged: (v) => update(s.copyWith(columns: v.round())),
          ),
        DovoExportOptionRow(
          label: 'Cells',
          caption: s.shape == CombineShape.photos ? (grid ? 'Shaped like the first photo.' : 'Each photo keeps its shape.') : null,
          child: DovoExportChoices(
            choices: [
              for (final shape in CombineShape.values)
                DovoExportChoice(key: CombineKeys.shape(shape), label: shape.label, selected: shape == s.shape, onTap: () => update(s.copyWith(shape: shape))),
            ],
          ),
        ),
        if (uniform)
          DovoExportOptionRow(
            label: 'Fill or fit',
            caption:
                'Photo ${tool.current + 1}: ${currentFit == QuickCellFit.fill ? 'cropped to its cell' : 'all of it shown'}. Choose another photo above to set it.',
            child: DovoExportChoices(
              choices: [
                for (final f in QuickCellFit.values)
                  DovoExportChoice(
                    key: CombineKeys.fit(f),
                    label: f.label,
                    selected: f == currentFit,
                    onTap: () => update(s.copyWith(fits: {...s.fits, current: f})),
                  ),
                for (final f in QuickCellFit.values)
                  DovoExportChoice(
                    key: CombineKeys.fit(f, all: true),
                    label: 'All ${f.label.toLowerCase()}',
                    selected: tool.photos.every((p) => s.fitOf(p) == f),
                    onTap: () => update(s.copyWith(fit: f, fits: const {})),
                  ),
              ],
            ),
          ),
        QuickSliderRow(
          key: CombineKeys.spacing,
          label: 'Spacing',
          value: s.spacing * 1000,
          min: 0,
          max: 100,
          divisions: 50,
          valueText: px(s.spacing),
          onChanged: (v) => update(s.copyWith(spacing: v / 1000)),
        ),
        QuickSliderRow(
          key: CombineKeys.margin,
          label: 'Margin',
          value: s.margin * 1000,
          min: 0,
          max: 100,
          divisions: 50,
          valueText: px(s.margin),
          onChanged: (v) => update(s.copyWith(margin: v / 1000)),
        ),
        QuickSliderRow(
          key: CombineKeys.radius,
          label: 'Corners',
          value: s.radius * 100,
          min: 0,
          max: 50,
          divisions: 50,
          valueText: s.radius == 0 ? 'Square' : '${(s.radius * 100).round()}%',
          onChanged: (v) => update(s.copyWith(radius: v / 100)),
        ),
        DovoExportOptionRow(
          label: 'Background',
          caption: s.background == CombineBackground.clear ? 'Clear needs PNG, HEIC, GIF or TIFF; a JPEG gets white.' : null,
          child: DovoExportChoices(
            choices: [
              for (final b in CombineBackground.values)
                DovoExportChoice(key: CombineKeys.background(b), label: b.label, selected: b == s.background, onTap: () => update(s.copyWith(background: b))),
            ],
          ),
        ),
        if (s.background == CombineBackground.custom)
          QuickSettingsGroup(children: [
            QuickColorTile(
              key: CombineKeys.backgroundColour,
              label: 'Background colour',
              color: s.backgroundColour,
              onChanged: (c) => update(s.copyWith(backgroundColour: c)),
            ),
          ]),
        DovoExportOptionRow(
          label: 'Size',
          caption: size == null ? null : '${size.$1} × ${size.$2} pixels',
          child: DovoExportChoices(
            choices: [
              for (final z in CombineSize.values)
                DovoExportChoice(key: CombineKeys.size(z), label: z.label, selected: z == s.size, onTap: () => update(s.copyWith(size: z))),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget? previewView(BuildContext context, QuickToolContext tool, CombineSettings settings, ValueChanged<CombineSettings> update, QuickPreviewView card) {
    final combined = combineLayout(_photos(tool, settings), settings);
    if (combined == null) return null;
    final layout = combined.layout;
    return card.withOverlay(QuickFramingStage(
      aspect: layout.width / layout.height,
      label: 'Combined preview. Drag a photo to move it in its cell, pinch to zoom, double-tap to centre.',
      slots: [
        for (final p in layout.placements)
          if (p.fit == QuickCellFit.fill)
            QuickFrameSlot<QuickFraming>(
              key: CombineKeys.cell(p.input),
              rect: Rect.fromLTWH(p.cell.x / layout.width, p.cell.y / layout.height, p.cell.w / layout.width, p.cell.h / layout.height),
              value: settings.framingOf(tool.photos[p.input]),
              move: (f, g) => f.moved(p.info.displayWidth, p.info.displayHeight, p.cell.w / p.cell.h, dx: g.dx, dy: g.dy, zoomBy: g.zoomBy, focal: g.focal),
              centred: QuickFraming.centred,
              lerp: QuickFraming.lerp,
              onChanged: (f) => update(settings.copyWith(framings: {...settings.framings, tool.photos[p.input]: f})),
            ),
      ],
    ));
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, CombineSettings settings, QuickOutputSettings output) {
    final s = settings;
    final photos = _photos(context, s);
    final combined = combineLayout(photos, s, framings: _framings(context, s));
    if (combined == null) return null;
    final (layout, scale) = (combined.layout, combined.scale);
    final shown = math.min(scale, layout.scaleFor(quickPreviewMaxPixels));
    final size = layout.sizeAt(scale);
    final canvas = quickCanvasInfo(size.$1, size.$2);
    return QuickPreviewRequest.onCopies(
      inputs: [for (final p in layout.placements) context.photos[p.input]],
      // The copies are the chain's inputs, in placement order; the layout keeps the photos' sizes.
      build: (copies) => _reindexed(layout).chainAt(shown, copies: true, inputs: copies, extra: output.formatOps(canvas)),
      copyPixels: layout.largestPhotoAt(shown),
      saveAs: output.imageOutput(canvas, still: true),
      size: size,
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, CombineSettings settings, QuickOutputSettings output) {
    final s = settings;
    final readable = [
      for (var i = 0; i < context.photos.length; i++)
        if (context.infoOf(i) != null) i
    ];
    if (readable.length < 2) return const [];
    return [
      QuickToolJob(
        inputs: readable,
        name: quickNameWith(context.photos[readable.first].name, 'combined'),
        chain: (infos) {
          final combined = combineLayout(
            [for (var k = 0; k < readable.length; k++) (k, infos[k], s.fitOf(context.photos[readable[k]]))],
            s,
            framings: {for (var k = 0; k < readable.length; k++) k: s.framingOf(context.photos[readable[k]])},
          )!;
          final size = combined.layout.sizeAt(combined.scale);
          final canvas = quickCanvasInfo(size.$1, size.$2);
          return combined.layout.chainAt(combined.scale, extra: output.formatOps(canvas)).savedAs(output.imageOutput(canvas, still: true));
        },
      ),
    ];
  }
}

/// [layout] with its photos numbered by their place in it (the preview hands the chain only the
/// photos it shows, in that order).
QuickLayout _reindexed(QuickLayout layout) => QuickLayout(
      width: layout.width,
      height: layout.height,
      background: layout.background,
      radius: layout.radius,
      placements: [
        for (var k = 0; k < layout.placements.length; k++) layout.placements[k].asInput(k),
      ],
    );
