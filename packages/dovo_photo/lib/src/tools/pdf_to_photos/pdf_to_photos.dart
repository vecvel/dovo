// PDF to photos (ENGINE_TODO §3D photo tools, listed under Documents in the hub): the pages of a
// PDF, every one or those picked, saved as photos (PNG, JPEG or HEIC) at a chosen resolution or
// long edge. The system's PDF engine draws each page (QuickPdfPages, from the app shell); the image
// engine saves it in the chosen format. One file per page, named in order ("report page 03.png").
// The preview shows the page last picked, drawn small, as the chosen format saves it.

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_port.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';

/// PDF to photos, for the catalog (offered where the app supplies PDF pages).
const pdfToPhotosTool = QuickToolDefinition(
  id: QuickToolId.pdfToPhotos,
  title: 'PDF to photos',
  description: 'Pages of a PDF as photos',
  icon: DovoIcons.pdfToPhotos,
  keywords: ['pdf', 'pages', 'photos', 'images', 'png', 'jpeg', 'export', 'convert', 'document', 'render'],
  inputs: QuickToolInputs.single,
  accepts: QuickToolAccepts.pdfs,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) {
  final pages = ProviderScope.containerOf(context, listen: false).read(quickPdfPagesProvider);
  if (pages == null) return const SizedBox.shrink();
  return QuickToolScreen<PdfToPhotosSettings>(tool: tool, spec: PdfToPhotosSpec(pages), inputs: inputs);
}

/// Which pages are saved.
enum PdfPagePick {
  /// Every page.
  all('All pages'),

  /// The pages tapped.
  choose('Choose pages');

  const PdfPagePick(this.label);

  /// The chip label.
  final String label;
}

/// How large each page is drawn.
enum PdfPageSizing {
  /// Dots per inch of the page.
  dpi('Resolution'),

  /// The longer side in pixels.
  longEdge('Long edge');

  const PdfPageSizing(this.label);

  /// The chip label.
  final String label;
}

/// The resolutions offered.
const List<int> pdfPageDpis = [72, 150, 200, 300];

/// The long edges offered.
const List<int> pdfPageLongEdges = [1080, 2048, 3000, 4096];

/// The longest side a page is drawn at (the system's limit).
const int pdfPageMaxSide = 8192;

/// PDF to photos' settings.
@immutable
final class PdfToPhotosSettings {
  /// The settings; pages count from 0.
  const PdfToPhotosSettings({
    this.pick = PdfPagePick.all,
    this.chosen = const {},
    this.shown = 0,
    this.sizing = PdfPageSizing.dpi,
    this.dpi = 150,
    this.longEdge = 2048,
  });

  /// Every page or those chosen.
  final PdfPagePick pick;

  /// The pages chosen, with [PdfPagePick.choose].
  final Set<int> chosen;

  /// The page in the preview.
  final int shown;

  /// By resolution or by long edge.
  final PdfPageSizing sizing;

  /// Dots per inch.
  final int dpi;

  /// The longer side in pixels.
  final int longEdge;

  /// The pages of a PDF of [count] pages that are saved, in order (never none).
  List<int> pagesOf(int count) {
    if (pick == PdfPagePick.all) return [for (var i = 0; i < count; i++) i];
    final pages = [for (final p in chosen) if (p >= 0 && p < count) p]..sort();
    return pages.isEmpty ? [shown.clamp(0, math.max(0, count - 1)).toInt()] : pages;
  }

  /// The pixels a page of [width] x [height] points is drawn at.
  (int, int) pixelsOf(double width, double height) {
    final long = math.max(width, height);
    if (long <= 0) return (1, 1);
    var scale = sizing == PdfPageSizing.dpi ? dpi / 72 : longEdge / long;
    scale = math.min(scale, pdfPageMaxSide / long);
    return (math.max(1, (width * scale).round()), math.max(1, (height * scale).round()));
  }

  /// [page] tapped: chosen or no longer (one page stays), and shown when chosen.
  PdfToPhotosSettings toggled(int page) {
    final next = {...chosen};
    if (!next.remove(page)) next.add(page);
    if (next.isEmpty) return this;
    final sorted = next.toList()..sort();
    return copyWith(chosen: next, shown: next.contains(page) ? page : (next.contains(shown) ? shown : sorted.first));
  }

  /// A copy with the fields given.
  PdfToPhotosSettings copyWith({PdfPagePick? pick, Set<int>? chosen, int? shown, PdfPageSizing? sizing, int? dpi, int? longEdge}) => PdfToPhotosSettings(
        pick: pick ?? this.pick,
        chosen: chosen ?? this.chosen,
        shown: shown ?? this.shown,
        sizing: sizing ?? this.sizing,
        dpi: dpi ?? this.dpi,
        longEdge: longEdge ?? this.longEdge,
      );

  @override
  bool operator ==(Object other) =>
      other is PdfToPhotosSettings &&
      other.pick == pick &&
      setEquals(other.chosen, chosen) &&
      other.shown == shown &&
      other.sizing == sizing &&
      other.dpi == dpi &&
      other.longEdge == longEdge;

  @override
  int get hashCode => Object.hash(pick, Object.hashAllUnordered(chosen), shown, sizing, dpi, longEdge);
}

/// Keys of PDF to photos' parts (tests).
abstract final class PdfToPhotosKeys {
  /// The line about the PDF.
  static const source = ValueKey('pdf-to-photos-source');

  /// The line about a locked PDF.
  static const locked = ValueKey('pdf-to-photos-locked');

  /// A pick chip.
  static ValueKey<String> pick(PdfPagePick p) => ValueKey('pdf-to-photos-pick-${p.name}');

  /// A page chip (from 0).
  static ValueKey<String> page(int page) => ValueKey('pdf-to-photos-page-$page');

  /// A sizing chip.
  static ValueKey<String> sizing(PdfPageSizing s) => ValueKey('pdf-to-photos-sizing-${s.name}');

  /// A resolution chip.
  static ValueKey<String> dpi(int dpi) => ValueKey('pdf-to-photos-dpi-$dpi');

  /// A long-edge chip.
  static ValueKey<String> longEdge(int px) => ValueKey('pdf-to-photos-edge-$px');
}

/// PDF to photos' logic over [pages], the system's PDF engine.
final class PdfToPhotosSpec extends QuickToolSpec<PdfToPhotosSettings> {
  /// The spec.
  PdfToPhotosSpec(this.pages);

  /// Draws the pages.
  final QuickPdfPages pages;

  /// Each PDF's page sizes in points, once read.
  final Map<String, List<(double, double)>> _sizes = {};

  /// PDFs that need a password.
  final Set<String> _locked = {};

  @override
  PdfToPhotosSettings initialSettings(QuickToolContext context) => const PdfToPhotosSettings();

  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings(format: QuickOutputFormat.png, details: QuickDetails.none);

  // A drawn page carries no camera details.
  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(allowed: {QuickOutputFormat.png, QuickOutputFormat.jpeg, QuickOutputFormat.heic}, details: false);

  @override
  String actionLabel(int photos) => 'Save pages';

  @override
  String get runningLabel => 'Saving pages';

  @override
  Future<ImageFileInfo>? inspect(QuickToolInput input) async {
    final doc = await pages.open(input.path);
    try {
      if (doc.locked || doc.pageCount == 0) {
        _locked.add(input.path);
        throw const ImageEngineException(ImageErrorCode.unsupported, 'a locked or empty PDF');
      }
      _locked.remove(input.path);
      _sizes[input.path] = doc.pageSizes;
      final (w, h) = doc.pageSizes.first;
      return ImageFileInfo(format: 'pdf', width: math.max(1, w.round()), height: math.max(1, h.round()), frames: doc.pageCount, bytes: input.bytes ?? 0);
    } finally {
      await pages.close(doc.handle);
    }
  }

  @override
  Widget? options(BuildContext context, QuickToolContext tool, PdfToPhotosSettings settings, ValueChanged<PdfToPhotosSettings> update) {
    if (_locked.contains(tool.photo.path)) {
      return Text('This PDF is locked with a password, so its pages can’t be saved as photos.', key: PdfToPhotosKeys.locked, style: DovoTextStyles.bodySecondary);
    }
    final sizes = _sizes[tool.photo.path];
    final count = sizes?.length ?? 0;
    final picked = settings.pagesOf(count).length;
    final shown = settings.shown.clamp(0, math.max(0, count - 1)).toInt();
    final (pw, ph) = sizes == null ? (0, 0) : settings.pixelsOf(sizes[shown].$1, sizes[shown].$2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (sizes != null)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: Text(
              '${count == 1 ? '1 page' : '$count pages'} · ${picked == 1 ? '1 photo' : '$picked photos'}',
              key: PdfToPhotosKeys.source,
              style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
        if (count > 1)
          DovoExportOptionRow(
            label: 'Pages',
            caption: settings.pick == PdfPagePick.choose ? 'Tap pages to add or leave them out; the preview shows the one tapped.' : null,
            child: DovoExportChoices(
              choices: [
                for (final p in PdfPagePick.values)
                  DovoExportChoice(
                    key: PdfToPhotosKeys.pick(p),
                    label: p.label,
                    selected: p == settings.pick,
                    onTap: () => update(settings.copyWith(
                      pick: p,
                      chosen: p == PdfPagePick.choose && settings.chosen.isEmpty ? {shown} : null,
                    )),
                  ),
              ],
            ),
          ),
        if (count > 1 && settings.pick == PdfPagePick.choose)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: DovoExportChoices(
              choices: [
                for (var i = 0; i < count; i++)
                  DovoExportChoice(key: PdfToPhotosKeys.page(i), label: '${i + 1}', selected: settings.chosen.contains(i), onTap: () => update(settings.toggled(i))),
              ],
            ),
          ),
        DovoExportOptionRow(
          label: 'Size',
          caption: sizes == null ? null : '$pw × $ph pixels for page ${shown + 1}.',
          child: DovoExportChoices(
            choices: [
              for (final s in PdfPageSizing.values)
                DovoExportChoice(key: PdfToPhotosKeys.sizing(s), label: s.label, selected: s == settings.sizing, onTap: () => update(settings.copyWith(sizing: s))),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: DovoSpacing.md),
          child: DovoExportChoices(
            choices: settings.sizing == PdfPageSizing.dpi
                ? [
                    for (final d in pdfPageDpis)
                      DovoExportChoice(key: PdfToPhotosKeys.dpi(d), label: '$d dpi', selected: d == settings.dpi, onTap: () => update(settings.copyWith(dpi: d))),
                  ]
                : [
                    for (final e in pdfPageLongEdges)
                      DovoExportChoice(key: PdfToPhotosKeys.longEdge(e), label: '$e px', selected: e == settings.longEdge, onTap: () => update(settings.copyWith(longEdge: e))),
                  ],
          ),
        ),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, PdfToPhotosSettings settings, QuickOutputSettings output) {
    final info = context.info;
    final sizes = _sizes[context.photo.path];
    if (info == null || sizes == null) return null;
    final page = settings.shown.clamp(0, sizes.length - 1).toInt();
    final (w, h) = settings.pixelsOf(sizes[page].$1, sizes[page].$2);
    // Drawn small: never the full page for a preview.
    final scale = math.min(1.0, math.sqrt(quickPreviewMaxPixels / (w * h)));
    final (sw, sh) = (math.max(1, (w * scale).round()), math.max(1, (h * scale).round()));
    final path = context.photo.path;
    return QuickPreviewRequest.built(
      (c) => _pageChain(c, path, page, sw, sh, output),
      saveAs: output.imageOutput(info, still: true),
      size: (w, h),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, PdfToPhotosSettings settings, QuickOutputSettings output) {
    final jobs = <QuickToolJob>[];
    for (var i = 0; i < context.photos.length; i++) {
      final pdf = context.photos[i];
      final count = _sizes[pdf.path]?.length ?? (i == context.current ? context.info?.frames : null) ?? 1;
      final digits = '$count'.length;
      for (final page in settings.pagesOf(count)) {
        jobs.add(QuickToolJob.built(
          inputs: [i],
          name: pdfToPhotosOutputName(pdf.name, page, digits),
          builder: (c) async {
            final doc = await pages.open(pdf.path);
            final (int, int) size;
            try {
              if (doc.locked || page >= doc.pageCount) throw const ImageEngineException(ImageErrorCode.invalid, 'a locked PDF or a missing page');
              size = settings.pixelsOf(doc.pageSizes[page].$1, doc.pageSizes[page].$2);
            } finally {
              await pages.close(doc.handle);
            }
            return _pageChain(c, pdf.path, page, size.$1, size.$2, output);
          },
        ));
      }
    }
    return jobs;
  }

  /// Page [page] of [path] drawn at [width] x [height] and saved by [output].
  Future<QuickBuiltChain> _pageChain(QuickChainContext c, String path, int page, int width, int height, QuickOutputSettings output) async {
    final doc = await pages.open(path);
    final Uint8List png;
    try {
      png = await pages.render(doc.handle, page, maxWidth: width, maxHeight: height);
    } finally {
      await pages.close(doc.handle);
    }
    final picture = await c.openBytes(png);
    final info = picture.info;
    return QuickBuiltChain(ImageChain.input(ops: output.formatOps(info)).savedAs(output.imageOutput(info, still: true)), [picture]);
  }
}

/// A page's name without the extension: "report page 03" for page 2 (from 0) of [digits]-digit
/// numbering.
String pdfToPhotosOutputName(String source, int page, int digits) {
  final name = quickToolOutputName(source, suffix: 'page ${'${page + 1}'.padLeft(digits, '0')}', extension: 'x');
  return name.substring(0, name.length - 2);
}
