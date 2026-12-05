// OWNER: UX-39
//
// The non-settings states of the export sheet (ux.md §11.4): pre-check steps (relink, waiting for
// reverse and freeze jobs), the first-export notice, preflight warnings, Preparing, Running with
// phase, ETA and the background copy per `BackgroundExportKind`, Cancelling, Interrupted with
// "Resume export", Completed with the destinations, Failed with the fallbacks, and the one-shot
// "Your export finished" card (D-39). Custom components only; text wraps instead of truncating.

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../app/editor_messages.dart';
import '../../../app/strings/export_strings.dart';
import '../../state/editor_state.dart' show ExportFailed, ExportFailureKind;
import 'export_controller.dart';

/// Icon tile, title and detail of a state.
class ExportStatusHeader extends StatelessWidget {
  /// Creates the header; [spinner] shows a spinner instead of the icon.
  const ExportStatusHeader({super.key, this.icon, this.color = DovoColors.primaryLight, required this.title, this.detail, this.spinner = false});

  /// Icon.
  final IconData? icon;

  /// Icon colour.
  final Color color;

  /// Title.
  final String title;

  /// Detail under the title.
  final String? detail;

  /// Whether to show a spinner.
  final bool spinner;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: DovoIconHeading(
          leading: spinner
              ? const SizedBox(width: 40, height: 40, child: Center(child: DovoSpinner(size: 24, semanticLabel: 'Working')))
              : ExcludeSemantics(child: DovoIconTile(icon ?? DovoIcons.share, color: color, size: 40)),
          title: Text(title, style: DovoFlowText.headline),
          message: detail == null ? null : Text(detail!, style: DovoFlowText.caption.copyWith(color: DovoColors.textSecondary)),
        ),
      );
}

String _clock(Duration d) {
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
}

/// The pre-checks are running.
class ExportCheckingView extends StatelessWidget {
  /// Creates the view.
  const ExportCheckingView({super.key});

  @override
  Widget build(BuildContext context) => const Column(
        key: ValueKey('export-checking'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [ExportStatusHeader(spinner: true, title: ExportStrings.checking)],
      );
}

/// Missing media: relink first (ux.md §11.1 check 1).
class ExportRelinkView extends StatelessWidget {
  /// Creates the view.
  const ExportRelinkView({super.key, required this.count, required this.onRelink, required this.onClose});

  /// Missing files.
  final int count;

  /// Opens the relink sheet.
  final VoidCallback onRelink;

  /// Closes the sheet.
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-relink'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(key: const ValueKey('export-relink-cancel'), label: ExportStrings.cancel, onPressed: onClose),
            DovoButton.primary(key: const ValueKey('export-relink-button'), label: ExportStrings.relinkButton, icon: DovoIcons.link, onPressed: onRelink),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExportStatusHeader(icon: DovoIcons.linkOff, color: DovoColors.warning, title: ExportStrings.relinkHeadline(count), detail: ExportStrings.relinkDetail),
          ],
        ),
      );
}

/// Waiting for reverse and freeze jobs (ux.md §11.1 check 2).
class ExportWaitingView extends StatelessWidget {
  /// Creates the view.
  const ExportWaitingView({super.key, required this.state, required this.onClose});

  /// The state.
  final ExportUiWaiting state;

  /// Closes the sheet (Cancel).
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-waiting'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(key: const ValueKey('export-waiting-cancel'), label: ExportStrings.cancel, onPressed: onClose),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExportStatusHeader(spinner: true, title: ExportStrings.waitingHeadline(state.count), detail: ExportStrings.waitingDetail),
            const SizedBox(height: DovoSpacing.md),
            DovoProgressBar(value: state.progress, semanticLabel: ExportStrings.waitingHeadline(state.count)),
          ],
        ),
      );
}

/// The first-export notice about the background (ux.md §11.5).
class ExportNoticeView extends StatelessWidget {
  /// Creates the view.
  const ExportNoticeView({super.key, required this.state, required this.controller});

  /// The state.
  final ExportUiNotice state;

  /// The controller.
  final ExportController controller;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-notice'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(key: const ValueKey('export-notice-back'), label: ExportStrings.noticeBack, onPressed: controller.backToSetup),
            DovoButton.primary(key: const ValueKey('export-notice-continue'), label: ExportStrings.noticeContinue, onPressed: controller.confirmNotice),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExportStatusHeader(
              icon: DovoIcons.notify,
              title: ExportStrings.backgroundNoticeTitle,
              detail: state.explainNotifications ? ExportStrings.notificationExplainer : ExportStrings.backgroundCopy(state.kind),
            ),
            if (state.explainNotifications) ...[
              const SizedBox(height: DovoSpacing.md),
              Text(ExportStrings.backgroundCopy(state.kind), style: DovoFlowText.secondary),
            ],
          ],
        ),
      );
}

/// Preflight warnings to confirm.
class ExportWarningsView extends StatelessWidget {
  /// Creates the view.
  const ExportWarningsView({super.key, required this.state, required this.controller});

  /// The state.
  final ExportUiWarnings state;

  /// The controller.
  final ExportController controller;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-warnings'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(key: const ValueKey('export-warnings-back'), label: ExportStrings.changeSettings, onPressed: controller.backToSetup),
            DovoButton.primary(key: const ValueKey('export-warnings-continue'), label: ExportStrings.exportAnyway, onPressed: controller.confirmWarnings),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const ExportStatusHeader(icon: DovoIcons.warning, color: DovoColors.warning, title: ExportStrings.warningsTitle),
            const SizedBox(height: DovoSpacing.sm),
            for (final w in state.warnings)
              Padding(
                padding: const EdgeInsets.only(top: DovoSpacing.sm),
                child: Text(ExportStrings.warning(w.code), key: ValueKey('export-warning-${w.code}'), style: DovoFlowText.body),
              ),
          ],
        ),
      );
}

/// Preparing: sprite pre-pass, compile and preflight.
class ExportPreparingView extends StatelessWidget {
  /// Creates the view.
  const ExportPreparingView({super.key, required this.state, required this.controller});

  /// The state.
  final ExportUiPreparing state;

  /// The controller.
  final ExportController controller;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-preparing'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(
              key: const ValueKey('export-preparing-cancel'),
              label: ExportStrings.cancel,
              onPressed: state.cancelling ? null : controller.cancel,
            ),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExportStatusHeader(spinner: true, title: state.cancelling ? ExportStrings.cancelling : ExportStrings.preparing),
            const SizedBox(height: DovoSpacing.md),
            DovoProgressBar(value: state.fraction, semanticLabel: ExportStrings.preparing),
          ],
        ),
      );
}

/// Encoding: percent, phase, ETA, background copy, Cancel.
class ExportRunningView extends StatelessWidget {
  /// Creates the view; [onCancel] asks for confirmation.
  const ExportRunningView({super.key, required this.state, required this.onCancel});

  /// The state.
  final ExportUiRunning state;

  /// Cancel pressed.
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final note = state.pausedInBackground
        ? ExportStrings.pausedInBackground
        : state.backgrounded
            ? ExportStrings.runningInBackground
            : state.notificationsUnanswered
                ? ExportStrings.notificationsUnanswered
                : ExportStrings.backgroundCopy(state.backgroundKind);
    final eta = state.eta;
    return DovoSheetBody(
      key: const ValueKey('export-running'),
      actions: [
        DovoButtonBar(children: [
          DovoButton.secondary(key: const ValueKey('export-cancel'), label: ExportStrings.cancel, icon: DovoIcons.close, onPressed: onCancel),
        ]),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            liveRegion: true,
            container: true,
            label: '${ExportStrings.progressLabel} ${ExportStrings.percent(state.fraction)}',
            child: ExcludeSemantics(
              child: Text(ExportStrings.percent(state.fraction), key: const ValueKey('export-percent'), style: DovoFlowText.big),
            ),
          ),
          const SizedBox(height: DovoSpacing.sm),
          DovoProgressBar(value: state.fraction, height: 8, semanticLabel: ExportStrings.progressLabel),
          const SizedBox(height: DovoSpacing.sm),
          Text(ExportStrings.phaseLabel(state.phase), key: const ValueKey('export-phase'), style: DovoFlowText.headline),
          if (eta != null) ...[
            const SizedBox(height: 2),
            Text(ExportStrings.eta(eta), key: const ValueKey('export-eta'), style: DovoFlowText.secondary),
          ],
          const SizedBox(height: DovoSpacing.md),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(padding: EdgeInsets.only(top: 1), child: DovoIcon(DovoIcons.info, size: 16, color: DovoColors.textSecondary)),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(child: Text(note, key: const ValueKey('export-background-copy'), style: DovoFlowText.caption.copyWith(color: DovoColors.textSecondary))),
            ],
          ),
          for (final w in state.warnings)
            if (w.code != 'backgroundPauses' && !exportBlockingWarnings.contains(w.code))
              Padding(
                padding: const EdgeInsets.only(top: DovoSpacing.xs),
                child: Text(ExportStrings.warning(w.code), style: DovoFlowText.caption),
              ),
        ],
      ),
    );
  }
}

/// Cancelling.
class ExportCancellingView extends StatelessWidget {
  /// Creates the view.
  const ExportCancellingView({super.key});

  @override
  Widget build(BuildContext context) => const Column(
        key: ValueKey('export-cancelling'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [ExportStatusHeader(spinner: true, title: ExportStrings.cancelling)],
      );
}

/// Interrupted: resume or start again (D-22).
class ExportInterruptedView extends StatelessWidget {
  /// Creates the view.
  const ExportInterruptedView({super.key, required this.state, required this.controller, required this.onClose});

  /// The state.
  final ExportUiInterrupted state;

  /// The controller.
  final ExportController controller;

  /// Closes the sheet.
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => DovoSheetBody(
        key: const ValueKey('export-interrupted'),
        actions: [
          DovoButtonBar(children: [
            DovoButton.secondary(key: const ValueKey('export-interrupted-close'), label: ExportStrings.close, onPressed: onClose),
            if (state.canResume)
              DovoButton.primary(key: const ValueKey('export-resume'), label: ExportStrings.resume, icon: DovoIcons.play, onPressed: controller.resume)
            else
              DovoButton.primary(key: const ValueKey('export-start-again'), label: ExportStrings.startAgain, onPressed: controller.startAgain),
          ]),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExportStatusHeader(
              icon: DovoIcons.pause,
              color: DovoColors.warning,
              title: ExportStrings.interruptedTitle,
              detail: state.canResume ? ExportStrings.interruptedCanResume(state.doneFraction) : ExportStrings.interruptedStartAgain,
            ),
          ],
        ),
      );
}

/// Completed: where it went, what to do next.
class ExportCompletedView extends StatelessWidget {
  /// Creates the view.
  const ExportCompletedView({super.key, required this.state, required this.controller, required this.platform, required this.onDone});

  /// The state.
  final ExportUiCompleted state;

  /// The controller.
  final ExportController controller;

  /// The theme platform.
  final TargetPlatform platform;

  /// Done pressed.
  final VoidCallback onDone;

  String get _title {
    switch (state.handoff) {
      case ExportHandoffStatus.pending:
        return ExportStrings.saving(platform, toLibrary: state.destination == ExportDestination.photos);
      case ExportHandoffStatus.saved:
        return switch (state.destination) {
          ExportDestination.photos => ExportStrings.savedToLibrary(platform),
          ExportDestination.files => ExportStrings.savedToFiles,
          ExportDestination.share => ExportStrings.shared,
        };
      case ExportHandoffStatus.notSaved || ExportHandoffStatus.denied || ExportHandoffStatus.failed:
        return ExportStrings.exportReady;
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = state.handoff == ExportHandoffStatus.saved;
    final failure = state.handoffFailure;
    final failureMessage = failure == null ? null : editorFailureMessage(failure);
    final duration = Duration(microseconds: state.result.duration);
    final busy = state.busy;
    return DovoSheetBody(
      key: const ValueKey('export-completed'),
      actions: [
        DovoButtonBar(children: [
          if (!state.savedToLibrary)
            DovoButton.secondary(
              key: const ValueKey('export-save-library'),
              label: ExportStrings.saveToLibraryButton(platform),
              icon: DovoIcons.photos,
              onPressed: busy ? null : controller.saveToLibrary,
            ),
          DovoButton.secondary(
            key: const ValueKey('export-save-files'),
            label: ExportStrings.saveToFilesButton,
            icon: DovoIcons.folder,
            onPressed: busy ? null : controller.saveToFiles,
          ),
          DovoButton.secondary(
            key: const ValueKey('export-share'),
            label: ExportStrings.shareButton,
            icon: DovoIcons.share,
            onPressed: busy ? null : controller.share,
          ),
          if (controller.canPlay && state.playablePath != null)
            DovoButton.secondary(
              key: const ValueKey('export-play'),
              label: ExportStrings.play,
              icon: DovoIcons.play,
              onPressed: busy ? null : controller.play,
            ),
          DovoButton.primary(key: const ValueKey('export-done'), label: ExportStrings.done, onPressed: busy ? null : onDone),
        ]),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExportStatusHeader(
            icon: saved ? DovoIcons.checkCircle : DovoIcons.video,
            color: saved ? DovoColors.success : DovoColors.primaryLight,
            spinner: state.handoff == ExportHandoffStatus.pending,
            title: _title,
            detail: ExportStrings.fileInfo(state.result.bytes, _clock(duration)),
          ),
          if (state.handoff == ExportHandoffStatus.notSaved) ...[
            const SizedBox(height: DovoSpacing.sm),
            Text(ExportStrings.notSavedYet, key: const ValueKey('export-not-saved'), style: DovoFlowText.secondary),
          ],
          if (failureMessage != null) ...[
            const SizedBox(height: DovoSpacing.sm),
            Text(failureMessage.title, key: const ValueKey('export-handoff-failure'), style: DovoFlowText.body),
            if (failureMessage.detail != null) Text(failureMessage.detail!, style: DovoFlowText.caption.copyWith(color: DovoColors.textSecondary)),
          ],
          if (state.keptCopyName != null) ...[
            const SizedBox(height: DovoSpacing.sm),
            _InfoLine(icon: DovoIcons.check, text: ExportStrings.keptCopy(state.keptCopyName!), key: const ValueKey('export-kept-copy')),
          ],
          if (state.keepCopyFailed) ...[
            const SizedBox(height: DovoSpacing.sm),
            const _InfoLine(icon: DovoIcons.info, text: ExportStrings.keepCopyFailed, key: ValueKey('export-keep-copy-failed')),
          ],
          if (state.sideFiles.isNotEmpty) ...[
            const SizedBox(height: DovoSpacing.md),
            Text(ExportStrings.captionFiles, style: DovoFlowText.section),
            const SizedBox(height: DovoSpacing.xs),
            for (final (i, f) in state.sideFiles.indexed)
              Padding(
                padding: const EdgeInsets.only(top: DovoSpacing.xs),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: DovoButton.secondary(
                    key: ValueKey('export-side-file-$i'),
                    label: f.saved ? ExportStrings.savedToFiles : ExportStrings.saveCaptionFile(f.name),
                    icon: f.saved ? DovoIcons.check : DovoIcons.subtitles,
                    size: DovoButtonSize.sm,
                    onPressed: busy || f.saved ? null : () => controller.saveSideFile(i),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 16, color: DovoColors.textSecondary)),
          const SizedBox(width: DovoSpacing.sm),
          Expanded(child: Text(text, style: DovoFlowText.caption.copyWith(color: DovoColors.textSecondary))),
        ],
      );
}

/// Failed: the message with the fallback the failure kind calls for.
class ExportFailedView extends StatelessWidget {
  /// Creates the view.
  const ExportFailedView({super.key, required this.state, required this.controller});

  /// The state.
  final ExportUiFailed state;

  /// The controller.
  final ExportController controller;

  @override
  Widget build(BuildContext context) {
    final message = editorFailureMessage(state.failure);
    var retryIsPrimary = false;
    final primary = switch (message.action) {
      EditorMessageAction.exportH264 =>
        DovoButton.primary(key: const ValueKey('export-fallback-h264'), label: ExportStrings.exportH264, onPressed: controller.exportWithH264),
      EditorMessageAction.lowerResolution =>
        DovoButton.primary(key: const ValueKey('export-fallback-lower'), label: ExportStrings.lowerResolution, onPressed: controller.lowerResolution),
      EditorMessageAction.freeUpSpace when controller.canFreeUpSpace =>
        DovoButton.primary(key: const ValueKey('export-fallback-space'), label: ExportStrings.freeUpSpace, onPressed: controller.freeUpSpace),
      EditorMessageAction.openSettings when controller.canOpenSettings =>
        DovoButton.primary(key: const ValueKey('export-fallback-settings'), label: ExportStrings.openSettings, onPressed: controller.openSettings),
      _ => () {
          retryIsPrimary = true;
          return DovoButton.primary(key: const ValueKey('export-try-again'), label: ExportStrings.tryAgain, icon: DovoIcons.refresh, onPressed: controller.retry);
        }(),
    };
    // The fallbacks that leave the export as it is keep "Try again" next to them.
    final retryToo = !retryIsPrimary && (message.action == EditorMessageAction.freeUpSpace || message.action == EditorMessageAction.openSettings);
    return DovoSheetBody(
      key: const ValueKey('export-failed'),
      actions: [
        DovoButtonBar(children: [
          DovoButton.secondary(
            key: const ValueKey('export-copy-details'),
            label: ExportStrings.copyDetails,
            icon: DovoIcons.copy,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: state.details));
              if (context.mounted) DovoToast.show(context, ExportStrings.detailsCopied);
            },
          ),
          DovoButton.secondary(key: const ValueKey('export-back-to-settings'), label: ExportStrings.backToSettings, onPressed: controller.backToSetup),
          if (retryToo)
            DovoButton.secondary(key: const ValueKey('export-try-again'), label: ExportStrings.tryAgain, onPressed: controller.retry),
          primary,
        ]),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExportStatusHeader(icon: DovoIcons.error, color: DovoColors.errorLight, title: message.title, detail: message.detail),
        ],
      ),
    );
  }
}

/// A one-shot card for an export that finished while Dovo was away (D-39).
class ExportFinishedAwayView extends StatelessWidget {
  /// Creates the view.
  const ExportFinishedAwayView({super.key, required this.state, required this.controller, required this.platform, required this.onDone});

  /// The state.
  final ExportUiFinishedAway state;

  /// The controller.
  final ExportController controller;

  /// The theme platform.
  final TargetPlatform platform;

  /// Done pressed.
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final hasFile = state.result != null;
    final busy = state.busy;
    return DovoSheetBody(
      key: const ValueKey('export-finished-away'),
      actions: [
        DovoButtonBar(children: [
          if (hasFile) ...[
            DovoButton.destructive(
              key: const ValueKey('export-finished-delete'),
              label: ExportStrings.deleteExport,
              icon: DovoIcons.delete,
              onPressed: busy ? null : () async {
                await controller.deleteFinished();
                onDone();
              },
            ),
            DovoButton.secondary(
              key: const ValueKey('export-finished-files'),
              label: ExportStrings.saveToFilesButton,
              icon: DovoIcons.folder,
              onPressed: busy ? null : controller.saveFinishedToFiles,
            ),
            DovoButton.secondary(
              key: const ValueKey('export-finished-share'),
              label: ExportStrings.shareButton,
              icon: DovoIcons.share,
              onPressed: busy ? null : controller.shareFinished,
            ),
          ],
          DovoButton.primary(key: const ValueKey('export-finished-done'), label: ExportStrings.done, onPressed: busy ? null : onDone),
        ]),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExportStatusHeader(
            icon: DovoIcons.checkCircle,
            color: DovoColors.success,
            title: ExportStrings.finishedTitle,
            detail: [
              if (state.savedToGallery) ExportStrings.finishedSaved(platform),
              if (hasFile) ExportStrings.finishedKept,
            ].join(' '),
          ),
          if (state.failed) ...[
            const SizedBox(height: DovoSpacing.sm),
            Text(editorFailureMessage(const ExportFailed(ExportFailureKind.destinationDenied)).title, style: DovoFlowText.body),
          ],
        ],
      ),
    );
  }
}
