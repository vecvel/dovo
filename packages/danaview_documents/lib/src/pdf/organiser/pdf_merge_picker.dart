// OWNER: HOM-28
// EXTENDED: edit-hub (the Edit hub's tool pickers reuse this sheet: its title, search hint, empty
// texts and button label can be set, [minPicks] keeps Add disabled until enough are checked, and
// [single] picks the tapped row at once; [leadingBuilder] draws a row's leading, e.g. a photo
// thumbnail. The merge screen's "Add files" keeps the defaults.)
// EXTENDED: device-photos (the sheet can also take files straight from the device: "From Photos"
// and "From Files" head the sheet once Danaview holds candidates, and the empty state offers
// "Choose from Photos" and "Browse Files". The app root imports a device pick into the library and
// hands the new entries back ([PdfDevicePick]); a single picker returns the first at once, a
// multiple one lists and checks them.)
//
// "Add files" of the merge screen (HOM plan §8.5): a kit sheet listing the library's PDFs and
// photos (newest first, the app root supplies them), filtered by a name search, with a check per
// row and Add. Rows already in the merge are marked as such but can be added again. Kit components
// only (rule 31), 44 px rows, no hover or press tints.

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import 'pdf_tool_launcher.dart';

/// Takes files from the device (the system photo or file picker) and resolves to them as picker
/// items, already usable files (empty when cancelled or failed; the callee says why). [multiple]:
/// the picker may take several.
typedef PdfDevicePick = Future<List<PdfMergeItem>> Function(BuildContext context, {required bool multiple});

/// The empty state's message when the sheet offers device sources.
const String pdfPickerDeviceEmptyMessage = 'Pick from your device. A copy is kept in Danaview.';

/// The empty state's message when it doesn't.
const String pdfPickerLibraryEmptyMessage = 'Import some into Danaview first.';

/// Shows the picker over [candidates]; resolves to the picked items in list order (empty when
/// dismissed). The other arguments are [PdfMergePickerBody]'s; [title] heads the sheet.
Future<List<PdfMergeItem>> showPdfMergePicker(
  BuildContext context, {
  required List<PdfMergeItem> candidates,
  List<PdfMergeItem> current = const [],
  String title = 'Add files',
  String searchHint = 'Search PDFs and photos',
  String emptyTitle = 'No PDFs or photos in Danaview yet',
  String? emptyMessage,
  IconData emptyIcon = DanaviewIcons.file,
  String confirmLabel = 'Add',
  int minPicks = 1,
  bool single = false,
  Widget Function(PdfMergeItem item)? leadingBuilder,
  PdfDevicePick? pickFromPhotos,
  PdfDevicePick? pickFromFiles,
}) async {
  final picked = await showDanaviewSheet<List<PdfMergeItem>>(
    context,
    title: title,
    builder: (sheetContext) => PdfMergePickerBody(
      candidates: candidates,
      current: current,
      searchHint: searchHint,
      emptyTitle: emptyTitle,
      emptyMessage: emptyMessage,
      emptyIcon: emptyIcon,
      confirmLabel: confirmLabel,
      minPicks: minPicks,
      single: single,
      leadingBuilder: leadingBuilder,
      pickFromPhotos: pickFromPhotos,
      pickFromFiles: pickFromFiles,
      onDone: (items) => Navigator.of(sheetContext).pop(items),
    ),
  );
  return picked ?? const [];
}

/// The body of the merge picker.
class PdfMergePickerBody extends StatefulWidget {
  /// A picker over [candidates]; [current] are already in the merge.
  const PdfMergePickerBody({
    super.key,
    required this.candidates,
    required this.onDone,
    this.current = const [],
    this.searchHint = 'Search PDFs and photos',
    this.emptyTitle = 'No PDFs or photos in Danaview yet',
    this.emptyMessage,
    this.emptyIcon = DanaviewIcons.file,
    this.confirmLabel = 'Add',
    this.minPicks = 1,
    this.single = false,
    this.leadingBuilder,
    this.pickFromPhotos,
    this.pickFromFiles,
  });

  /// PDFs and photos to choose from.
  final List<PdfMergeItem> candidates;

  /// Already in the merge.
  final List<PdfMergeItem> current;

  /// Called with the picked items.
  final ValueChanged<List<PdfMergeItem>> onDone;

  /// The search field's hint.
  final String searchHint;

  /// The empty state's title (no candidates).
  final String emptyTitle;

  /// The empty state's message (null: [pdfPickerDeviceEmptyMessage] with a device source,
  /// [pdfPickerLibraryEmptyMessage] without).
  final String? emptyMessage;

  /// The empty state's icon: the kind of file the picker offers (a page for PDFs and photos).
  final IconData emptyIcon;

  /// The button's label; "Add 2" once two are checked.
  final String confirmLabel;

  /// The button stays disabled until this many rows are checked.
  final int minPicks;

  /// A tap picks that row at once (no checks, no button).
  final bool single;

  /// A row's leading (null: the PDF or photo icon tile).
  final Widget Function(PdfMergeItem item)? leadingBuilder;

  /// "From Photos" / "Choose from Photos": the system photo picker (null: not offered).
  final PdfDevicePick? pickFromPhotos;

  /// "From Files" / "Browse Files": the system file picker (null: not offered).
  final PdfDevicePick? pickFromFiles;

  @override
  State<PdfMergePickerBody> createState() => _PdfMergePickerBodyState();
}

class _PdfMergePickerBodyState extends State<PdfMergePickerBody> {
  final TextEditingController _query = TextEditingController();
  final List<PdfMergeItem> _picked = [];

  /// Device picks of this sheet, newest first, listed above [PdfMergePickerBody.candidates].
  final List<PdfMergeItem> _fromDevice = [];
  bool _importing = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  bool get _hasDeviceSource => widget.pickFromPhotos != null || widget.pickFromFiles != null;

  List<PdfMergeItem> get _all => [..._fromDevice, ...widget.candidates];

  List<PdfMergeItem> get _shown {
    final all = _all;
    final q = _query.text.trim().toLowerCase();
    if (q.isEmpty) return all;
    return [
      for (final c in all)
        if (c.displayName.toLowerCase().contains(q)) c,
    ];
  }

  Future<void> _fromDeviceWith(PdfDevicePick pick) async {
    if (_importing) return;
    setState(() => _importing = true);
    List<PdfMergeItem> items;
    try {
      items = await pick(context, multiple: !widget.single);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
    if (!mounted || items.isEmpty) return;
    if (widget.single) {
      widget.onDone([items.first]);
      return;
    }
    setState(() {
      final known = _all;
      for (final item in items.reversed) {
        if (!known.contains(item)) _fromDevice.insert(0, item);
      }
      for (final item in items) {
        if (!_picked.contains(item)) _picked.add(item);
      }
      _query.clear();
    });
  }

  VoidCallback? _action(PdfDevicePick? pick) => pick == null || _importing ? null : () => _fromDeviceWith(pick);

  /// "From Photos" and "From Files" above the search, once Danaview holds candidates.
  Widget _deviceRow() {
    final photos = widget.pickFromPhotos;
    final files = widget.pickFromFiles;
    Widget button(Key key, String label, IconData icon, String semantics, PdfDevicePick pick) => DanaviewButton.secondary(
          key: key,
          label: label,
          icon: icon,
          expand: true,
          semanticLabel: semantics,
          onPressed: _action(pick),
        );
    return Row(
      children: [
        if (photos != null)
          Expanded(child: button(const ValueKey('pdf-merge-picker-from-photos'), 'From Photos', DanaviewIcons.photos, 'Add from Photos', photos)),
        if (photos != null && files != null) const SizedBox(width: DanaviewSpacing.sm),
        if (files != null)
          Expanded(child: button(const ValueKey('pdf-merge-picker-from-files'), 'From Files', DanaviewIcons.folderOpen, 'Add from Files', files)),
      ],
    );
  }

  /// The empty state's actions: the photo library first (primary), then Files.
  List<Widget> _emptyActions() {
    final photos = widget.pickFromPhotos;
    final files = widget.pickFromFiles;
    return [
      if (photos != null)
        DanaviewButton.primary(
          key: const ValueKey('pdf-merge-picker-empty-photos'),
          label: 'Choose from Photos',
          icon: DanaviewIcons.photos,
          semanticLabel: 'Choose from Photos',
          onPressed: _action(photos),
        ),
      if (files != null)
        DanaviewButton(
          key: const ValueKey('pdf-merge-picker-empty-files'),
          variant: photos == null ? DanaviewButtonVariant.primary : DanaviewButtonVariant.secondary,
          label: 'Browse Files',
          icon: DanaviewIcons.folderOpen,
          semanticLabel: 'Browse Files',
          onPressed: _action(files),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final none = _all.isEmpty;
    final height = MediaQuery.sizeOf(context).height * 0.5;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_hasDeviceSource && !none) ...[
          _deviceRow(),
          const SizedBox(height: DanaviewSpacing.sm),
        ],
        if (_importing) ...[
          const _ImportingNote(),
          const SizedBox(height: DanaviewSpacing.sm),
        ],
        if (!none) ...[
          DanaviewSearchField(controller: _query, hint: widget.searchHint, semanticLabel: widget.searchHint, onChanged: (_) => setState(() {})),
          const SizedBox(height: DanaviewSpacing.sm),
        ],
        SizedBox(
          height: height.clamp(160.0, 520.0),
          child: none
              ? DanaviewEmptyState(
                  key: const ValueKey('pdf-merge-picker-empty'),
                  icon: widget.emptyIcon,
                  iconColor: DanaviewColors.textSecondary,
                  title: widget.emptyTitle,
                  message: widget.emptyMessage ?? (_hasDeviceSource ? pdfPickerDeviceEmptyMessage : pdfPickerLibraryEmptyMessage),
                  actions: _emptyActions(),
                )
              : shown.isEmpty
                  ? const DanaviewEmptyState(
                      key: ValueKey('pdf-merge-picker-no-match'),
                      icon: DanaviewIcons.search,
                      iconColor: DanaviewColors.textSecondary,
                      title: 'No matches',
                      message: 'Try another name.',
                    )
                  : ClipRect(
                      child: ListView.builder(
                        key: const ValueKey('pdf-merge-picker-list'),
                        itemCount: shown.length,
                        itemBuilder: (context, i) {
                          final c = shown[i];
                          final picked = _picked.contains(c);
                          final already = widget.current.contains(c);
                          final leading = widget.leadingBuilder;
                          return DanaviewListTile(
                            key: ValueKey('pdf-merge-pick-$i'),
                            leading: leading != null ? leading(c) : DanaviewIconTile(c.isImage ? DanaviewIcons.photo : DanaviewIcons.pdf),
                            title: c.displayName,
                            subtitle: already ? 'Already in the merge' : (c.isImage ? 'Photo' : 'PDF'),
                            selected: picked,
                            toggled: widget.single ? null : picked,
                            trailing: picked ? const DanaviewIcon(DanaviewIcons.check, size: 20, color: DanaviewColors.primaryLight) : null,
                            semanticLabel: c.displayName,
                            onTap: widget.single ? () => widget.onDone([c]) : () => setState(() => picked ? _picked.remove(c) : _picked.add(c)),
                          );
                        },
                      ),
                    ),
        ),
        if (!widget.single && !none) ...[
          const SizedBox(height: DanaviewSpacing.md),
          DanaviewButton.primary(
            key: const ValueKey('pdf-merge-picker-add'),
            label: _picked.isEmpty ? widget.confirmLabel : '${widget.confirmLabel} ${_picked.length}',
            expand: true,
            semanticLabel: widget.confirmLabel,
            onPressed: _picked.isEmpty || _picked.length < widget.minPicks ? null : () => widget.onDone(List.of(_picked)),
          ),
        ],
      ],
    );
  }
}

/// "Adding to Danaview…" while a device pick is copied in.
class _ImportingNote extends StatelessWidget {
  const _ImportingNote();

  @override
  Widget build(BuildContext context) => Semantics(
        key: const ValueKey('pdf-merge-picker-importing'),
        liveRegion: true,
        label: 'Adding to Danaview',
        excludeSemantics: true,
        child: const Row(
          children: [
            DanaviewSpinner(size: 16, semanticLabel: 'Adding to Danaview'),
            SizedBox(width: DanaviewSpacing.sm),
            Expanded(child: Text('Adding to Danaview…', style: DanaviewTextStyles.bodySecondary)),
          ],
        ),
      );
}
