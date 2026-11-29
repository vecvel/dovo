// OWNER: HOM-23
//
// Pieces shared by the text viewer and the CSV grid: the "first 50 MB" notice with "Open in
// another app" (HOM plan §8.4), the options menu button, the loading state and the row metrics
// that follow the text scale.

import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../card/viewer_bar.dart' show DocumentHostActions;
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import '../card/document_format.dart';
import '../card/document_out.dart';
import '../router/viewer_file.dart';

/// The text style of document rows and cells (Figtree from the theme, tabular figures).
TextStyle documentRowStyle(Color color) => TextStyle(
      fontSize: 13,
      height: 1.45,
      color: color,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

/// The height of one unwrapped row at the ambient text scale.
// Rounded up to a quarter point, which binary floating point holds exactly: with a fraction like
// 18.85 the list's extent over millions of rows drifts past the framework's tolerance.
double documentRowExtent(BuildContext context, {double padding = 0}) =>
    ((MediaQuery.textScalerOf(context).scale(13) * 1.45 + padding) * 4).ceilToDouble() / 4;

/// Tabs as four spaces (a Text lays out a tab as one narrow glyph).
String displayRow(String row) => row.contains('\t') ? row.replaceAll('\t', '    ') : row;

/// "Showing the first 50 MB" with "Open in another app" next to it.
class TruncationNotice extends StatelessWidget {
  /// A notice for [file], of which [shownBytes] of [totalBytes] are shown.
  const TruncationNotice({super.key, required this.file, required this.shownBytes, required this.totalBytes, this.fileOut});

  /// The file.
  final ViewerFile file;

  /// Bytes shown.
  final int shownBytes;

  /// Size of the file.
  final int totalBytes;

  /// Getting files out; the button hides without "Open in another app".
  final FileOutPort? fileOut;

  @override
  Widget build(BuildContext context) {
    final port = fileOut;
    final text = Text(
      'Showing the first ${formatByteSize(shownBytes)} of ${formatByteSize(totalBytes)}.',
      style: DovoTextStyles.bodySecondary,
    );
    final button = port != null && port.capabilities.canOpenIn
        ? Builder(
            builder: (context) => DovoButton.tonal(
              label: 'Open in another app',
              icon: DovoIcons.openExternal,
              semanticLabel: 'Open in another app',
              onPressed: () => openInAnotherApp(context, port, file),
            ),
          )
        : null;
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: DovoColors.surface,
        border: Border(bottom: DovoBorders.bar),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.sm),
        child: LayoutBuilder(
          builder: (context, c) {
            if (button == null) return Align(alignment: Alignment.centerLeft, child: text);
            // Side by side only when the button and a readable share of the sentence both fit at
            // the ambient text scale: the button grows with it, and a fixed 440 px cut left the
            // sentence a sliver at 568 px and 1.35 (wrapped into a 224 px tall notice that squeezed
            // the CSV grid below its header row).
            final fontSize = DovoTextStyles.bodySecondary.fontSize ?? 14;
            final scale = MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;
            if (c.maxWidth < 440 * scale) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [text, const SizedBox(height: DovoSpacing.xs), button],
              );
            }
            return Row(children: [Expanded(child: text), const SizedBox(width: DovoSpacing.sm), button]);
          },
        ),
      ),
    );
  }
}

/// The round "View options" button that opens [entries].
class ViewerOptionsButton extends StatelessWidget {
  /// A menu button with [entries].
  const ViewerOptionsButton({super.key, required this.entries, this.onMenuOpenChanged});

  /// The menu.
  final List<DovoMenuEntry> entries;

  /// Notifies when the options menu opens or closes.
  final ValueChanged<bool>? onMenuOpenChanged;

  @override
  Widget build(BuildContext context) {
    // The app's file menu joins this one (owner 2026-11-23: one "⋯" in the bar, not two).
    final fileActions = DocumentHostActions.fileActionsOf(context);
    return DovoMenuAnchor(
      width: 240,
      alignment: DovoMenuAlignment.end,
      onOpen: onMenuOpenChanged == null ? null : () => onMenuOpenChanged!(true),
      onClose: onMenuOpenChanged == null ? null : () => onMenuOpenChanged!(false),
      entries: [
        ...entries,
        if (fileActions != null) ...[
          if (entries.isNotEmpty) const DovoMenuDivider(),
          DovoMenuItem(
            label: 'File actions…',
            icon: DovoIcons.share,
            onTap: () => fileActions(context),
          ),
        ],
      ],
      builder: (context, open, isOpen) => DovoIconButton(
        icon: DovoIcons.more,
        size: 44,
        selected: isOpen,
        onPressed: open,
        semanticLabel: 'View options',
        tooltip: 'View options',
      ),
    );
  }
}

/// The centred spinner shown while a document loads.
class DocumentLoading extends StatelessWidget {
  /// A loading state.
  const DocumentLoading({super.key});

  @override
  Widget build(BuildContext context) => const Center(child: DovoSpinner(semanticLabel: 'Opening the file'));
}
