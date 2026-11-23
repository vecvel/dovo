// OWNER: UX-40
//
// The recovery banner on the Projects screen (ux.md §13.3, §5.1): shown above the list when
// projects closed before their last changes were saved (`ProjectsState.recoverable`). Each project
// gets Restore and Discard.
//
// * Restore promotes the journal (`ProjectsController.restore`; the project is closed again) and
//   toasts that the project can be opened from the list; the card's "Unsaved changes" badge goes.
// * Discard asks first: the unsaved changes are deleted and the last saved version stays.
// * Failures say so and change nothing.
//
// Several projects are laid out as a wrapping grid of equal-height cards ([recoveryColumns]); with
// more than [recoveryCollapsedCount] only the first ones show until "Show all (N)".

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_editor_core/model.dart' show ProjectId;
import 'package:dovo_editor_core/store.dart' show RecoverableSession;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../app/strings/relink_strings.dart';
import 'projects_controller.dart';

/// Offers to restore projects that closed unexpectedly (ux.md §13.3).
class RecoveryBanner extends ConsumerStatefulWidget {
  /// Creates the banner. [onRestored] is called with the project after a successful restore (the
  /// screen may open it).
  const RecoveryBanner({super.key, this.onRestored});

  /// Called after a project was restored.
  final ValueChanged<ProjectId>? onRestored;

  @override
  ConsumerState<RecoveryBanner> createState() => _RecoveryBannerState();
}

class _RecoveryBannerState extends ConsumerState<RecoveryBanner> {
  final Set<ProjectId> _working = {};
  bool _expanded = false;

  Future<void> _restore(RecoverableSession session) async {
    if (_working.contains(session.projectId)) return;
    setState(() => _working.add(session.projectId));
    try {
      final id = await ref.read(projectsControllerProvider.notifier).restore(session);
      if (!mounted) return;
      DovoToast.show(context, RelinkStrings.restoredProject(session.projectName), icon: DovoIcons.recovery, kind: DovoToastKind.success);
      widget.onRestored?.call(id);
    } on Object catch (e) {
      if (e is Error) rethrow;
      if (mounted) DovoToast.show(context, RelinkStrings.recoveryActionFailed, icon: DovoIcons.error, kind: DovoToastKind.error);
    } finally {
      if (mounted) setState(() => _working.remove(session.projectId));
    }
  }

  Future<void> _discard(RecoverableSession session) async {
    if (_working.contains(session.projectId)) return;
    final ok = await showDovoConfirm(
      context,
      title: RelinkStrings.discardTitle(session.projectName),
      message: RelinkStrings.discardMessage,
      confirmLabel: RelinkStrings.discardConfirm,
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok || !mounted) return;
    setState(() => _working.add(session.projectId));
    try {
      await ref.read(projectsControllerProvider.notifier).discard(session);
      if (!mounted) return;
      DovoToast.show(context, RelinkStrings.discardedProject(session.projectName), icon: DovoIcons.delete);
    } on Object catch (e) {
      if (e is Error) rethrow;
      if (mounted) DovoToast.show(context, RelinkStrings.recoveryActionFailed, icon: DovoIcons.error, kind: DovoToastKind.error);
    } finally {
      if (mounted) setState(() => _working.remove(session.projectId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessions = ref.watch(projectsControllerProvider.select((s) => s.recoverable));
    if (sessions.isEmpty) return const SizedBox.shrink();
    final now = ref.watch(projectsClockProvider)();
    final one = sessions.length == 1;
    final title = one ? RelinkStrings.bannerTitleOne : RelinkStrings.bannerTitleMany(sessions.length);
    final first = sessions.first;
    final message = one ? RelinkStrings.bannerOne(first.projectName, RelinkStrings.when(first.journalSavedAt, now)) : RelinkStrings.bannerMany;
    final collapsible = sessions.length > recoveryCollapsedCount;
    final shown = collapsible && !_expanded ? sessions.take(recoveryCollapsedCount).toList() : sessions;
    Widget item(RecoverableSession session) => _SessionCard(
          key: ValueKey('recovery-${session.projectId.value}'),
          session: session,
          now: now,
          showName: !one,
          working: _working.contains(session.projectId),
          onRestore: () => unawaited(_restore(session)),
          onDiscard: () => unawaited(_discard(session)),
        );
    return Semantics(
      container: true,
      label: '$title. $message',
      explicitChildNodes: true,
      child: DovoSurface(
        key: const ValueKey('recovery-banner'),
        // The same dark card surface and hairline as the project cards: no warning outline; the
        // clock tile carries the warning colour.
        color: DovoColors.surface,
        padding: const EdgeInsets.all(DovoSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const ExcludeSemantics(child: DovoIconTile(DovoIcons.history, color: DovoColors.warning, size: 36)),
                const SizedBox(width: DovoSpacing.md),
                Expanded(
                  child: ExcludeSemantics(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600)),
                        const SizedBox(height: DovoSpacing.xxs),
                        Text(message, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: DovoSpacing.md),
            if (one)
              item(first)
            else
              LayoutBuilder(
                builder: (context, constraints) {
                  final columns = recoveryColumns(constraints.maxWidth);
                  return Column(
                    key: const ValueKey('recovery-grid'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var start = 0; start < shown.length; start += columns) ...[
                        if (start > 0) const SizedBox(height: recoveryGridGap),
                        IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = start; i < start + columns; i++) ...[
                                if (i > start) const SizedBox(width: recoveryGridGap),
                                Expanded(child: i < shown.length ? item(shown[i]) : const SizedBox.shrink()),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ],
                  );
                },
              ),
            if (collapsible) ...[
              const SizedBox(height: DovoSpacing.sm),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: DovoButton.ghost(
                  key: const ValueKey('recovery-show-all'),
                  label: _expanded ? RelinkStrings.bannerShowFewer : RelinkStrings.bannerShowAll(sessions.length),
                  size: DovoButtonSize.sm,
                  onPressed: () => setState(() => _expanded = !_expanded),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Recovery cards shown before "Show all" when there are more.
const int recoveryCollapsedCount = 4;

/// Minimum width of one recovery card in the grid.
const double recoveryCardMinWidth = 280;

/// Gap between recovery cards, both ways.
const double recoveryGridGap = DovoSpacing.md;

/// How many recovery cards fit side by side in [width] (at least one).
int recoveryColumns(double width) {
  if (!width.isFinite) return 1;
  return math.max(1, ((width + recoveryGridGap) / (recoveryCardMinWidth + recoveryGridGap)).floor());
}

/// One project's recovery card: name and time (several projects), Restore and Discard.
class _SessionCard extends StatelessWidget {
  const _SessionCard({super.key, required this.session, required this.now, required this.showName, required this.working, required this.onRestore, required this.onDiscard});

  final RecoverableSession session;
  final DateTime now;
  final bool showName;
  final bool working;
  final VoidCallback onRestore;
  final VoidCallback onDiscard;

  @override
  Widget build(BuildContext context) {
    final when = RelinkStrings.changesFrom(RelinkStrings.when(session.journalSavedAt, now));
    final buttons = Wrap(
      spacing: DovoSpacing.sm,
      runSpacing: DovoSpacing.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        DovoButton.primary(
          key: ValueKey('recovery-restore-${session.projectId.value}'),
          label: RelinkStrings.bannerRestore,
          icon: DovoIcons.recovery,
          size: DovoButtonSize.sm,
          semanticLabel: RelinkStrings.restoreSemantics(session.projectName),
          onPressed: working ? null : onRestore,
        ),
        DovoButton.secondary(
          key: ValueKey('recovery-discard-${session.projectId.value}'),
          label: RelinkStrings.bannerDiscard,
          size: DovoButtonSize.sm,
          semanticLabel: RelinkStrings.discardSemantics(session.projectName),
          onPressed: working ? null : onDiscard,
        ),
        if (working) const DovoSpinner(size: 18),
      ],
    );
    if (!showName) return buttons;
    return DovoSurface(
      color: DovoColors.surfaceElevated,
      borderColor: DovoColors.hairlineSubtle,
      borderRadius: DovoRadius.controlAll,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(session.projectName, style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: DovoSpacing.xxs),
          Text(when, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary)),
          const SizedBox(height: DovoSpacing.md),
          const Spacer(),
          buttons,
        ],
      ),
    );
  }
}
