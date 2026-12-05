// The result sheet of a photo tool: "Saved 3 photos" and where, the sizes before and after (each
// file and together), the photos that couldn't be made or saved with the reason, and Open (the
// saved library photos in the viewer) or Done. Status is an icon plus words, never a coloured
// border (DESIGN_SYSTEM §2.3). Nothing is logged.

import 'dart:async';

import 'package:dovo_data/domain.dart' show formatDataSize;
import 'package:dovo_library/core.dart' show SaveOutTarget;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import 'quick_tool_input.dart';
import 'quick_tool_port.dart';
import 'quick_tool_run.dart';
import 'quick_tool_save.dart';

/// The result sheet's keys (tests).
abstract final class QuickResultKeys {
  /// The title line.
  static const title = ValueKey('quick-result-title');

  /// The totals line.
  static const totals = ValueKey('quick-result-totals');

  /// Open and Done.
  static const open = ValueKey('quick-result-open');
  static const done = ValueKey('quick-result-done');

  /// The failures.
  static const failures = ValueKey('quick-result-failures');

  /// The tool's own line ([QuickRunNote]).
  static const note = ValueKey('quick-result-note');
}

/// "1 photo", "3 photos".
String quickPhotoCount(int n) => n == 1 ? '1 photo' : '$n photos';

/// The sheet's title for [outcome] of a run that made [made] files.
String quickResultTitle(QuickSaveOutcome outcome, {required int made}) {
  if (outcome.saved > 0) {
    return outcome.target == QuickSaveTarget.share ? 'Shared ${quickPhotoCount(outcome.saved)}' : 'Saved ${quickPhotoCount(outcome.saved)}';
  }
  if (made > 0 && outcome.cancelled) return 'Not saved';
  return 'Nothing was saved';
}

/// "12.4 MB → 4.1 MB · 67% smaller"; only "4.1 MB" when nothing is known to compare with (a
/// frame after the first of one animation, whose size counts with the first).
String quickSizeChange(int before, int after) {
  if (before <= 0) return formatDataSize(after);
  final sizes = '${formatDataSize(before)} → ${formatDataSize(after)}';
  if (after == before) return sizes;
  final percent = ((after - before).abs() * 100 / before).round();
  if (percent == 0) return sizes;
  return '$sizes · $percent% ${after < before ? 'smaller' : 'larger'}';
}

/// Shows the result sheet; true when Done was tapped (the tool closes), false when it was only
/// dismissed or the saved photos were opened.
Future<bool> showQuickToolResult(
  BuildContext context, {
  required QuickToolRunResult result,
  required QuickSaveOutcome outcome,
  required List<QuickToolInput> photos,
  required QuickToolsPort port,
  QuickRunNote? note,
}) async {
  final done = await showDovoSheet<bool>(
    context,
    builder: (sheetContext) => _ResultBody(result: result, outcome: outcome, photos: photos, port: port, note: note),
  );
  return done ?? false;
}

class _ResultBody extends StatelessWidget {
  const _ResultBody({required this.result, required this.outcome, required this.photos, required this.port, this.note});

  final QuickToolRunResult result;
  final QuickRunNote? note;
  final QuickSaveOutcome outcome;
  final List<QuickToolInput> photos;
  final QuickToolsPort port;

  static const int _rowLimit = 30;

  String _namesOf(List<int> inputs) => inputs.map((i) => photos[i].name).join(', ');

  // A file is set against its photos only when it is the one file made from them: the tiles of
  // a photo show their own sizes, and the totals above set them against the photo.
  String _sizeOf(QuickToolOutput o) {
    final shared = o.inputs.any((i) => result.outputs.where((other) => other.inputs.contains(i)).length > 1);
    return shared ? formatDataSize(o.bytes) : quickSizeChange(o.inputBytes, o.bytes);
  }

  @override
  Widget build(BuildContext context) {
    final saved = outcome.saved > 0;
    final open = port.openSaved;
    final canOpen = outcome.entries.isNotEmpty && open != null;
    final where = switch (outcome.target) {
      QuickSaveTarget.dovo => photos.length == 1 ? 'In Dovo, next to the original.' : 'In Dovo, next to the originals.',
      QuickSaveTarget.photos => 'In your photo library.',
      QuickSaveTarget.files => port.fileOut?.capabilities.primarySaveTarget == SaveOutTarget.downloads ? 'In Downloads.' : 'In the folder you chose.',
      QuickSaveTarget.share => 'Sent with another app.',
    };
    final outputs = result.outputs;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Status(
            key: QuickResultKeys.title,
            icon: saved ? DovoIcons.checkCircle : DovoIcons.info,
            color: saved ? DovoColors.success : DovoColors.textSecondary,
            text: quickResultTitle(outcome, made: outputs.length),
            style: DovoTextStyles.headline,
          ),
          if (saved)
            Padding(
              padding: const EdgeInsets.only(left: 28, top: DovoSpacing.xxs),
              child: Text(where, style: DovoTextStyles.bodySecondary),
            ),
          if (outputs.isNotEmpty) ...[
            const SizedBox(height: DovoSpacing.xs),
            Padding(
              padding: const EdgeInsets.only(left: 28),
              child: Text(
                quickSizeChange(result.inputBytes, result.outputBytes),
                key: QuickResultKeys.totals,
                style: DovoTextStyles.bodySecondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
            const SizedBox(height: DovoSpacing.md),
            DovoGroupedList(
              children: [
                for (final o in outputs.take(_rowLimit))
                  DovoListTile(
                    leading: const DovoIconTile(DovoIcons.photo),
                    title: o.name,
                    subtitle: _sizeOf(o),
                    borderRadius: BorderRadius.zero,
                    semanticLabel: '${o.name}, ${_sizeOf(o)}',
                  ),
                if (outputs.length > _rowLimit)
                  DovoListTile(title: 'And ${outputs.length - _rowLimit} more', borderRadius: BorderRadius.zero),
              ],
            ),
          ],
          if (note case final note?) ...[
            const SizedBox(height: DovoSpacing.md),
            _Status(
              key: QuickResultKeys.note,
              icon: note.failed ? DovoIcons.error : DovoIcons.checkCircle,
              color: note.failed ? DovoColors.error : DovoColors.success,
              text: note.text,
            ),
          ],
          if (outcome.denied) ...[
            const SizedBox(height: DovoSpacing.md),
            const _Status(
              icon: DovoIcons.error,
              color: DovoColors.error,
              text: 'Dovo isn’t allowed to add to your photos. Allow it in Settings, then try again.',
            ),
          ] else if (outcome.failed > 0) ...[
            const SizedBox(height: DovoSpacing.md),
            _Status(
              icon: DovoIcons.error,
              color: DovoColors.error,
              text: outcome.failed == 1 ? '1 file couldn’t be saved.' : '${outcome.failed} files couldn’t be saved.',
            ),
          ] else if (outcome.cancelled && outputs.isNotEmpty) ...[
            const SizedBox(height: DovoSpacing.md),
            const _Status(icon: DovoIcons.info, color: DovoColors.textSecondary, text: 'You closed it before saving. Run the tool again to save.'),
          ],
          if (result.failures.isNotEmpty) ...[
            const SizedBox(height: DovoSpacing.md),
            _Status(
              key: QuickResultKeys.failures,
              icon: DovoIcons.error,
              color: DovoColors.error,
              text: result.failures.length == 1 ? '1 couldn’t be made:' : '${result.failures.length} couldn’t be made:',
            ),
            const SizedBox(height: DovoSpacing.sm),
            DovoGroupedList(
              children: [
                for (final f in result.failures.take(_rowLimit))
                  DovoListTile(
                    title: _namesOf(f.inputs),
                    subtitle: f.reason,
                    subtitleMaxLines: 2,
                    borderRadius: BorderRadius.zero,
                  ),
              ],
            ),
          ],
          const SizedBox(height: DovoSpacing.lg),
          if (canOpen) ...[
            DovoButton.primary(
              key: QuickResultKeys.open,
              label: outcome.entries.length == 1 ? 'Open' : 'Open ${quickPhotoCount(outcome.entries.length)}',
              icon: DovoIcons.photos,
              expand: true,
              onPressed: () {
                Navigator.of(context).pop(false);
                unawaited(open(context, outcome.entries));
              },
            ),
            const SizedBox(height: DovoSpacing.sm),
            DovoButton.secondary(key: QuickResultKeys.done, label: 'Done', expand: true, onPressed: () => Navigator.of(context).pop(true)),
          ] else
            DovoButton.primary(key: QuickResultKeys.done, label: 'Done', expand: true, onPressed: () => Navigator.of(context).pop(true)),
        ],
      ),
    );
  }
}

/// A status icon plus words.
class _Status extends StatelessWidget {
  const _Status({super.key, required this.icon, required this.color, required this.text, this.style});

  final IconData icon;
  final Color color;
  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 20, color: color)),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: style ?? DovoTextStyles.body)),
          ],
        ),
      );
}
