// OWNER: HOM-28
// EXTENDED: edit-hub (the Edit hub's tool pickers reuse this sheet: its title, search hint, empty
// texts and button label can be set, [minPicks] keeps Add disabled until enough are checked, and
// [single] picks the tapped row at once; [leadingBuilder] draws a row's leading, e.g. a photo
// thumbnail. The merge screen's "Add files" keeps the defaults.)
// EXTENDED: device-photos (the sheet can also take files straight from the device: "From Photos"
// and "From Files" head the sheet once Dovo holds candidates, and the empty state offers
// "Choose from Photos" and "Browse Files". The app root imports a device pick into the library and
// hands the new entries back ([PdfDevicePick]); a single picker returns the first at once, a
// multiple one lists and checks them.)
//
// "Add files" of the merge screen (HOM plan §8.5): a kit sheet listing the library's PDFs and
// photos (newest first, the app root supplies them), filtered by a name search, with a check per
// row and Add. Rows already in the merge are marked as such but can be added again. Kit components
// only (rule 31), 44 px rows, no hover or press tints.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import 'pdf_tool_launcher.dart';

/// Takes files from the device (the system photo or file picker) and resolves to them as picker
/// items, already usable files (empty when cancelled or failed; the callee says why). [multiple]:
/// the picker may take several.
typedef PdfDevicePick = Future<List<PdfMergeItem>> Function(BuildContext context, {required bool multiple});

/// The empty state's message when the sheet offers device sources.
const String pdfPickerDeviceEmptyMessage = 'Pick from your device. A copy is kept in Dovo.';

/// The empty state's message when it doesn't.
const String pdfPickerLibraryEmptyMessage = 'Import some into Dovo first.';

/// Shows the picker over [candidates]; resolves to the picked items in list order (empty when
/// dismissed). The other arguments are [PdfMergePickerBody]'s; [title] heads the sheet.
Future<List<PdfMergeItem>> showPdfMergePicker(
  BuildContext context, {
  required List<PdfMergeItem> candidates,
  List<PdfMergeItem> current = const [],
  String title = 'Add files',
  String searchHint = 'Search PDFs and photos',
  String emptyTitle = 'No PDFs or photos in Dovo yet',
  String? emptyMessage,
  IconData emptyIcon = DovoIcons.file,
  String confirmLabel = 'Add',
  int minPicks = 1,
  bool single = false,
  Widget Function(PdfMergeItem item)? leadingBuilder,
  PdfDevicePick? pickFromPhotos,
  PdfDevicePick? pickFromFiles,
}) async {
  final picked = await showDovoSheet<List<PdfMergeItem>>(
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
    this.emptyTitle = 'No PDFs or photos in Dovo yet',
    this.emptyMessage,
    this.emptyIcon = DovoIcons.file,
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

  /// "From Photos" and "From Files" above the search, once Dovo holds candidates.
  Widget _deviceRow() {
    final photos = widget.pickFromPhotos;
    final files = widget.pickFromFiles;
    Widget button(Key key, String label, IconData icon, String semantics, PdfDevicePick pick) => DovoButton.secondary(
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
          Expanded(child: button(const ValueKey('pdf-merge-picker-from-photos'), 'From Photos', DovoIcons.photos, 'Add from Photos', photos)),
        if (photos != null && files != null) const SizedBox(width: DovoSpacing.sm),
        if (files != null)
          Expanded(child: button(const ValueKey('pdf-merge-picker-from-files'), 'From Files', DovoIcons.folderOpen, 'Add from Files', files)),
      ],
    );
  }

  /// The empty state's actions: the photo library first (primary), then Files.
  List<Widget> _emptyActions() {
    final photos = widget.pickFromPhotos;
    final files = widget.pickFromFiles;
    return [
      if (photos != null)
        DovoButton.primary(
          key: const ValueKey('pdf-merge-picker-empty-photos'),
          label: 'Choose from Photos',
          icon: DovoIcons.photos,
          semanticLabel: 'Choose from Photos',
          onPressed: _action(photos),
        ),
      if (files != null)
        DovoButton(
          key: const ValueKey('pdf-merge-picker-empty-files'),
          variant: photos == null ? DovoButtonVariant.primary : DovoButtonVariant.secondary,
          label: 'Browse Files',
          icon: DovoIcons.folderOpen,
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
          const SizedBox(height: DovoSpacing.sm),
        ],
        if (_importing) ...[
          const _ImportingNote(),
          const SizedBox(height: DovoSpacing.sm),
        ],
        if (!none) ...[
          DovoSearchField(controller: _query, hint: widget.searchHint, semanticLabel: widget.searchHint, onChanged: (_) => setState(() {})),
          const SizedBox(height: DovoSpacing.sm),
        ],
        SizedBox(
          height: height.clamp(160.0, 520.0),
          child: none
              ? DovoEmptyState(
                  key: const ValueKey('pdf-merge-picker-empty'),
                  icon: widget.emptyIcon,
                  iconColor: DovoColors.textSecondary,
                  title: widget.emptyTitle,
                  message: widget.emptyMessage ?? (_hasDeviceSource ? pdfPickerDeviceEmptyMessage : pdfPickerLibraryEmptyMessage),
                  actions: _emptyActions(),
                )
              : shown.isEmpty
                  ? const DovoEmptyState(
                      key: ValueKey('pdf-merge-picker-no-match'),
                      icon: DovoIcons.search,
                      iconColor: DovoColors.textSecondary,
                      title: 'No matches',
                      message: 'Try another name.',
                    )
                  // One grouped card, iOS-style (owner 2026-11-23): hairline separators between the
                  // rows and a check circle on each, instead of rounded rows that touched. The card
                  // is as tall as its rows and scrolls inside the box when they don't fit; the list
                  // adds no safe-area padding of its own (that left a gap above the first row).
                  : Align(
                      alignment: Alignment.topCenter,
                      child: Container(
                        clipBehavior: Clip.antiAlias,
                        decoration: ShapeDecoration(color: DovoColors.surface, shape: DovoDepth.shape(DovoRadius.controlAll)),
                        foregroundDecoration: ShapeDecoration(shape: DovoDepth.border(borderRadius: DovoRadius.controlAll)),
                        child: ListView.separated(
                          key: const ValueKey('pdf-merge-picker-list'),
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          itemCount: shown.length,
                          separatorBuilder: (context, i) => const Padding(
                            padding: EdgeInsetsDirectional.only(start: 68),
                            child: SizedBox(height: DovoBorders.width, child: ColoredBox(color: DovoColors.divider)),
                          ),
                          itemBuilder: (context, i) {
                            final c = shown[i];
                            final picked = _picked.contains(c);
                            final already = widget.current.contains(c);
                            final leading = widget.leadingBuilder;
                            return DovoListTile(
                              key: ValueKey('pdf-merge-pick-$i'),
                              leading: leading != null ? leading(c) : DovoIconTile(c.isImage ? DovoIcons.photo : DovoIcons.pdf),
                              title: c.displayName,
                              subtitle: already ? 'Already in the merge' : (c.isImage ? 'Photo' : 'PDF'),
                              borderRadius: BorderRadius.zero,
                              toggled: widget.single ? null : picked,
                              trailing: widget.single ? null : _PickCircle(picked: picked),
                              semanticLabel: c.displayName,
                              onTap: widget.single
                                  ? () => widget.onDone([c])
                                  : () => setState(() => picked ? _picked.remove(c) : _picked.add(c)),
                            );
                          },
                        ),
                      ),
                    ),
        ),
        if (!widget.single && !none) ...[
          const SizedBox(height: DovoSpacing.md),
          DovoButton.primary(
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

/// "Adding to Dovo…" while a device pick is copied in.
/// The pick mark of a multi-pick row: an empty ring, or the theme's red check circle once picked.
class _PickCircle extends StatelessWidget {
  const _PickCircle({required this.picked});

  final bool picked;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: picked ? DovoColors.primary : null,
            border: Border.all(color: picked ? DovoColors.primary : DovoColors.textMuted, width: 1.5),
          ),
          child: picked ? DovoIcon(DovoIcons.check, size: 14, color: DovoColors.foregroundOn(DovoColors.primary)) : null,
        ),
      );
}

class _ImportingNote extends StatelessWidget {
  const _ImportingNote();

  @override
  Widget build(BuildContext context) => Semantics(
        key: const ValueKey('pdf-merge-picker-importing'),
        liveRegion: true,
        label: 'Adding to Dovo',
        excludeSemantics: true,
        child: const Row(
          children: [
            DovoSpinner(size: 16, semanticLabel: 'Adding to Dovo'),
            SizedBox(width: DovoSpacing.sm),
            Expanded(child: Text('Adding to Dovo…', style: DovoTextStyles.bodySecondary)),
          ],
        ),
      );
}
