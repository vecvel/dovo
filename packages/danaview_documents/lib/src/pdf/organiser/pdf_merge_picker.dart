// OWNER: HOM-28
// EXTENDED: edit-hub (the Edit hub's tool pickers reuse this sheet: its title, search hint, empty
// texts and button label can be set, [minPicks] keeps Add disabled until enough are checked, and
// [single] picks the tapped row at once; [leadingBuilder] draws a row's leading, e.g. a photo
// thumbnail. The merge screen's "Add files" keeps the defaults.)
//
// "Add files" of the merge screen (HOM plan §8.5): a kit sheet listing the library's PDFs and
// photos (newest first, the app root supplies them), filtered by a name search, with a check per
// row and Add. Rows already in the merge are marked as such but can be added again. Kit components
// only (rule 31), 44 px rows, no hover or press tints.

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import 'pdf_tool_launcher.dart';

/// Shows the picker over [candidates]; resolves to the picked items in list order (empty when
/// dismissed). The other arguments are [PdfMergePickerBody]'s; [title] heads the sheet.
Future<List<PdfMergeItem>> showPdfMergePicker(
  BuildContext context, {
  required List<PdfMergeItem> candidates,
  List<PdfMergeItem> current = const [],
  String title = 'Add files',
  String searchHint = 'Search PDFs and photos',
  String emptyTitle = 'No PDFs or photos',
  String emptyMessage = 'Import some into Danaview first.',
  IconData emptyIcon = DanaviewIcons.file,
  String confirmLabel = 'Add',
  int minPicks = 1,
  bool single = false,
  Widget Function(PdfMergeItem item)? leadingBuilder,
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
    this.emptyTitle = 'No PDFs or photos',
    this.emptyMessage = 'Import some into Danaview first.',
    this.emptyIcon = DanaviewIcons.file,
    this.confirmLabel = 'Add',
    this.minPicks = 1,
    this.single = false,
    this.leadingBuilder,
  });

  /// PDFs and photos to choose from.
  final List<PdfMergeItem> candidates;

  /// Already in the merge.
  final List<PdfMergeItem> current;

  /// Called with the picked items.
  final ValueChanged<List<PdfMergeItem>> onDone;

  /// The search field's hint.
  final String searchHint;

  /// The empty state's title and message (no candidates).
  final String emptyTitle;

  /// See [emptyTitle].
  final String emptyMessage;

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

  @override
  State<PdfMergePickerBody> createState() => _PdfMergePickerBodyState();
}

class _PdfMergePickerBodyState extends State<PdfMergePickerBody> {
  final TextEditingController _query = TextEditingController();
  final List<PdfMergeItem> _picked = [];

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<PdfMergeItem> get _shown {
    final q = _query.text.trim().toLowerCase();
    if (q.isEmpty) return widget.candidates;
    return [
      for (final c in widget.candidates)
        if (c.displayName.toLowerCase().contains(q)) c,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final height = MediaQuery.sizeOf(context).height * 0.5;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DanaviewSearchField(controller: _query, hint: widget.searchHint, semanticLabel: widget.searchHint, onChanged: (_) => setState(() {})),
        const SizedBox(height: DanaviewSpacing.sm),
        SizedBox(
          height: height.clamp(160.0, 520.0),
          child: shown.isEmpty
              ? Center(
                  child: DanaviewEmptyState(
                    icon: widget.emptyIcon,
                    iconColor: DanaviewColors.textSecondary,
                    title: widget.emptyTitle,
                    message: widget.emptyMessage,
                  ),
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
        if (!widget.single) ...[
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
