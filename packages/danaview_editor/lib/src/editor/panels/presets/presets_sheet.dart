// OWNER: AIS-26
//
// The style presets sheet of a subtitle track (AI_STUDIO_PLAN §4.3 U17, D-62):
//
// * [showPresetsSheet]: "Built-in" (the five built-ins of D-62) and "My presets" (the app-level
//   user presets, [presetsControllerProvider]) as wrapping grids of [PresetTile]s, and "Save current
//   style as preset". Empty "My presets": "Save a track's style to reuse it in any project."
// * Tapping a tile (or its menu's Apply to track) applies the preset: one `ApplySubtitlePreset`, one
//   history entry. Rename…, Duplicate, Update with current style and Delete… (confirmed) change the
//   presets file only; tracks keep the values they copied.
// * The preset the track uses carries "In use", plus "Modified" when the track has diverged and
//   "Updated since applied" when the preset has a newer revision. A preset whose imported font is
//   missing shows a warning badge.
// * [PresetStyleRow]: the captions panel's Style section row (the track's preset, the "Modified"
//   chip and "Presets…"), shown with rich subtitles on.
// A locked track shows a notice and applies nothing. Names are never logged (rule 30).

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/presets_strings.dart';
import '../../editor_scope.dart';
import '../../state/edit_transaction.dart' show EditRejected;
import '../../state/presets_controller.dart';
import '../../text/font_library_controller.dart' show fontLibraryControllerProvider;
import 'preset_tile.dart';

export 'preset_tile.dart' show PresetsKeys;

/// The narrowest tile of the grids.
const double presetTileMinWidth = 150;

/// The gap between tiles.
const double presetTileGap = DanaviewSpacing.sm;

/// The column count and tile width of a grid [width] wide.
({int columns, double tileWidth}) presetGridOf(double width) {
  final columns = ((width + presetTileGap) / (presetTileMinWidth + presetTileGap)).floor().clamp(1, 8);
  final tileWidth = ((width - presetTileGap * (columns - 1)) / columns).floorToDouble();
  return (columns: columns, tileWidth: tileWidth < 1 ? width : tileWidth);
}

/// Opens the presets sheet of subtitle lane [track].
Future<void> showPresetsSheet(BuildContext context, {required ProjectId projectId, required TrackId track}) => showDanaviewSheet<void>(
      context,
      title: PresetsStrings.title,
      builder: (_) => EditorScope(projectId: projectId, child: PresetsSheet(track: track)),
    );

String? _nameError(String value) => normalizeSubtitlePresetName(value) == null ? PresetsStrings.nameInvalid : null;

String _messageOf(PresetOpStatus status, String done) => switch (status) {
      PresetOpStatus.done => done,
      PresetOpStatus.limitReached => PresetsStrings.limitReached,
      PresetOpStatus.readOnly => PresetsStrings.readOnly,
      PresetOpStatus.invalidName => PresetsStrings.nameInvalid,
      PresetOpStatus.unavailable => PresetsStrings.unavailable,
      PresetOpStatus.failed => PresetsStrings.failed,
    };

/// The content of [showPresetsSheet].
class PresetsSheet extends ConsumerStatefulWidget {
  /// Creates the sheet content.
  const PresetsSheet({super.key, required this.track});

  /// The subtitle lane.
  final TrackId track;

  @override
  ConsumerState<PresetsSheet> createState() => PresetsSheetState();
}

/// The state of [PresetsSheet] (tests call its actions).
class PresetsSheetState extends ConsumerState<PresetsSheet> {
  Track? _lane(EditProject? project) {
    for (final t in project?.tracks ?? const <Track>[]) {
      if (t.id == widget.track && t.kind == TrackKind.subtitle) return t;
    }
    return null;
  }

  SubtitleTrackData get _data => _lane(ref.read(editorControllerProvider(EditorScope.idOf(context))).project)?.subtitle ?? const SubtitleTrackData();

  PresetsController get _presets => ref.read(presetsControllerProvider.notifier);

  void _toast(String message, {DanaviewToastKind kind = DanaviewToastKind.info}) {
    if (mounted) DanaviewToast.show(context, message, kind: kind);
  }

  void _report(PresetOpResult result, String done) =>
      _toast(_messageOf(result.status, done), kind: result.status == PresetOpStatus.done ? DanaviewToastKind.success : DanaviewToastKind.error);

  /// Applies [preset] to the track (one history entry).
  void apply(SubtitlePreset preset) {
    final result = ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier).apply(applyPresetCommand(widget.track, preset));
    if (result is EditRejected) {
      _toast(PresetsStrings.applyFailed, kind: DanaviewToastKind.error);
    } else {
      _toast(PresetsStrings.applied, kind: DanaviewToastKind.success);
    }
  }

  /// Saves the track's current values as a new preset (asks for the name).
  Future<void> saveCurrent() async {
    final values = SubtitlePresetValues.of(_data);
    final name = await showDanaviewPrompt(
      context,
      title: PresetsStrings.saveTitle,
      hint: PresetsStrings.nameHint,
      initialValue: PresetsStrings.defaultName,
      confirmLabel: PresetsStrings.save,
      cancelLabel: PresetsStrings.cancel,
      validator: _nameError,
    );
    if (name == null || !mounted) return;
    _report(await _presets.save(name, values), PresetsStrings.saved);
  }

  Future<void> _rename(SubtitlePreset preset) async {
    final name = await showDanaviewPrompt(
      context,
      title: PresetsStrings.renameTitle,
      hint: PresetsStrings.nameHint,
      initialValue: preset.name,
      confirmLabel: PresetsStrings.save,
      cancelLabel: PresetsStrings.cancel,
      validator: _nameError,
    );
    if (name == null || !mounted) return;
    _report(await _presets.rename(preset.id, name), PresetsStrings.renamed);
  }

  Future<void> _delete(SubtitlePreset preset) async {
    final ok = await showDanaviewConfirm(
      context,
      title: PresetsStrings.deleteTitle,
      message: PresetsStrings.deleteMessage,
      confirmLabel: PresetsStrings.deleteConfirm,
      cancelLabel: PresetsStrings.cancel,
      destructive: true,
      icon: DanaviewIcons.delete,
    );
    if (!ok || !mounted) return;
    _report(await _presets.delete(preset.id), PresetsStrings.deleted);
  }

  /// Runs tile [action] on [preset].
  Future<void> run(SubtitlePreset preset, PresetTileAction action) async {
    switch (action) {
      case PresetTileAction.apply:
        apply(preset);
      case PresetTileAction.rename:
        await _rename(preset);
      case PresetTileAction.duplicate:
        _report(await _presets.duplicate(preset.id), PresetsStrings.duplicated);
      case PresetTileAction.update:
        _report(await _presets.update(preset.id, SubtitlePresetValues.of(_data)), PresetsStrings.updatedToast);
      case PresetTileAction.delete:
        await _delete(preset);
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = EditorScope.idOf(context);
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final canEditProject = ref.read(editorControllerProvider(id).notifier).canEdit;
    final lane = _lane(project);
    final data = lane?.subtitle ?? const SubtitleTrackData();
    final canApply = canEditProject && lane != null && !lane.locked;
    final presets = ref.watch(presetsControllerProvider);
    final library = ref.watch(fontLibraryControllerProvider);
    final status = TrackPresetStatus.of(data, presets.presets);
    final canManage = presets.available && presets.ready && !presets.error;

    Widget grid(Key key, List<SubtitlePreset> list) => LayoutBuilder(
          key: key,
          builder: (context, constraints) {
            final g = presetGridOf(constraints.maxWidth);
            return Wrap(
              spacing: presetTileGap,
              runSpacing: presetTileGap,
              children: [
                for (final p in list)
                  PresetTile(
                    preset: p,
                    width: g.tileWidth,
                    canApply: canApply,
                    canManage: canManage,
                    inUse: status.uses(p.id),
                    modified: status.uses(p.id) && status.modified,
                    newerRevision: status.uses(p.id) && status.newerRevision,
                    missingFont: missingPresetFonts(p.values, library).isNotEmpty,
                    onAction: (a) => unawaited(run(p, a)),
                  ),
              ],
            );
          },
        );

    Widget heading(String text) => Padding(
          padding: const EdgeInsets.only(top: DanaviewSpacing.md, bottom: DanaviewSpacing.sm),
          child: Semantics(header: true, child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.sectionHeader)),
        );

    Widget note(Key key, String text, {Widget? action}) => Padding(
          key: key,
          padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
          child: Row(
            children: [
              Expanded(child: Text(text, maxLines: 3, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.bodySecondary)),
              if (action != null) action,
            ],
          ),
        );

    final Widget mine;
    if (!presets.available) {
      mine = note(PresetsKeys.unavailable, PresetsStrings.unavailable);
    } else if (presets.error) {
      mine = note(
        PresetsKeys.error,
        PresetsStrings.loadFailed,
        action: DanaviewButton.ghost(label: PresetsStrings.retry, size: DanaviewButtonSize.sm, onPressed: () => unawaited(_presets.refresh())),
      );
    } else if (!presets.ready) {
      mine = const Padding(padding: EdgeInsets.all(DanaviewSpacing.sm), child: Center(child: DanaviewSpinner()));
    } else if (presets.presets.isEmpty) {
      mine = note(PresetsKeys.empty, PresetsStrings.emptyMine);
    } else {
      mine = grid(PresetsKeys.userGrid, presets.presets);
    }

    return Column(
      key: PresetsKeys.sheet,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (lane != null && lane.locked)
          Padding(
            key: PresetsKeys.locked,
            padding: const EdgeInsets.only(bottom: DanaviewSpacing.xs),
            child: Row(
              children: [
                const DanaviewIcon(DanaviewIcons.lock, size: 16, color: DanaviewColors.textSecondary),
                const SizedBox(width: DanaviewSpacing.xs),
                Expanded(child: Text(PresetsStrings.locked, maxLines: 3, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.bodySecondary)),
              ],
            ),
          ),
        Flexible(
          child: ClipRect(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  heading(PresetsStrings.builtInHeading),
                  grid(PresetsKeys.builtInGrid, BuiltInSubtitlePresets.all),
                  heading(PresetsStrings.myPresetsHeading),
                  mine,
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: DanaviewSpacing.sm),
        DanaviewButton.secondary(
          key: PresetsKeys.save,
          label: PresetsStrings.saveCurrent,
          icon: DanaviewIcons.add,
          expand: true,
          onPressed: lane != null && canManage ? () => unawaited(saveCurrent()) : null,
        ),
      ],
    );
  }
}

// -------------------------------------------------------------------------------------------------
// The Style section's row
// -------------------------------------------------------------------------------------------------

/// The captions panel's Style section row: the track's preset with its "Modified" chip, and
/// "Presets…" (opens [showPresetsSheet]).
class PresetStyleRow extends ConsumerWidget {
  /// Creates the row.
  const PresetStyleRow({super.key, required this.track});

  /// The subtitle lane.
  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final presets = ref.watch(presetsControllerProvider);
    final data = track.subtitle ?? const SubtitleTrackData();
    final status = TrackPresetStatus.of(data, presets.presets);
    final name = status.preset?.name ?? (status.ref == null ? PresetsStrings.noPreset : PresetsStrings.customPreset);
    return Padding(
      key: PresetsKeys.styleRow,
      padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: DanaviewSpacing.xs,
              runSpacing: DanaviewSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('${PresetsStrings.presetLabel}: $name', maxLines: 2, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.body),
                if (status.modified) const DanaviewBadge(PresetsStrings.modified, key: PresetsKeys.styleModified, color: DanaviewColors.textPrimary),
              ],
            ),
          ),
          DanaviewButton.ghost(
            key: PresetsKeys.open,
            label: PresetsStrings.openPresets,
            size: DanaviewButtonSize.sm,
            icon: DanaviewIcons.captionStyle,
            onPressed: () => unawaited(showPresetsSheet(context, projectId: EditorScope.idOf(context), track: track.id)),
          ),
        ],
      ),
    );
  }
}
