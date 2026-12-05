// Contact sheet (ENGINE_TODO §3D photo tools): many photos as a grid of thumbnails on one page or
// more, each sheet its own file. Options: columns, the page (A4, Letter, either way round, or
// square, at 300 dpi), captions under each photo (its name, its date, or both; set by the system's
// text layout, where the device has it) and the spacing. Each photo fits a square cell; the rows a
// page holds follow from the columns and the captions, and the photos that don't fit go on the next
// sheet. The preview shows the sheet the photo on screen is on.

import 'dart:math' as math;

import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../combine/photo_layout.dart';
import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';

/// Contact sheet, for the catalog.
const contactSheetTool = QuickToolDefinition(
  id: QuickToolId.contactSheet,
  title: 'Contact sheet',
  description: 'Thumbnails on printable pages',
  icon: DovoIcons.contactSheet,
  keywords: ['contact', 'sheet', 'thumbnails', 'index', 'proof', 'overview', 'print', 'grid', 'page'],
  inputs: QuickToolInputs.several,
  builder: _screen,
);

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<ContactSheetSettings>(tool: tool, spec: const ContactSheetSpec(), inputs: inputs);

/// A sheet's page, at 300 dpi.
enum ContactPage {
  /// A4 upright.
  a4('A4', 2480, 3508),

  /// A4 on its side.
  a4Landscape('A4 landscape', 3508, 2480),

  /// US Letter upright.
  letter('Letter', 2550, 3300),

  /// US Letter on its side.
  letterLandscape('Letter landscape', 3300, 2550),

  /// Square.
  square('Square', 3000, 3000);

  const ContactPage(this.label, this.width, this.height);

  /// The chip label.
  final String label;

  /// Its size in pixels.
  final int width, height;
}

/// What is written under each photo.
enum ContactCaption {
  /// Nothing.
  none('None', 0),

  /// The file's name.
  name('Name', 1),

  /// When it was taken.
  date('Date', 1),

  /// Both, on two lines.
  both('Name and date', 2);

  const ContactCaption(this.label, this.lines);

  /// The chip label.
  final String label;

  /// Its lines.
  final int lines;
}

/// Contact sheet's settings.
@immutable
final class ContactSheetSettings {
  /// The settings; [spacing] is a fraction of the page's width.
  const ContactSheetSettings({this.columns = 4, this.page = ContactPage.a4, this.caption = ContactCaption.name, this.spacing = 0.02});

  /// Photos across.
  final int columns;

  /// The page.
  final ContactPage page;

  /// What is written under each photo.
  final ContactCaption caption;

  /// The space between photos.
  final double spacing;

  /// A copy with the fields given.
  ContactSheetSettings copyWith({int? columns, ContactPage? page, ContactCaption? caption, double? spacing}) => ContactSheetSettings(
        columns: columns ?? this.columns,
        page: page ?? this.page,
        caption: caption ?? this.caption,
        spacing: spacing ?? this.spacing,
      );
}

/// Keys of Contact sheet's options (tests).
abstract final class ContactSheetKeys {
  /// The columns.
  static const columns = ValueKey('contact-sheet-columns');

  /// A page chip.
  static ValueKey<String> page(ContactPage p) => ValueKey('contact-sheet-page-${p.name}');

  /// A caption chip.
  static ValueKey<String> caption(ContactCaption c) => ValueKey('contact-sheet-caption-${c.name}');

  /// The spacing.
  static const spacing = ValueKey('contact-sheet-spacing');

  /// The line saying how many sheets.
  static const sheets = ValueKey('contact-sheet-sheets');
}

/// The grid of one page: its cells in reading order, the captions' size and line height.
typedef ContactGrid = ({List<QuickBox> cells, double font, int rows});

/// The cells of a page with [s] (the captions' lines only where [captions]).
ContactGrid contactGrid(ContactSheetSettings s, {required bool captions}) {
  final (w, h) = (s.page.width.toDouble(), s.page.height.toDouble());
  final margin = 0.05 * math.min(w, h);
  final gap = s.spacing * w;
  final cols = s.columns;
  final cell = (w - 2 * margin - (cols - 1) * gap) / cols;
  final lines = captions ? s.caption.lines : 0;
  final font = (cell * 0.075).clamp(14.0, 48.0);
  final captionH = lines == 0 ? 0.0 : font * (0.4 + 1.3 * lines);
  final rows = math.max(1, ((h - 2 * margin + gap) / (cell + captionH + gap)).floor());
  // The rows sit in the middle of the page's height.
  final used = rows * (cell + captionH) + (rows - 1) * gap;
  final top = (h - used) / 2;
  return (
    cells: [
      for (var i = 0; i < rows * cols; i++) (x: margin + (i % cols) * (cell + gap), y: top + (i ~/ cols) * (cell + captionH + gap), w: cell, h: cell),
    ],
    font: font,
    rows: rows,
  );
}

/// One photo on a sheet: its chain input, what it says, its name and when it last changed.
typedef ContactPhoto = ({int input, ImageFileInfo info, String name, DateTime? modified});

/// A sheet of [photos] (at most a page's) with [s], at [scale]: copies when previewing; the
/// captions only where the device sets text.
ImageChain contactSheetChain(List<ContactPhoto> photos, ContactSheetSettings s, double scale,
    {required bool text, bool copies = false, List<ImageOp> extra = const []}) {
  final captions = text && s.caption != ContactCaption.none;
  final grid = contactGrid(s, captions: captions);
  final layout = QuickLayout(
    width: s.page.width.toDouble(),
    height: s.page.height.toDouble(),
    background: ImageColour.white,
    placements: [
      for (var i = 0; i < photos.length && i < grid.cells.length; i++)
        QuickPlacement(input: photos[i].input, info: photos[i].info, cell: grid.cells[i], fit: QuickCellFit.fit),
    ],
  );
  final font = grid.font * scale;
  return layout.chainAt(scale, copies: copies, extra: [
    if (captions)
      for (var i = 0; i < photos.length && i < grid.cells.length; i++)
        ImageText(
          _caption(photos[i], s.caption, maxChars: (grid.cells[i].w / (grid.font * 0.55)).floor()),
          x: grid.cells[i].x * scale,
          y: (grid.cells[i].y + grid.cells[i].h) * scale + font * 0.3,
          size: font,
          maxWidth: grid.cells[i].w * scale,
          align: ImageTextAlign.centre,
          colour: const ImageColour(0.25, 0.25, 0.25),
        ),
    ...extra,
  ]);
}

String _caption(ContactPhoto p, ContactCaption caption, {required int maxChars}) {
  final date = contactDate(p.info.taken, p.modified);
  final name = contactShortName(p.name, maxChars);
  return switch (caption) {
    ContactCaption.none => '',
    ContactCaption.name => name,
    ContactCaption.date => date ?? '',
    ContactCaption.both => date == null ? name : '$name\n$date',
  };
}

/// [name] in at most [max] characters: its middle replaced by "…", the extension kept.
String contactShortName(String name, int max) {
  if (name.length <= max) return name;
  if (max < 6) return name.substring(0, math.max(1, max));
  // The end of the name stays with its extension ("(2).jpg"), where names in a folder differ.
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 || name.length - dot > 6 ? 0 : name.length - dot;
  final tail = math.min(ext + 3, max - 4);
  final head = max - tail - 1;
  return '${name.substring(0, head)}…${name.substring(name.length - tail)}';
}

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "5 Dec 2026": when a photo was taken ([taken] as EXIF stores it), else when its file last
/// changed; null when neither is known.
String? contactDate(String? taken, DateTime? modified) {
  final m = taken == null ? null : RegExp(r'^(\d{4}):(\d{2}):(\d{2})').firstMatch(taken);
  if (m != null) {
    final month = int.parse(m[2]!);
    if (month >= 1 && month <= 12) return '${int.parse(m[3]!)} ${_months[month - 1]} ${m[1]}';
  }
  if (modified == null) return null;
  final d = modified.toLocal();
  return '${d.day} ${_months[d.month - 1]} ${d.year}';
}

/// Contact sheet's logic.
final class ContactSheetSpec extends QuickToolSpec<ContactSheetSettings> {
  /// The spec.
  const ContactSheetSpec();

  @override
  bool get readsAllPhotos => true;

  @override
  bool get reorderable => true;

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(details: false);

  /// Captions where the device sets text.
  @override
  ContactSheetSettings initialSettings(QuickToolContext context) =>
      ContactSheetSettings(caption: context.features.text ? ContactCaption.name : ContactCaption.none);

  @override
  String actionLabel(int photos) => 'Make contact sheet';

  @override
  String get runningLabel => 'Making sheet';

  /// The readable photos, in order, in pages.
  List<List<int>> _pages(QuickToolContext context, ContactSheetSettings s) {
    final readable = [for (var i = 0; i < context.photos.length; i++) if (context.infoOf(i) != null) i];
    final perPage = contactGrid(s, captions: context.features.text && s.caption != ContactCaption.none).cells.length;
    return [for (var at = 0; at < readable.length; at += perPage) readable.sublist(at, math.min(readable.length, at + perPage))];
  }

  @override
  Widget? options(BuildContext context, QuickToolContext tool, ContactSheetSettings settings, ValueChanged<ContactSheetSettings> update) {
    final s = settings;
    final pages = _pages(tool, s);
    final perPage = contactGrid(s, captions: tool.features.text && s.caption != ContactCaption.none).cells.length;
    final sheets = pages.isEmpty ? 1 : pages.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        QuickSliderRow(
          key: ContactSheetKeys.columns,
          label: 'Columns',
          value: s.columns.toDouble(),
          min: 2,
          max: 8,
          divisions: 6,
          caption: sheets == 1 ? '1 sheet, up to $perPage photos' : '$sheets sheets, up to $perPage photos each',
          onChanged: (v) => update(s.copyWith(columns: v.round())),
        ),
        DovoExportOptionRow(
          label: 'Page',
          child: DovoExportChoices(
            choices: [
              for (final p in ContactPage.values)
                DovoExportChoice(key: ContactSheetKeys.page(p), label: p.label, selected: p == s.page, onTap: () => update(s.copyWith(page: p))),
            ],
          ),
        ),
        if (tool.features.text)
          DovoExportOptionRow(
            label: 'Captions',
            child: DovoExportChoices(
              choices: [
                for (final c in ContactCaption.values)
                  DovoExportChoice(key: ContactSheetKeys.caption(c), label: c.label, selected: c == s.caption, onTap: () => update(s.copyWith(caption: c))),
              ],
            ),
          ),
        QuickSliderRow(
          key: ContactSheetKeys.spacing,
          label: 'Spacing',
          value: s.spacing * 1000,
          min: 0,
          max: 50,
          divisions: 25,
          valueText: '${(s.spacing * s.page.width).round()} px',
          onChanged: (v) => update(s.copyWith(spacing: v / 1000)),
        ),
      ],
    );
  }

  /// The photos of [page] as its chain's inputs 0, 1, 2…
  List<ContactPhoto> _photosOf(QuickToolContext context, List<int> page, List<ImageFileInfo> infos) => [
        for (var k = 0; k < page.length; k++) (input: k, info: infos[k], name: context.photos[page[k]].name, modified: context.photos[page[k]].modifiedAt),
      ];

  @override
  QuickPreviewRequest? preview(QuickToolContext context, ContactSheetSettings settings, QuickOutputSettings output) {
    final pages = _pages(context, settings);
    if (pages.isEmpty) return null;
    // The sheet the photo on screen is on (the first while it can't be read).
    final page = pages.firstWhere((p) => p.contains(context.current), orElse: () => pages.first);
    final infos = [for (final i in page) context.infoOf(i)!];
    final scale = math.min(1.0, math.sqrt(quickPreviewMaxPixels / (settings.page.width * settings.page.height)));
    final grid = contactGrid(settings, captions: false);
    final cell = grid.cells.first.w * scale;
    final canvas = quickCanvasInfo(settings.page.width, settings.page.height);
    return QuickPreviewRequest.onCopies(
      inputs: [for (final i in page) context.photos[i]],
      build: (_) => contactSheetChain(_photosOf(context, page, infos), settings, scale,
          text: context.features.text, copies: true, extra: output.formatOps(canvas)),
      copyPixels: (cell * cell).ceil(),
      saveAs: output.imageOutput(canvas, still: true),
      size: (settings.page.width, settings.page.height),
    );
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, ContactSheetSettings settings, QuickOutputSettings output) {
    final pages = _pages(context, settings);
    final canvas = quickCanvasInfo(settings.page.width, settings.page.height);
    return [
      for (var p = 0; p < pages.length; p++)
        QuickToolJob(
          inputs: pages[p],
          name: pages.length == 1 ? 'Contact sheet' : 'Contact sheet ${p + 1}',
          chain: (infos) => contactSheetChain(_photosOf(context, pages[p], infos), settings, 1, text: context.features.text, extra: output.formatOps(canvas))
              .savedAs(output.imageOutput(canvas, still: true)),
        ),
    ];
  }
}
