// Compare two photos (ENGINE_TODO §3D photo tools): the first photo is "before", the second
// "after" (drag one in the strip to swap them, Change to pick another). Three views: a slider
// whose divider is dragged across the two, side by side, and blink (tap to switch). Under them,
// what differs: format, pixel size, file size, when taken, camera, colour profile, location,
// transparency. Saving makes one picture: the slider at its position, or the two side by side.
//
// The preview is one screen-size picture of both photos side by side, each fitted into a cell the
// size of the first; the views draw its halves, so dragging the divider or blinking needs no
// engine work.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dovo_data/domain.dart' show formatDataSize;
import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../combine/photo_layout.dart';
import '../contact_sheet/contact_sheet.dart' show contactDate;
import '../convert/convert_photo.dart' show convertSourceLabel;
import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';
import '../kit/quick_tool_zoom.dart';

/// Compare two photos, for the catalog.
const comparePhotosTool = QuickToolDefinition(
  id: QuickToolId.compare,
  title: 'Compare two photos',
  description: 'Slider, side by side or blink',
  icon: DovoIcons.compare,
  keywords: ['compare', 'difference', 'before', 'after', 'slider', 'side by side', 'blink', 'diff', 'versus'],
  inputs: QuickToolInputs.pair,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<CompareSettings>(tool: tool, spec: const ComparePhotosSpec(), inputs: inputs);

/// How the two are shown.
enum CompareView {
  /// One over the other, a divider between them.
  slider('Slider'),

  /// Next to each other.
  sideBySide('Side by side'),

  /// One at a time, a tap switching.
  blink('Blink');

  const CompareView(this.label);

  /// The chip label.
  final String label;
}

/// Compare's settings.
@immutable
final class CompareSettings {
  /// The settings; [position] is the divider's, 0 (left) to 1.
  const CompareSettings({this.view = CompareView.slider, this.position = 0.5, this.labels = true});

  /// How the two are shown.
  final CompareView view;

  /// The slider's divider.
  final double position;

  /// Whether a saved picture says which is before and after (where the device sets text).
  final bool labels;

  /// A copy with the fields given.
  CompareSettings copyWith({CompareView? view, double? position, bool? labels}) =>
      CompareSettings(view: view ?? this.view, position: position ?? this.position, labels: labels ?? this.labels);
}

/// Keys of Compare's parts (tests).
abstract final class CompareKeys {
  /// A view chip.
  static ValueKey<String> view(CompareView v) => ValueKey('compare-view-${v.name}');

  /// The views.
  static const viewer = ValueKey('compare-viewer');

  /// The labels switch.
  static const labels = ValueKey('compare-labels');

  /// The line saying what differs.
  static const summary = ValueKey('compare-summary');

  /// A row's label in the table.
  static ValueKey<String> row(String label) => ValueKey('compare-row-$label');
}

/// The two photos side by side: each in a cell the size of the first, [gap] between them, at most
/// 50 MP.
({QuickLayout layout, double scale}) compareLayout(ImageFileInfo before, ImageFileInfo after,
    {double gap = 0, ImageColour background = ImageColour.transparent}) {
  final (cw, ch) = (before.displayWidth.toDouble(), before.displayHeight.toDouble());
  final layout = QuickLayout(
    width: cw * 2 + gap,
    height: ch,
    background: background,
    placements: [
      QuickPlacement(input: 0, info: before, cell: (x: 0, y: 0, w: cw, h: ch), fit: QuickCellFit.fit),
      QuickPlacement(input: 1, info: after, cell: (x: cw + gap, y: 0, w: cw, h: ch), fit: QuickCellFit.fit),
    ],
  );
  return (layout: layout, scale: layout.scaleFor(50000000));
}

/// The saved slider picture: [after] whole, [before] up to the divider at [position], the divider.
ImageChain compareSliderChain(ImageFileInfo before, ImageFileInfo after, double position, {List<ImageOp> extra = const []}) {
  final (:layout, :scale) = compareLayout(before, after);
  final (w, h) = (math.max(1, (before.displayWidth * scale).round()), math.max(1, (before.displayHeight * scale).round()));
  final a = quickCellDrawing(layout.placements[0], scale)!;
  final b = quickCellDrawing(
      QuickPlacement(input: 1, info: after, cell: (x: 0, y: 0, w: before.displayWidth.toDouble(), h: before.displayHeight.toDouble()), fit: QuickCellFit.fit),
      scale)!;
  final x = (position.clamp(0.0, 1.0) * w).round();
  final shown = (x - a.x).clamp(0, a.w);
  final line = math.max(2.0, w / 400);
  return ImageChain.canvas(w, h, colour: ImageColour.white, alpha: false, ops: [
    ImageLayer(1, x: b.x, y: b.y, ops: b.ops),
    if (shown > 0) ImageLayer(0, x: a.x, y: a.y, ops: [...a.ops, ImageCrop(0, 0, shown, a.h)]),
    ImageShape(ImagePath()..rect(x - line / 2, 0, line, h.toDouble()), ImageColour.white),
    ImageShape(ImagePath()..ellipse(x.toDouble(), h / 2, line * 6, line * 6), ImageColour.white),
    ...extra,
  ]);
}

/// "Before" and "After" in the top corners of a [width] x [height] picture, the after one [after]
/// pixels from the left (null: at the right edge).
List<ImageOp> compareLabels(int width, int height, {double? after}) {
  final size = math.max(14.0, height / 28);
  final pad = size * 0.6;
  ImageOp pill(double x, double w) => ImageShape(ImagePath()..roundedRect(x, pad, w, size * 1.5, size * 0.4), const ImageColour(0, 0, 0, 0.55));
  final beforeW = size * 4.2;
  final afterW = size * 3.6;
  final afterX = after == null ? width - pad - afterW : after + pad;
  return [
    pill(pad, beforeW),
    ImageText('Before', x: pad, y: pad + size * 0.2, size: size, maxWidth: beforeW, align: ImageTextAlign.centre),
    pill(afterX, afterW),
    ImageText('After', x: afterX, y: pad + size * 0.2, size: size, maxWidth: afterW, align: ImageTextAlign.centre),
  ];
}

/// One row of the table: its label, each photo's value, whether they differ.
typedef CompareRow = ({String label, String before, String after, bool differs});

/// What the two say about themselves, row by row.
List<CompareRow> compareRows(ImageFileInfo a, ImageFileInfo b, {DateTime? aModified, DateTime? bModified}) {
  // Non-breaking spaces keep the size and the megapixels whole when a narrow column wraps.
  String pixels(ImageFileInfo i) => '${i.displayWidth}\u00A0×\u00A0${i.displayHeight} · ${(i.displayWidth * i.displayHeight / 1e6).toStringAsFixed(1)}\u00A0MP';
  String camera(ImageFileInfo i) => [i.make, i.model].whereType<String>().where((s) => s.trim().isNotEmpty).join(' ').trim();
  String yesNo(bool? v) => v == null ? '–' : (v ? 'Yes' : 'No');
  CompareRow row(String label, String x, String y) => (label: label, before: x.isEmpty ? '–' : x, after: y.isEmpty ? '–' : y, differs: x != y);
  return [
    row('Format', convertSourceLabel(a.format), convertSourceLabel(b.format)),
    row('Pixels', pixels(a), pixels(b)),
    row('File size', formatDataSize(a.bytes), formatDataSize(b.bytes)),
    row('Taken', contactDate(a.taken, aModified) ?? '', contactDate(b.taken, bModified) ?? ''),
    row('Camera', camera(a), camera(b)),
    row('Colour', a.hasProfile ? (a.profile ?? 'Profile') : 'None', b.hasProfile ? (b.profile ?? 'Profile') : 'None'),
    row('Location', yesNo(a.hasLocation), yesNo(b.hasLocation)),
    row('Transparency', yesNo(a.hasAlpha), yesNo(b.hasAlpha)),
    if (a.animated || b.animated) row('Frames', '${a.frames}', '${b.frames}'),
  ];
}

/// One line on how the two differ ("After is 34% smaller, 1000 × 750 instead of 4032 × 3024").
String compareSummary(ImageFileInfo a, ImageFileInfo b, List<CompareRow> rows) {
  final differing = [
    for (final r in rows)
      if (r.differs) r.label.toLowerCase()
  ];
  if (differing.isEmpty) return 'The same size, format and details.';
  final parts = <String>[];
  if (a.bytes > 0 && b.bytes > 0 && a.bytes != b.bytes) {
    final percent = ((b.bytes - a.bytes).abs() * 100 / a.bytes).round();
    if (percent > 0) parts.add('After is $percent% ${b.bytes < a.bytes ? 'smaller' : 'larger'}');
  }
  final pa = a.displayWidth * a.displayHeight, pb = b.displayWidth * b.displayHeight;
  if (pa != pb && pa > 0) parts.add('${pb < pa ? 'fewer' : 'more'} pixels');
  final rest = differing.where((d) => d != 'file size' && d != 'pixels').toList();
  if (rest.isNotEmpty) parts.add('${parts.isEmpty ? 'They differ in' : 'differs in'} ${_joined(rest)}');
  final line = parts.join(', ');
  return '${line[0].toUpperCase()}${line.substring(1)}.';
}

String _joined(List<String> words) => words.length == 1 ? words.single : '${words.sublist(0, words.length - 1).join(', ')} and ${words.last}';

/// Compare's logic.
final class ComparePhotosSpec extends QuickToolSpec<CompareSettings> {
  /// The spec.
  const ComparePhotosSpec();

  @override
  bool get readsAllPhotos => true;

  @override
  bool get reorderable => true;

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(details: false);

  @override
  CompareSettings initialSettings(QuickToolContext context) => CompareSettings(labels: context.features.text);

  @override
  String actionLabel(int photos) => 'Save comparison';

  @override
  String get runningLabel => 'Saving';

  @override
  Widget? previewView(BuildContext context, QuickToolContext tool, CompareSettings settings, ValueChanged<CompareSettings> update, QuickPreviewView card) =>
      CompareViewer(key: CompareKeys.viewer, card: card, settings: settings, onChanged: update);

  @override
  Widget? options(BuildContext context, QuickToolContext tool, CompareSettings settings, ValueChanged<CompareSettings> update) {
    final (a, b) = (tool.infoOf(0), tool.infoOf(1));
    final rows = a == null || b == null ? const <CompareRow>[] : compareRows(a, b, aModified: tool.photos[0].modifiedAt, bModified: tool.photos[1].modifiedAt);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'View',
          caption: switch (settings.view) {
            CompareView.slider => 'Drag across the photo to move the divider.',
            CompareView.sideBySide => 'Before on the left, after on the right.',
            CompareView.blink => 'Tap the photo to switch between them. Saving keeps them side by side.',
          },
          child: DovoExportChoices(
            choices: [
              for (final v in CompareView.values)
                DovoExportChoice(key: CompareKeys.view(v), label: v.label, selected: v == settings.view, onTap: () => update(settings.copyWith(view: v))),
            ],
          ),
        ),
        if (a != null && b != null) ...[
          Text(compareSummary(a, b, rows), key: CompareKeys.summary, style: DovoFlowText.section.copyWith(color: DovoColors.textPrimary)),
          const SizedBox(height: DovoSpacing.sm),
          _CompareTable(rows: rows),
          const SizedBox(height: DovoSpacing.md),
        ],
        if (tool.features.text)
          QuickSettingsGroup(children: [
            DovoSwitchRow(
              key: CompareKeys.labels,
              title: 'Label the saved picture',
              subtitle: '“Before” and “After” in its corners',
              value: settings.labels,
              onChanged: (v) => update(settings.copyWith(labels: v)),
            ),
          ]),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, CompareSettings settings, QuickOutputSettings output) {
    final (a, b) = (context.infoOf(0), context.infoOf(1));
    if (a == null || b == null || context.photos.length < 2) return null;
    final (:layout, scale: _) = compareLayout(a, b);
    final shown = layout.scaleFor(quickPreviewMaxPixels);
    return QuickPreviewRequest.onCopies(
      inputs: [context.photos[0], context.photos[1]],
      build: (_) => layout.chainAt(shown, copies: true),
      copyPixels: layout.largestPhotoAt(shown),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, CompareSettings settings, QuickOutputSettings output) {
    if (context.photos.length < 2 || context.infoOf(0) == null || context.infoOf(1) == null) return const [];
    final labels = settings.labels && context.features.text;
    return [
      QuickToolJob(
        inputs: const [0, 1],
        name: quickNameWith(context.photos[0].name, 'compared'),
        chain: (infos) {
          final (a, b) = (infos[0], infos[1]);
          final ImageChain chain;
          if (settings.view == CompareView.slider) {
            final scale = compareLayout(a, b).scale;
            final (w, h) = ((a.displayWidth * scale).round(), (a.displayHeight * scale).round());
            chain = compareSliderChain(a, b, settings.position, extra: labels ? compareLabels(w, h) : const []);
          } else {
            final (:layout, :scale) = compareLayout(a, b, gap: a.displayWidth * 0.02, background: ImageColour.white);
            final (w, h) = layout.sizeAt(scale);
            final half = layout.placements[1].cell.x * scale;
            chain = layout.chainAt(scale, extra: labels ? compareLabels(w, h, after: half) : const []);
          }
          final (w, h) = (math.max(1, a.displayWidth), math.max(1, a.displayHeight));
          return chain.savedAs(output.imageOutput(quickCanvasInfo(w, h), still: true));
        },
      ),
    ];
  }
}

/// The table of what each photo says, the rows that differ in full white.
class _CompareTable extends StatelessWidget {
  const _CompareTable({required this.rows});

  final List<CompareRow> rows;

  @override
  Widget build(BuildContext context) {
    // The section labels' size, so the table sits with the options around it.
    final plain = DovoFlowText.section;
    final head = plain.copyWith(fontWeight: FontWeight.w600);
    TableRow line(String label, String a, String b, {Key? key, required bool differs, bool header = false}) {
      final value = header ? head : (differs ? plain.copyWith(color: DovoColors.textPrimary, fontWeight: FontWeight.w600) : plain);
      Widget cell(String text, TextStyle style, {Key? key}) => Padding(
            padding: const EdgeInsets.only(right: DovoSpacing.sm, bottom: DovoSpacing.xs),
            child: Text(text, key: key, style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
          );
      return TableRow(children: [cell(label, header ? head : plain, key: key), cell(a, value), cell(b, value)]);
    }

    return Table(
      columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth(), 2: FlexColumnWidth()},
      children: [
        line('', 'Before', 'After', differs: false, header: true),
        for (final r in rows) line(r.label, r.before, r.after, key: CompareKeys.row(r.label), differs: r.differs),
      ],
    );
  }
}

/// The three views over the preview: its left half is before, its right half after.
class CompareViewer extends StatefulWidget {
  /// The views of [card]'s preview as [settings] say; dragging the divider calls [onChanged].
  const CompareViewer({super.key, required this.card, required this.settings, required this.onChanged});

  /// The shared card (its preview, busy flag, error and height).
  final QuickPreviewView card;

  /// The view and the divider.
  final CompareSettings settings;

  /// Moves the divider.
  final ValueChanged<CompareSettings> onChanged;

  @override
  State<CompareViewer> createState() => _CompareViewerState();
}

class _CompareViewerState extends State<CompareViewer> {
  ui.Image? _image;
  int _decoding = 0;
  bool _after = false;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(CompareViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.card.preview, widget.card.preview)) _decode();
  }

  @override
  void dispose() {
    _decoding++;
    _image?.dispose();
    super.dispose();
  }

  void _decode() {
    final pixels = widget.card.preview?.pixels;
    final ticket = ++_decoding;
    if (pixels == null || pixels.width < 2 || pixels.height < 1) return;
    unawaited(decodeQuickPixels(pixels).then((image) {
      if (!mounted || ticket != _decoding) {
        image.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = image;
      });
    }));
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    final card = widget.card;
    if (image == null || card.error != null) return card;
    final view = widget.settings.view;
    return Semantics(
      label: switch (view) {
        CompareView.slider => 'Before and after, divided at ${(widget.settings.position * 100).round()}%',
        CompareView.sideBySide => 'Before and after, side by side',
        CompareView.blink => _after ? 'After; tap for before' : 'Before; tap for after',
      },
      image: true,
      child: Container(
        key: QuickToolKeys.preview,
        height: card.height,
        width: double.infinity,
        clipBehavior: Clip.hardEdge,
        decoration: QuickPreviewView.decoration,
        // Pinching looks closer; the divider and taps land on the same spot at any zoom.
        child: QuickZoomView(
          resetKey: view,
          maxScale: quickZoomLimit(Size(image.width / 2, image.height.toDouble()), card.height),
          builder: (context, scale) => LayoutBuilder(builder: (context, constraints) {
            final size = constraints.biggest;
            final half = image.width / 2;
            final aspect = half / image.height;
            return switch (view) {
              CompareView.sideBySide => CustomPaint(size: size, painter: _ComparePainter(image, aspect, view, 0, false)),
              CompareView.blink => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _after = !_after),
                  child: Stack(fit: StackFit.expand, children: [
                    CustomPaint(painter: _ComparePainter(image, aspect, view, 0, _after)),
                    Positioned(left: DovoSpacing.sm, top: DovoSpacing.sm, child: _Tag(_after ? 'After' : 'Before')),
                  ]),
                ),
              CompareView.slider => _slider(image, aspect, size),
            };
          }),
        ),
      ),
    );
  }

  Widget _slider(ui.Image image, double aspect, Size size) {
    final box = _fit(aspect, Offset.zero & size);
    void move(Offset at) => widget.onChanged(widget.settings.copyWith(position: ((at.dx - box.left) / box.width).clamp(0.0, 1.0)));
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => move(d.localPosition),
      onHorizontalDragUpdate: (d) => move(d.localPosition),
      child: Stack(fit: StackFit.expand, children: [
        CustomPaint(painter: _ComparePainter(image, aspect, CompareView.slider, widget.settings.position, false)),
        Positioned(left: box.left + DovoSpacing.xs, top: box.top + DovoSpacing.xs, child: const _Tag('Before')),
        Positioned(right: size.width - box.right + DovoSpacing.xs, top: box.top + DovoSpacing.xs, child: const _Tag('After')),
      ]),
    );
  }
}

/// The largest rectangle of [aspect] centred in [area].
Rect _fit(double aspect, Rect area) {
  final w = math.min(area.width, area.height * aspect);
  final h = w / aspect;
  return Rect.fromCenter(center: area.center, width: w, height: h);
}

class _ComparePainter extends CustomPainter {
  _ComparePainter(this.image, this.aspect, this.view, this.position, this.after);

  final ui.Image image;
  final double aspect;
  final CompareView view;
  final double position;
  final bool after;

  @override
  void paint(Canvas canvas, Size size) {
    final half = image.width / 2;
    final h = image.height.toDouble();
    final before = Rect.fromLTWH(0, 0, half, h);
    final later = Rect.fromLTWH(half, 0, half, h);
    final paint = Paint()..filterQuality = FilterQuality.medium;
    switch (view) {
      case CompareView.sideBySide:
        const gap = DovoSpacing.sm;
        final ph = math.min(size.height, math.max(0.0, size.width - gap) / (2 * aspect));
        final pw = ph * aspect;
        final left = (size.width - pw * 2 - gap) / 2;
        final top = (size.height - ph) / 2;
        canvas
          ..drawImageRect(image, before, Rect.fromLTWH(left, top, pw, ph), paint)
          ..drawImageRect(image, later, Rect.fromLTWH(left + pw + gap, top, pw, ph), paint);
      case CompareView.blink:
        canvas.drawImageRect(image, after ? later : before, _fit(aspect, Offset.zero & size), paint);
      case CompareView.slider:
        final box = _fit(aspect, Offset.zero & size);
        final x = box.left + box.width * position;
        canvas.drawImageRect(image, later, box, paint);
        canvas
          ..save()
          ..clipRect(Rect.fromLTRB(box.left, box.top, x, box.bottom))
          ..drawImageRect(image, before, box, paint)
          ..restore();
        final line = Paint()..color = DovoColors.textPrimary;
        canvas
          ..drawRect(Rect.fromLTWH(x - 1, box.top, 2, box.height), line)
          ..drawCircle(Offset(x, box.center.dy), 12, line)
          ..drawCircle(Offset(x, box.center.dy), 4, Paint()..color = DovoColors.surface);
    }
  }

  @override
  bool shouldRepaint(_ComparePainter old) => old.image != image || old.view != view || old.position != position || old.after != after || old.aspect != aspect;
}

/// A small label over the photo.
class _Tag extends StatelessWidget {
  const _Tag(this.text);

  final String text;

  // The viewer's own label already says which is which.
  @override
  Widget build(BuildContext context) => ExcludeSemantics(child: _box());

  Widget _box() => DecoratedBox(
        decoration: const BoxDecoration(color: DovoColors.overlayDark, borderRadius: BorderRadius.all(Radius.circular(DovoSpacing.xs))),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.sm, vertical: DovoSpacing.xxs),
          child: Text(text, style: DovoTextStyles.caption.copyWith(color: DovoColors.textPrimary)),
        ),
      );
}
