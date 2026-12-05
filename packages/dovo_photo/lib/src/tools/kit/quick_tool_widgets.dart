// The pieces of the photo tools' shared screen, Cinema B kit components only: the preview (the
// engine's pixels over a checkerboard where the picture is see-through), the strip of photos with
// Add, the output panel (format, quality, details), where to save, and the option rows tools put in
// their panel (a labelled slider; the kit's choice chips and switch rows otherwise). No outlines but
// the selection ring, which sits outside its thumbnail so it is never clipped.

import 'dart:async';
import 'dart:ui' as ui;

import 'package:dovo_data/domain.dart' show formatDataSize;
import 'package:dovo_library/core.dart' show SaveOutTarget;
import 'package:dovo_render/image.dart' show ImageFrame, ImagePixels;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import 'quick_tool_input.dart';
import 'quick_tool_output.dart';
import 'quick_tool_port.dart';
import 'quick_tool_preview.dart';
import 'quick_tool_save.dart';
import 'quick_tool_spec.dart';
import 'quick_tool_zoom.dart';

/// The keys of the shared screen (tests).
abstract final class QuickToolKeys {
  /// The preview.
  static const preview = ValueKey('quick-tool-preview');

  /// The photo strip and its Add tile.
  static const photos = ValueKey('quick-tool-photos');
  static const add = ValueKey('quick-tool-add');
  static const remove = ValueKey('quick-tool-remove');

  /// Change, for a tool that holds as many photos as it takes.
  static const change = ValueKey('quick-tool-change');

  /// The output panel's rows.
  static const format = ValueKey('quick-tool-format');
  static const quality = ValueKey('quick-tool-quality');
  static const details = ValueKey('quick-tool-details');
  static const saveTo = ValueKey('quick-tool-save-to');

  /// The run button, the progress and Cancel.
  static const run = ValueKey('quick-tool-run');
  static const progress = ValueKey('quick-tool-progress');
  static const cancel = ValueKey('quick-tool-cancel');

  /// A format chip.
  static ValueKey<String> formatChip(QuickOutputFormat f) => ValueKey('quick-tool-format-${f.name}');

  /// The "Original" chip: each photo keeps its own format.
  static const keepFormat = ValueKey('quick-tool-format-original');

  /// A details chip.
  static ValueKey<String> detailsChip(QuickDetails d) => ValueKey('quick-tool-details-${d.name}');

  /// A save target chip.
  static ValueKey<String> target(QuickSaveTarget t) => ValueKey('quick-tool-target-${t.name}');

  /// A photo of the strip.
  static ValueKey<String> photo(int index) => ValueKey('quick-tool-photo-$index');
}

/// The preview: a full-width band under the title bar with [preview]'s picture fitted edge to edge
/// inside it, a small spinner while a newer one is coming, [error] when the photo can't be shown.
/// Pinching it looks closer ([QuickZoomView]); a tool's [overlay] zooms with the picture.
class QuickPreviewView extends StatefulWidget {
  /// The preview band.
  const QuickPreviewView({super.key, required this.preview, required this.busy, this.error, this.height = 280, this.overlay});

  /// The band's fill, no line and no inset (owner 2026-12-05); a tool's own preview draws the same.
  static const BoxDecoration decoration = BoxDecoration(color: DovoColors.surface);

  /// A tool's layer over the band (gestures that place the photo).
  final Widget? overlay;

  /// The newest preview.
  final QuickPreview? preview;

  /// Whether a newer preview is on its way.
  final bool busy;

  /// Why there is no preview.
  final String? error;

  /// The band's height.
  final double height;

  /// This band with [overlay] over it (null: none).
  QuickPreviewView withOverlay(Widget? overlay) => QuickPreviewView(key: key, preview: preview, busy: busy, error: error, height: height, overlay: overlay);

  @override
  State<QuickPreviewView> createState() => _QuickPreviewViewState();
}

class _QuickPreviewViewState extends State<QuickPreviewView> {
  ui.Image? _image;
  bool _alpha = false;
  int _decoding = 0;

  /// An animation's frames once all are decoded, the one showing, and its timer.
  List<(ui.Image, Duration)> _frames = const [];
  int _frame = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(QuickPreviewView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.preview, widget.preview)) _decode();
  }

  @override
  void dispose() {
    _decoding++;
    _timer?.cancel();
    _image?.dispose();
    _disposeFrames();
    super.dispose();
  }

  void _disposeFrames() {
    for (final (image, _) in _frames) {
      image.dispose();
    }
    _frames = const [];
  }

  void _decode() {
    final preview = widget.preview;
    final pixels = preview?.pixels;
    final ticket = ++_decoding;
    if (pixels == null || pixels.width <= 0 || pixels.height <= 0) return;
    final alpha = quickPixelsHaveAlpha(pixels);
    decodeQuickPixels(pixels).then((image) {
      if (!mounted || ticket != _decoding) {
        image.dispose();
        return;
      }
      _timer?.cancel();
      setState(() {
        _image?.dispose();
        _image = image;
        _alpha = alpha;
        _disposeFrames();
        _frame = 0;
      });
      final frames = preview!.frames;
      if (frames.length > 1) _decodeFrames(frames, ticket);
    });
  }

  /// Decodes every frame, then plays them in a loop at their own delays.
  void _decodeFrames(List<ImageFrame> frames, int ticket) {
    final decoded = List<ui.Image?>.filled(frames.length, null);
    var left = frames.length;
    for (var i = 0; i < frames.length; i++) {
      unawaited(decodeQuickPixels(frames[i].pixels).then((image) {
        if (!mounted || ticket != _decoding) {
          image.dispose();
          return;
        }
        decoded[i] = image;
        if (--left > 0) return;
        setState(() {
          _frames = [for (var k = 0; k < frames.length; k++) (decoded[k]!, frames[k].delay)];
          _frame = 0;
        });
        _schedule();
      }));
    }
  }

  void _schedule() {
    if (_frames.isEmpty) return;
    // As browsers do, a delay under 20 ms plays at 100 ms.
    final delay = _frames[_frame].$2;
    _timer = Timer(delay.inMilliseconds < 20 ? const Duration(milliseconds: 100) : delay, () {
      if (!mounted || _frames.isEmpty) return;
      setState(() => _frame = (_frame + 1) % _frames.length);
      _schedule();
    });
  }

  @override
  Widget build(BuildContext context) {
    final image = _frames.isEmpty ? _image : _frames[_frame].$1;
    final error = widget.error;
    return Semantics(
      label: error ?? 'Preview',
      image: true,
      child: Container(
        key: QuickToolKeys.preview,
        height: widget.height,
        width: double.infinity,
        clipBehavior: Clip.hardEdge,
        decoration: QuickPreviewView.decoration,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (error == null && (image != null || widget.overlay != null))
              QuickZoomView(
                resetKey: image == null ? null : (image.width / image.height * 1000).round(),
                maxScale: image == null ? 1 : quickZoomLimit(Size(image.width.toDouble(), image.height.toDouble()), widget.height),
                builder: (context, scale) => Stack(fit: StackFit.expand, children: [
                  if (image != null)
                    Center(
                      child: AspectRatio(
                        aspectRatio: image.width / image.height,
                        child: CustomPaint(
                          painter: _alpha ? const QuickCheckerPainter() : null,
                          child: RawImage(
                            image: image,
                            fit: BoxFit.contain,
                            filterQuality: quickZoomFilter(context, image.width, widget.height * image.width / image.height, scale),
                          ),
                        ),
                      ),
                    ),
                  if (widget.overlay case final overlay?) Positioned.fill(child: overlay),
                ]),
              ),
            if (error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(DovoSpacing.lg),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const DovoIcon(DovoIcons.photoOff, size: 24, color: DovoColors.textSecondary),
                      const SizedBox(height: DovoSpacing.sm),
                      Text(error, textAlign: TextAlign.center, style: DovoTextStyles.bodySecondary),
                    ],
                  ),
                ),
              )
            else if (image == null)
              // Under a tool's layer, which works before the picture shows.
              const IgnorePointer(child: Center(child: DovoSpinner(size: 24, semanticLabel: 'Making the preview'))),
            if (widget.busy && image != null)
              const Positioned(right: DovoSpacing.md, top: DovoSpacing.md, child: DovoSpinner(size: 16, semanticLabel: 'Updating the preview')),
          ],
        ),
      ),
    );
  }
}

/// [pixels] (a preview's) as an image to draw.
Future<ui.Image> decodeQuickPixels(ImagePixels pixels) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(quickRgba(pixels), pixels.width, pixels.height, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Whether [pixels] has see-through parts.
bool quickPixelsHaveAlpha(ImagePixels pixels) {
  if (pixels.channels != 4) return false;
  final rgba = pixels.bytes;
  // Every 7th pixel is enough to tell a see-through picture from an opaque one.
  for (var i = 3; i < rgba.length; i += 28) {
    if (rgba[i] != 255) return true;
  }
  return false;
}

/// The two-tone squares behind see-through pixels.
class QuickCheckerPainter extends CustomPainter {
  /// The squares.
  const QuickCheckerPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const cell = 8.0;
    canvas.drawRect(Offset.zero & size, Paint()..color = DovoColors.surfaceElevated);
    final dark = Paint()..color = DovoColors.surfaceElevatedHigher;
    for (var y = 0.0, row = 0; y < size.height; y += cell, row++) {
      for (var x = (row.isOdd ? cell : 0.0); x < size.width; x += cell * 2) {
        canvas.drawRect(Rect.fromLTWH(x, y, cell, cell), dark);
      }
    }
  }

  @override
  bool shouldRepaint(QuickCheckerPainter oldDelegate) => false;
}

/// The strip of photos: each a thumbnail (the one on screen ringed), then Add. With [onReorder] a
/// photo is moved by holding and dragging it.
class QuickPhotoStrip extends StatelessWidget {
  /// The strip of [photos], [current] ringed.
  const QuickPhotoStrip({super.key, required this.photos, required this.current, required this.onSelect, this.thumbnail, this.onAdd, this.onReorder});

  /// The photos.
  final List<QuickToolInput> photos;

  /// The one on screen.
  final int current;

  /// Shows a photo.
  final ValueChanged<int> onSelect;

  /// The library's thumbnails.
  final QuickToolThumbnail? thumbnail;

  /// Adds photos (null: no Add tile).
  final VoidCallback? onAdd;

  /// Moves the photo at the first index to the second, counted before the move (null: fixed order).
  final void Function(int from, int to)? onReorder;

  static const double _size = 56;
  static const double _ring = 2;
  static const double _gap = 2;

  @override
  Widget build(BuildContext context) {
    // Room around each thumbnail for its ring, so the list never clips it.
    const pad = _ring + _gap;
    Widget thumb(int i) => Padding(
          key: ValueKey(photos[i]),
          padding: const EdgeInsets.only(right: DovoSpacing.sm - pad),
          child: _Thumb(
            key: QuickToolKeys.photo(i),
            photo: photos[i],
            // The ring says which photo the preview shows; one photo needs none.
            selected: photos.length > 1 && i == current,
            thumbnail: thumbnail,
            size: _size,
            pad: pad,
            label: onReorder == null ? 'Photo ${i + 1} of ${photos.length}' : 'Photo ${i + 1} of ${photos.length}, hold to move',
            onTap: () => onSelect(i),
          ),
        );
    final addTile = switch (onAdd) {
      final add? => Padding(
          padding: const EdgeInsets.all(pad),
          child: DovoPressable(
            key: QuickToolKeys.add,
            onTap: add,
            semanticLabel: 'Add photos',
            child: Container(
              width: _size,
              height: _size,
              alignment: Alignment.center,
              decoration: DovoDepth.iconTile(borderRadius: DovoRadius.thumbAll),
              child: const DovoIcon(DovoIcons.add, size: 20, color: DovoColors.textPrimary),
            ),
          ),
        ),
      null => null,
    };
    final reorder = onReorder;
    return SizedBox(
      key: QuickToolKeys.photos,
      height: _size + pad * 2,
      child: reorder == null
          ? ListView(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              children: [for (var i = 0; i < photos.length; i++) thumb(i), if (addTile != null) addTile],
            )
          : CustomScrollView(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              slivers: [
                SliverReorderableList(
                  itemCount: photos.length,
                  onReorderItem: reorder,
                  proxyDecorator: (child, index, animation) => child,
                  itemBuilder: (context, i) => ReorderableDelayedDragStartListener(key: ValueKey(photos[i]), index: i, child: thumb(i)),
                ),
                if (addTile != null) SliverToBoxAdapter(child: addTile),
              ],
            ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb({
    super.key,
    required this.photo,
    required this.selected,
    required this.thumbnail,
    required this.size,
    required this.pad,
    required this.label,
    required this.onTap,
  });

  final QuickToolInput photo;
  final bool selected;
  final QuickToolThumbnail? thumbnail;
  final double size;
  final double pad;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final image = thumbnail?.call(photo, size: size) ?? const DovoIconTile(DovoIcons.photo, size: QuickPhotoStrip._size);
    return DovoPressable(
      onTap: onTap,
      semanticLabel: label,
      selected: selected,
      child: Container(
        padding: EdgeInsets.all(pad),
        // The ring around the thumbnail, outside its clip.
        decoration: selected
            ? ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(DovoRadius.thumb + pad),
                  side: const BorderSide(color: DovoColors.primaryLight, width: QuickPhotoStrip._ring),
                ),
              )
            : null,
        child: SizedBox.square(
          dimension: size,
          child: DovoDepth.clip(borderRadius: DovoRadius.thumbAll, child: image),
        ),
      ),
    );
  }
}

/// A labelled slider row: [label] with the value as text, then the slider.
class QuickSliderRow extends StatelessWidget {
  /// The row.
  const QuickSliderRow({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.divisions,
    this.valueText,
    this.caption,
  });

  /// The label.
  final String label;

  /// The value.
  final double value;

  /// Its range.
  final double min, max;

  /// Steps (null: smooth).
  final int? divisions;

  /// The value as shown ("90"); null shows it rounded.
  final String? valueText;

  /// A line under the slider.
  final String? caption;

  /// Edits.
  final ValueChanged<double>? onChanged;

  @override
  Widget build(BuildContext context) {
    final text = valueText ?? value.round().toString();
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: DovoFlowText.section)),
              Text(text, style: DovoFlowText.section.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
            ],
          ),
          DovoSlider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
            semanticLabel: label,
            semanticFormatter: (_) => text,
          ),
          if (caption case final c?) Text(c, style: DovoFlowText.caption),
        ],
      ),
    );
  }
}

/// A card of on/off and colour settings ([DovoSwitchRow], [QuickColorTile]) in the kit's grouped
/// rows, so a tool's toggles and colours line up with each other and with the card's edge under the
/// section labels, in one type scale.
class QuickSettingsGroup extends StatelessWidget {
  /// The card of [children].
  const QuickSettingsGroup({super.key, required this.children});

  /// The rows.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: DovoSpacing.md),
        child: DovoGroupedList(children: children),
      );
}

/// A colour setting as a grouped row: [label], the colour's value and its swatch, which opens the
/// picker. For a [QuickSettingsGroup].
class QuickColorTile extends StatelessWidget {
  /// The row.
  const QuickColorTile({super.key, required this.label, required this.color, required this.onChanged});

  /// The label.
  final String label;

  /// The colour.
  final Color color;

  /// Edits.
  final ValueChanged<Color> onChanged;

  @override
  Widget build(BuildContext context) => DovoListTile(
        title: label,
        value: DovoColorFieldStrings.value(color),
        trailing: DovoColorField(color: color, label: label, size: 28, onChanged: onChanged),
      );
}

/// The shared output panel: format, quality (JPEG, HEIC) and details.
class QuickOutputPanelView extends StatelessWidget {
  /// The panel of [panel]'s parts over [settings], offering [formats].
  const QuickOutputPanelView({
    super.key,
    required this.panel,
    required this.settings,
    required this.formats,
    required this.onChanged,
    this.hasLocation = false,
    this.estimate,
    this.current,
  });

  /// The format the photo on screen saves in (its own with "Original"), or null when not known.
  final QuickOutputFormat? current;

  /// Which parts show.
  final QuickOutputPanel panel;

  /// The settings.
  final QuickOutputSettings settings;

  /// The formats the device saves (already limited to the tool's).
  final List<QuickOutputFormat> formats;

  /// Edits.
  final ValueChanged<QuickOutputSettings>? onChanged;

  /// Whether the photo on screen says where it was taken.
  final bool hasLocation;

  /// A rough size of the photo on screen as saved (bytes).
  final int? estimate;

  @override
  Widget build(BuildContext context) {
    final change = onChanged;
    final estimate = this.estimate;
    final keep = panel.keep && settings.keepFormat;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (panel.formats && formats.length > 1)
          DovoExportOptionRow(
            key: QuickToolKeys.format,
            label: 'Format',
            caption: keep ? 'Each photo keeps its own format.' : _formatCaption(settings.format),
            child: DovoExportChoices(
              choices: [
                if (panel.keep)
                  DovoExportChoice(
                    key: QuickToolKeys.keepFormat,
                    label: 'Original',
                    selected: keep,
                    onTap: change == null ? () {} : () => change(settings.copyWith(keepFormat: true)),
                  ),
                for (final f in formats)
                  DovoExportChoice(
                    key: QuickToolKeys.formatChip(f),
                    label: f.label,
                    selected: !keep && f == settings.format,
                    onTap: change == null ? () {} : () => change(settings.copyWith(format: f, keepFormat: false)),
                  ),
              ],
            ),
          ),
        if (panel.quality && (current ?? settings.format).lossy)
          QuickSliderRow(
            key: QuickToolKeys.quality,
            label: 'Quality',
            value: settings.quality.toDouble(),
            min: 1,
            max: 100,
            divisions: 99,
            caption: estimate == null ? null : 'About ${formatDataSize(estimate)} for this photo',
            onChanged: change == null ? null : (v) => change(settings.copyWith(quality: v.round())),
          ),
        if (panel.details)
          DovoExportOptionRow(
            key: QuickToolKeys.details,
            label: 'Details',
            caption: _detailsCaption(settings.details, hasLocation: hasLocation),
            child: DovoExportChoices(
              choices: [
                for (final d in QuickDetails.values)
                  DovoExportChoice(
                    key: QuickToolKeys.detailsChip(d),
                    label: d.label,
                    selected: d == settings.details,
                    onTap: change == null ? () {} : () => change(settings.copyWith(details: d)),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

String _formatCaption(QuickOutputFormat format) => switch (format) {
      QuickOutputFormat.jpeg => 'Photos; opens everywhere.',
      QuickOutputFormat.png => 'Lossless; keeps transparency.',
      QuickOutputFormat.heic => 'About half a JPEG’s size; newer devices.',
      QuickOutputFormat.gif => '256 colours; keeps animation.',
      QuickOutputFormat.tiff => 'Lossless, for print and archives.',
      QuickOutputFormat.bmp => 'Uncompressed, for older software.',
    };

String _detailsCaption(QuickDetails details, {required bool hasLocation}) => switch (details) {
      QuickDetails.all => hasLocation ? 'Keeps the camera, the date and where it was taken.' : 'Keeps the camera and the date.',
      QuickDetails.noLocation => 'Keeps the camera and the date; removes where it was taken.',
      QuickDetails.none => 'Removes the camera, the date and the place.',
    };

/// Where to save: a chip per target.
class QuickSaveTargetRow extends StatelessWidget {
  /// The row of [targets], [selected] chosen.
  const QuickSaveTargetRow({super.key, required this.targets, required this.selected, required this.port, this.onChanged});

  /// The targets offered.
  final List<QuickSaveTarget> targets;

  /// The chosen one.
  final QuickSaveTarget selected;

  /// For the labels.
  final QuickToolsPort port;

  /// Chooses.
  final ValueChanged<QuickSaveTarget>? onChanged;

  @override
  Widget build(BuildContext context) {
    final change = onChanged;
    return DovoExportOptionRow(
      key: QuickToolKeys.saveTo,
      label: 'Save to',
      caption: switch (selected) {
        QuickSaveTarget.dovo => 'Next to each photo; the originals stay as they are.',
        QuickSaveTarget.photos => 'Added to your photo library.',
        QuickSaveTarget.files => _downloads(port) ? 'Saved in Downloads.' : 'You choose the folder.',
        QuickSaveTarget.share => 'Send them with another app.',
      },
      child: DovoExportChoices(
        choices: [
          for (final t in targets)
            DovoExportChoice(
              key: QuickToolKeys.target(t),
              label: quickSaveTargetLabel(t, port),
              selected: t == selected,
              onTap: change == null ? () {} : () => change(t),
            ),
        ],
      ),
    );
  }
}

/// Whether [port] saves files to Downloads (Android) rather than a folder the user picks.
bool _downloads(QuickToolsPort port) => port.fileOut?.capabilities.primarySaveTarget == SaveOutTarget.downloads;

/// "Converting 2 of 5…" with the bar and Cancel.
class QuickRunProgress extends StatelessWidget {
  /// The progress of [done] of [total] files, [fraction] of the whole run.
  const QuickRunProgress({super.key, required this.label, required this.fraction, required this.onCancel});

  /// What shows above the bar.
  final String label;

  /// 0 to 1.
  final double fraction;

  /// Cancels (null while cancelling).
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          const SizedBox(height: DovoSpacing.sm),
          DovoProgressBar(key: QuickToolKeys.progress, value: fraction, semanticLabel: label),
          const SizedBox(height: DovoSpacing.md),
          DovoButton.secondary(
            key: QuickToolKeys.cancel,
            label: 'Cancel',
            expand: true,
            onPressed: onCancel,
          ),
        ],
      );
}
