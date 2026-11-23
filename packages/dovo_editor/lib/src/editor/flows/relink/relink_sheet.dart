// OWNER: UX-40
//
// The Missing media sheet (ux.md §13.2): `showRelinkSheet` opens a `showDovoSheet(title: 'Missing
// media')` over [RelinkSheet].
//
// * One [RelinkRowTile] per offline file: type icon, original name, kind · length · size, the last
//   known folder, "Used in 3 clips" and what is wrong. Actions: Locate… (Photos or Files),
//   "Use updated file" (changed files), "Find in same folder" (after a path pick), and a menu with
//   Remove clips that use it / Replace with other media….
// * A picked file is validated at once: a match shows ready, a different length asks "Use it
//   anyway?", the wrong kind or an unreadable file says why.
// * "Relink several": one multi-pick, then a confirm list of matched pairs (each can be switched
//   off), the picks that matched nothing and what stays missing.
// * Nothing changes the project until the primary button ("Relink 3 files"): every staged file is
//   relinked as ONE history entry.

import 'dart:async';

import 'package:material_ui/material_ui.dart' show Theme;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_editor_core/model.dart' show MediaAsset, MediaKind, PickedMedia, ProjectId;
import 'package:dovo_editor_core/store.dart' show MediaAvailability, RelinkCheck, RelinkDurationMismatch, RelinkMatch, RelinkUnsupported;
import 'package:dovo_editor_engine_api/dovo_editor_engine_api.dart' show MediaPickSource;
import 'package:dovo_features/storage.dart' show formatDataSize;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../app/editor_messages.dart' show EditorMessage;
import '../../../app/editor_providers.dart';
import '../../../app/strings/relink_strings.dart';
import 'relink_controller.dart';

/// Shows the Missing media sheet for [projectId].
Future<void> showRelinkSheet(BuildContext context, {required ProjectId projectId}) => showDovoSheet<void>(
      context,
      title: RelinkStrings.sheetTitle,
      builder: (context) => RelinkSheet(projectId: projectId),
    );

/// Missing media and relink choices (ux.md §13.2).
class RelinkSheet extends ConsumerWidget {
  /// Creates the sheet content for [projectId].
  const RelinkSheet({super.key, required this.projectId});

  /// The open project.
  final ProjectId projectId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = relinkControllerProvider(projectId);
    ref.listen<int>(provider.select((s) => s.applies), (previous, next) {
      if (next > (previous ?? 0)) {
        DovoToast.show(
          context,
          RelinkStrings.relinkedToast(ref.read(provider).lastRelinked),
          icon: DovoIcons.checkCircle,
          kind: DovoToastKind.success,
        );
      }
    });
    final state = ref.watch(provider);
    final controller = ref.read(provider.notifier);
    return switch (state.stage) {
      RelinkStage.matching => const _Working(label: RelinkStrings.matching),
      RelinkStage.applying => const _Working(label: RelinkStrings.relinking),
      RelinkStage.confirm => _ConfirmView(state: state, controller: controller),
      RelinkStage.list => _ListView(state: state, controller: controller),
    };
  }
}

class _Working extends StatelessWidget {
  const _Working({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xl),
          child: Column(
            key: const ValueKey('relink-working'),
            mainAxisSize: MainAxisSize.min,
            children: [
              DovoSpinner(semanticLabel: label),
              const SizedBox(height: DovoSpacing.md),
              Text(label, textAlign: TextAlign.center, style: DovoTextStyles.bodySecondary),
            ],
          ),
        ),
      );
}

// =================================================================================================
// The list
// =================================================================================================

class _ListView extends StatelessWidget {
  const _ListView({required this.state, required this.controller});

  final RelinkState state;
  final RelinkController controller;

  @override
  Widget build(BuildContext context) {
    final platform = Theme.of(context).platform;
    final rows = state.rows;
    final ready = state.readyCount;
    final failure = state.failure;
    final note = state.note;
    return Column(
      key: const ValueKey('relink-sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!state.checked)
          const _Working(label: RelinkStrings.checking)
        else if (rows.isEmpty)
          const _AllGood()
        else ...[
          Text(RelinkStrings.sheetIntro, style: DovoTextStyles.bodySecondary),
          const SizedBox(height: DovoSpacing.md),
          if (failure != null) ...[
            _Message(message: failure, color: DovoColors.errorLight, icon: DovoIcons.error, onDismiss: controller.dismissFailure),
            const SizedBox(height: DovoSpacing.sm),
          ],
          if (note != null) ...[
            _Line(text: note, color: DovoColors.textSecondary, icon: DovoIcons.info),
            const SizedBox(height: DovoSpacing.sm),
          ],
          for (final row in rows) ...[
            RelinkRowTile(key: ValueKey('relink-row-${row.asset.id.value}'), row: row, controller: controller, platform: platform, busy: state.busy),
            const SizedBox(height: DovoSpacing.sm),
          ],
          const SizedBox(height: DovoSpacing.xs),
          _SeveralCard(controller: controller, platform: platform, busy: state.busy),
        ],
        const SizedBox(height: DovoSpacing.lg),
        DovoButtonBar(
          children: [
            DovoButton.secondary(
              key: const ValueKey('relink-close'),
              label: rows.isEmpty && state.checked ? RelinkStrings.done : RelinkStrings.close,
              onPressed: () => Navigator.of(context).maybePop(),
            ),
            if (rows.isNotEmpty)
              DovoButton.primary(
                key: const ValueKey('relink-apply'),
                label: RelinkStrings.relinkFiles(ready == 0 ? rows.length : ready),
                icon: DovoIcons.link,
                onPressed: ready == 0 || state.busy ? null : () => unawaited(controller.apply()),
              ),
          ],
        ),
      ],
    );
  }
}

class _AllGood extends StatelessWidget {
  const _AllGood();

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: Row(
          key: const ValueKey('relink-all-good'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const DovoIconTile(DovoIcons.checkCircle, color: DovoColors.success, size: 40),
            const SizedBox(width: DovoSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(RelinkStrings.allGoodTitle, style: DovoTextStyles.headline.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(RelinkStrings.allGoodMessage, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35)),
                ],
              ),
            ),
          ],
        ),
      );
}

/// A message with an icon (failure line of the sheet).
class _Message extends StatelessWidget {
  const _Message({required this.message, required this.color, required this.icon, this.onDismiss});

  final EditorMessage message;
  final Color color;
  final IconData icon;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: DovoSurface(
          color: DovoColors.surface,
          padding: const EdgeInsets.all(DovoSpacing.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DovoIcon(icon, size: 18, color: color),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(message.title, style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600)),
                    if (message.detail != null) ...[
                      const SizedBox(height: 2),
                      Text(message.detail!, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35)),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      );
}

/// One line of text with a small icon.
class _Line extends StatelessWidget {
  const _Line({required this.text, required this.color, required this.icon});

  final String text;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        container: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 16, color: color)),
            const SizedBox(width: DovoSpacing.sm),
            Expanded(child: Text(text, style: DovoTextStyles.caption.copyWith(color: color, height: 1.35))),
          ],
        ),
      );
}

// =================================================================================================
// One row
// =================================================================================================

/// The icon of a media kind.
IconData relinkKindIcon(MediaKind kind) => switch (kind) {
      MediaKind.video => DovoIcons.video,
      MediaKind.image || MediaKind.still => DovoIcons.photo,
      MediaKind.audio || MediaKind.recording => DovoIcons.audio,
      MediaKind.lut => DovoIcons.palette,
    };

/// Whether the system photo picker can offer [kind] (videos and photos only).
bool relinkSupportsPhotos(MediaKind kind) => kind == MediaKind.video || kind == MediaKind.image || kind == MediaKind.still;

/// One offline file with its staged replacement and actions (ux.md §13.2).
class RelinkRowTile extends StatelessWidget {
  /// Creates the row.
  const RelinkRowTile({super.key, required this.row, required this.controller, required this.platform, this.busy = false});

  /// The row.
  final RelinkRow row;

  /// The flow.
  final RelinkController controller;

  /// The platform (Photos or Gallery wording).
  final TargetPlatform platform;

  /// Whether another action is running.
  final bool busy;

  MediaAsset get _asset => row.asset;

  (String, Color, IconData) _status() {
    switch (row.phase) {
      case RelinkRowPhase.needsFile:
        return switch (row.availability) {
          MediaAvailability.accessLost => (RelinkStrings.statusAccessLost, DovoColors.errorLight, DovoIcons.lock),
          MediaAvailability.changed => (RelinkStrings.statusChanged, DovoColors.warning, DovoIcons.edit),
          _ => (RelinkStrings.statusMissing, DovoColors.warning, DovoIcons.linkOff),
        };
      case RelinkRowPhase.checking:
        return (RelinkStrings.checkingFile, DovoColors.textSecondary, DovoIcons.pending);
      case RelinkRowPhase.ready:
        final check = row.check;
        final exact = check is RelinkMatch && check.exactFingerprint;
        return (exact ? RelinkStrings.matchesExactly : RelinkStrings.matches, DovoColors.success, DovoIcons.checkCircle);
      case RelinkRowPhase.confirm:
        final check = row.check;
        if (row.accepted) return (RelinkStrings.durationAccepted, DovoColors.warning, DovoIcons.checkCircle);
        return check is RelinkDurationMismatch
            ? (RelinkStrings.durationQuestion(check.expectedUs, check.actualUs), DovoColors.warning, DovoIcons.help)
            : (RelinkStrings.matches, DovoColors.success, DovoIcons.checkCircle);
      case RelinkRowPhase.rejected:
        return (row.message ?? RelinkStrings.unsupported('io'), DovoColors.errorLight, DovoIcons.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final (status, statusColor, statusIcon) = _status();
    final asset = _asset;
    final folder = lastKnownFolderOf(asset);
    final size = asset.fingerprint.sizeBytes > 0 ? formatDataSize(asset.fingerprint.sizeBytes) : null;
    final details = RelinkStrings.details(kind: asset.kind, duration: asset.probe.duration, size: size);
    final pick = row.pick;
    final checking = row.phase == RelinkRowPhase.checking;
    final locateLabel = pick == null ? RelinkStrings.locate : RelinkStrings.locateAgain;
    final canMenu = row.usedClips > 0;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '${asset.displayName}. $status',
      child: DovoSurface(
        color: DovoColors.surface,
        padding: const EdgeInsets.all(DovoSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(child: DovoIconTile(relinkKindIcon(asset.kind), color: DovoColors.warning, size: 36)),
                const SizedBox(width: DovoSpacing.md),
                Expanded(
                  child: ExcludeSemantics(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          RelinkStrings.middleEllipsis(asset.displayName, max: 48),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(details, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary)),
                        if (folder != null)
                          Text(
                            RelinkStrings.lastSeenIn(RelinkStrings.middleEllipsis(folder, max: 32)),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: DovoTextStyles.caption.copyWith(color: DovoColors.textMuted),
                          ),
                        Text(RelinkStrings.usedIn(row.usedClips), style: DovoTextStyles.caption.copyWith(color: DovoColors.textMuted)),
                      ],
                    ),
                  ),
                ),
                if (pick != null && !checking)
                  DovoIconButton(
                    key: ValueKey('relink-clear-${asset.id.value}'),
                    icon: DovoIcons.close,
                    size: 32,
                    iconSize: 16,
                    tooltip: RelinkStrings.clearPick,
                    semanticLabel: RelinkStrings.clearPick,
                    onPressed: busy ? null : () => controller.clear(asset.id),
                  ),
              ],
            ),
            const SizedBox(height: DovoSpacing.sm),
            Row(
              key: ValueKey('relink-status-${asset.id.value}'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(statusIcon, size: 16, color: statusColor)),
                const SizedBox(width: DovoSpacing.sm),
                Expanded(child: Text(status, style: DovoTextStyles.caption.copyWith(color: statusColor, height: 1.35))),
              ],
            ),
            if (pick != null && row.phase != RelinkRowPhase.needsFile) ...[
              const SizedBox(height: 2),
              Padding(
                padding: const EdgeInsets.only(left: 24),
                child: Text(
                  RelinkStrings.middleEllipsis(pick.displayName, max: 40),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DovoTextStyles.caption.copyWith(color: DovoColors.textMuted),
                ),
              ),
            ],
            if (checking) ...[
              const SizedBox(height: DovoSpacing.sm),
              const DovoProgressBar(height: 4),
            ],
            const SizedBox(height: DovoSpacing.sm),
            Wrap(
              spacing: DovoSpacing.sm,
              runSpacing: DovoSpacing.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (row.phase == RelinkRowPhase.confirm && !row.accepted)
                  DovoButton.tonal(
                    key: ValueKey('relink-accept-${asset.id.value}'),
                    label: RelinkStrings.useAnyway,
                    size: DovoButtonSize.sm,
                    onPressed: busy ? null : () => controller.acceptMismatch(asset.id),
                  ),
                if (!checking) _locate(locateLabel),
                if (pick == null && controller.canUseUpdated(row))
                  DovoButton.secondary(
                    key: ValueKey('relink-updated-${asset.id.value}'),
                    label: RelinkStrings.useUpdated,
                    icon: DovoIcons.refresh,
                    size: DovoButtonSize.sm,
                    onPressed: busy ? null : () => unawaited(controller.useUpdatedFile(asset.id)),
                  ),
                if (row.hasPathPick && (row.phase == RelinkRowPhase.ready || row.phase == RelinkRowPhase.confirm))
                  DovoButton.secondary(
                    key: ValueKey('relink-folder-${asset.id.value}'),
                    label: RelinkStrings.findInFolder,
                    icon: DovoIcons.folderOpen,
                    size: DovoButtonSize.sm,
                    onPressed: busy ? null : () => unawaited(controller.findInSameFolder(asset.id)),
                  ),
                if (canMenu && !checking) _moreMenu(context),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<DovoMenuEntry> _sourceEntries(void Function(MediaPickSource source) pick) => [
        if (relinkSupportsPhotos(_asset.kind))
          DovoMenuItem(
            label: RelinkStrings.fromPhotos(platform),
            icon: DovoIcons.photos,
            onTap: () => pick(MediaPickSource.photos),
          ),
        DovoMenuItem(label: RelinkStrings.fromFiles, icon: DovoIcons.folderOpen, onTap: () => pick(MediaPickSource.files)),
      ];

  Widget _locate(String label) {
    final id = _asset.id;
    if (!relinkSupportsPhotos(_asset.kind)) {
      return DovoButton.secondary(
        key: ValueKey('relink-locate-${id.value}'),
        label: label,
        icon: DovoIcons.search,
        size: DovoButtonSize.sm,
        onPressed: busy ? null : () => unawaited(controller.locate(id, MediaPickSource.files)),
      );
    }
    return DovoMenuAnchor(
      entries: _sourceEntries((source) => unawaited(controller.locate(id, source))),
      builder: (context, open, isOpen) => DovoButton.secondary(
        key: ValueKey('relink-locate-${id.value}'),
        label: label,
        icon: DovoIcons.search,
        size: DovoButtonSize.sm,
        onPressed: busy ? null : open,
      ),
    );
  }

  Widget _moreMenu(BuildContext context) {
    final id = _asset.id;
    final entries = <DovoMenuEntry>[
      const DovoMenuHeader(RelinkStrings.replaceWith),
      ..._sourceEntries((source) => unawaited(_replace(context, source))),
      const DovoMenuDivider(),
      DovoMenuItem(
        label: RelinkStrings.removeClips,
        icon: DovoIcons.delete,
        destructive: true,
        onTap: () => unawaited(_remove(context)),
      ),
    ];
    return DovoMenuIconTrigger(
      key: ValueKey('relink-more-${id.value}'),
      icon: DovoIcons.more,
      entries: entries,
      enabled: !busy,
      size: 36,
      iconSize: 18,
      menuWidth: 240,
      tooltip: RelinkStrings.moreActions,
      semanticLabel: RelinkStrings.moreActions,
    );
  }

  Future<void> _remove(BuildContext context) async {
    final clips = row.usedClips;
    final ok = await showDovoConfirm(
      context,
      title: RelinkStrings.removeClipsTitle(clips),
      message: RelinkStrings.removeClipsMessage,
      confirmLabel: RelinkStrings.removeClipsConfirm,
      destructive: true,
      icon: DovoIcons.delete,
    );
    if (!ok || !context.mounted) return;
    final removed = controller.removeClips(_asset.id);
    if (removed > 0 && context.mounted) {
      DovoToast.show(context, RelinkStrings.removedClips(removed), icon: DovoIcons.delete);
    }
  }

  Future<void> _replace(BuildContext context, MediaPickSource source) async {
    final replaced = await controller.replaceWith(_asset.id, source);
    if (replaced > 0 && context.mounted) {
      DovoToast.show(context, RelinkStrings.replacedClips(replaced), icon: DovoIcons.fileReplace, kind: DovoToastKind.success);
    }
  }
}

// =================================================================================================
// Relink several
// =================================================================================================

class _SeveralCard extends StatelessWidget {
  const _SeveralCard({required this.controller, required this.platform, required this.busy});

  final RelinkController controller;
  final TargetPlatform platform;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return DovoSurface(
      key: const ValueKey('relink-several'),
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ExcludeSemantics(child: DovoIconTile(DovoIcons.ai, size: 36)),
              const SizedBox(width: DovoSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(RelinkStrings.relinkSeveral, style: DovoTextStyles.body.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(RelinkStrings.relinkSeveralHint, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.sm),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DovoMenuAnchor(
              entries: [
                DovoMenuItem(
                  label: RelinkStrings.fromPhotos(platform),
                  icon: DovoIcons.photos,
                  onTap: () => unawaited(controller.relinkSeveral(MediaPickSource.photos)),
                ),
                DovoMenuItem(
                  label: RelinkStrings.fromFiles,
                  icon: DovoIcons.folderOpen,
                  onTap: () => unawaited(controller.relinkSeveral(MediaPickSource.files)),
                ),
              ],
              builder: (context, open, isOpen) => DovoButton.secondary(
                key: const ValueKey('relink-several-button'),
                label: RelinkStrings.relinkSeveral,
                icon: DovoIcons.photos,
                size: DovoButtonSize.sm,
                onPressed: busy ? null : open,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConfirmView extends StatelessWidget {
  const _ConfirmView({required this.state, required this.controller});

  final RelinkState state;
  final RelinkController controller;

  @override
  Widget build(BuildContext context) {
    final plan = state.several!;
    final kept = plan.relinkCount;
    final keptIds = {for (final m in plan.matches) if (m.included) m.asset.id};
    final located = [for (final r in state.rows) if (plan.alreadyStaged.contains(r.asset.id) && !keptIds.contains(r.asset.id)) r];
    return Column(
      key: const ValueKey('relink-confirm'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          liveRegion: true,
          child: Text(RelinkStrings.confirmTitle, style: DovoTextStyles.headline.copyWith(fontWeight: FontWeight.w600)),
        ),
        const SizedBox(height: 2),
        Text(
          plan.matches.isEmpty ? RelinkStrings.nothingMatched : RelinkStrings.matched(plan.matches.length, plan.picked),
          key: const ValueKey('relink-confirm-summary'),
          style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.35),
        ),
        if (plan.matches.isNotEmpty) ...[
          const DovoSectionHeader(RelinkStrings.matchedHeader),
          DovoSurface(
            color: DovoColors.surface,
            padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, m) in plan.matches.indexed)
                  _MatchRow(key: ValueKey('relink-match-$i'), entry: m, onChanged: (v) => controller.setMatchIncluded(i, v)),
              ],
            ),
          ),
        ],
        if (plan.unmatchedPicks.isNotEmpty) ...[
          const DovoSectionHeader(RelinkStrings.unassignedPicksHeader),
          DovoSurface(
            key: const ValueKey('relink-unmatched'),
            color: DovoColors.surface,
            padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final p in plan.unmatchedPicks) _UnmatchedRow(pick: p.pick, check: p.check)],
            ),
          ),
        ],
        if (located.isNotEmpty) ...[
          const DovoSectionHeader(RelinkStrings.alreadyLocatedHeader),
          DovoSurface(
            key: const ValueKey('relink-already-located'),
            color: DovoColors.surface,
            padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final r in located)
                  _NameRow(icon: relinkKindIcon(r.asset.kind), color: DovoColors.success, title: r.asset.displayName, subtitle: RelinkStrings.alreadyLocated),
              ],
            ),
          ),
        ],
        if (plan.stillMissing.isNotEmpty) ...[
          const DovoSectionHeader(RelinkStrings.stillMissingHeader),
          DovoSurface(
            key: const ValueKey('relink-still-missing'),
            color: DovoColors.surface,
            padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final a in plan.stillMissing)
                  _NameRow(icon: relinkKindIcon(a.kind), color: DovoColors.warning, title: a.displayName, subtitle: RelinkStrings.statusMissing),
              ],
            ),
          ),
        ],
        const SizedBox(height: DovoSpacing.lg),
        DovoButtonBar(
          children: [
            DovoButton.secondary(key: const ValueKey('relink-confirm-back'), label: RelinkStrings.back, onPressed: controller.cancelSeveral),
            if (plan.matches.isNotEmpty)
              DovoButton.primary(
                key: const ValueKey('relink-confirm-apply'),
                label: RelinkStrings.confirmRelink(kept),
                icon: DovoIcons.link,
                onPressed: kept == 0 || state.busy ? null : () => unawaited(controller.confirmSeveral()),
              ),
          ],
        ),
      ],
    );
  }
}

class _MatchRow extends StatelessWidget {
  const _MatchRow({super.key, required this.entry, required this.onChanged});

  final RelinkMatchEntry entry;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final pick = entry.proposal.pick;
    return Semantics(
      container: true,
      label: RelinkStrings.includeMatch(pick.displayName, entry.asset.displayName),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: DovoSpacing.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: _NameRow(
                  icon: relinkKindIcon(entry.asset.kind),
                  color: entry.included ? DovoColors.success : DovoColors.textMuted,
                  title: pick.displayName,
                  subtitle: RelinkStrings.replacesName(entry.asset.displayName),
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            const SizedBox(width: DovoSpacing.sm),
            DovoSwitch(value: entry.included, onChanged: onChanged, semanticLabel: RelinkStrings.includeMatch(pick.displayName, entry.asset.displayName)),
          ],
        ),
      ),
    );
  }
}

class _UnmatchedRow extends StatelessWidget {
  const _UnmatchedRow({required this.pick, required this.check});

  final PickedMedia pick;
  final RelinkCheck check;

  @override
  Widget build(BuildContext context) {
    final text = switch (check) {
      RelinkUnsupported(:final reason) => RelinkStrings.unsupported(reason),
      _ => RelinkStrings.notMatched,
    };
    return _NameRow(icon: DovoIcons.help, color: DovoColors.textMuted, title: pick.displayName, subtitle: text);
  }
}

class _NameRow extends StatelessWidget {
  const _NameRow({required this.icon, required this.color, required this.title, required this.subtitle, this.padding});

  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) => Padding(
        padding: padding ?? const EdgeInsets.symmetric(vertical: DovoSpacing.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 18, color: color)),
            const SizedBox(width: DovoSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(RelinkStrings.middleEllipsis(title, max: 48), maxLines: 2, overflow: TextOverflow.ellipsis, style: DovoTextStyles.body),
                  Text(subtitle, style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary, height: 1.3)),
                ],
              ),
            ),
          ],
        ),
      );
}
