// OWNER: UX-39
//
// The settings part of the export sheet (ux.md §11.2): preset chips, the summary with the size
// estimate, notices (aspect mismatch with "Change project to 9:16", clamps), the Custom settings
// (format, codec, resolution, frame rate, quality, video and audio bitrate; everything gated by the
// device's capabilities), captions (burn-in per subtitle track, SRT / VTT side files), the
// destination, "Keep a copy in Dovo", an inline storage problem and the Export button.
//
// The layout and its cards are the kit's export chrome (`DovoExportLayout`, `DovoExportSummary`,
// `DovoExportNotice`, `DovoExportOptionRow`); this file gives them the video export's presets,
// settings and texts.

import 'package:flutter/widgets.dart';
import 'package:dovo_editor_core/plan.dart';
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../app/strings/export_strings.dart';
import 'export_controller.dart';
import 'export_sheet.dart' show ExportSideFileOptions; // EXTENDED: AIS-21

/// Presets, settings, captions, destination and the Export button.
class ExportSetupView extends StatelessWidget {
  /// Creates the view.
  const ExportSetupView({
    super.key,
    required this.setup,
    required this.controller,
    required this.platform,
    required this.onChangeAspect,
  });

  /// The setup state.
  final ExportUiSetup setup;

  /// The controller.
  final ExportController controller;

  /// The theme platform (Photos or Gallery).
  final TargetPlatform platform;

  /// "Change project to 9:16": closes the sheet and opens the Canvas panel.
  final VoidCallback onChangeAspect;

  @override
  Widget build(BuildContext context) {
    final draft = setup.draft;
    final custom = draft.settings.preset == ExportPresetId.custom;
    final presets = [
      ExportPresetId.youtube,
      if (setup.limits.offer4kPreset) ExportPresetId.youtube4k,
      ExportPresetId.youtubeShorts,
      ExportPresetId.instagramReels,
      ExportPresetId.instagramFeed,
      ExportPresetId.tiktok,
      ExportPresetId.custom,
    ];
    final busy = setup.checkingStorage;
    final e = setup.resolved.encode;
    final hardware = setup.limits.hardwareFor(e.codec);
    final issue = setup.issue;
    return DovoExportLayout<ExportDestination>(
      key: const ValueKey('export-setup'),
      presetsLabel: ExportStrings.presetsSection,
      presets: [
        for (final id in presets)
          DovoExportChoice(
            key: ValueKey('export-preset-${id.name}'),
            label: ExportStrings.presetLabel(id),
            selected: draft.settings.preset == id,
            onTap: () => controller.selectPreset(id),
          ),
      ],
      summary: DovoExportSummary(
        text: ExportStrings.summary(width: e.width, height: e.height, fps: e.fps, codec: e.codec, estimatedBytes: setup.resolved.estimatedBytes),
        textKey: const ValueKey('export-summary'),
        note: hardware ? ExportStrings.hardwareEncoder : ExportStrings.softwareEncoder,
        noteIcon: hardware ? DovoIcons.model : DovoIcons.pending,
        noteKey: const ValueKey('export-encoder-note'),
        editLabel: custom ? null : ExportStrings.editSettings,
        editKey: const ValueKey('export-edit'),
        onEdit: () => controller.selectPreset(ExportPresetId.custom),
      ),
      notices: [for (final notice in setup.resolved.notices) _notice(notice)],
      sections: [
        if (custom) _CustomSettings(setup: setup, controller: controller),
        if (setup.subtitleTracks.isNotEmpty) _Captions(setup: setup, controller: controller),
      ],
      destinationLabel: ExportStrings.saveToSection,
      destinationKey: const ValueKey('export-destination'),
      destination: draft.destination,
      destinations: [
        DovoOption(value: ExportDestination.photos, label: ExportStrings.photosDestination(platform), icon: DovoIcons.photos),
        const DovoOption(value: ExportDestination.files, label: ExportStrings.filesDestination, icon: DovoIcons.folder),
        const DovoOption(value: ExportDestination.share, label: ExportStrings.shareDestination, icon: DovoIcons.share),
      ],
      onDestination: controller.setDestination,
      toggles: [
        DovoExportToggle(
          key: const ValueKey('export-keep-copy'),
          title: ExportStrings.keepCopy,
          subtitle: ExportStrings.keepCopyHint,
          value: draft.keepCopy,
          onChanged: controller.setKeepCopy,
        ),
      ],
      issue: issue == null
          ? null
          : DovoExportNotice(
              key: const ValueKey('export-storage-issue'),
              kind: DovoExportNoticeKind.problem,
              icon: DovoIcons.storageWarning,
              text: ExportStrings.lowStorage(issue.neededBytes),
              detail: ExportStrings.lowStorageFree(issue.freeBytes),
              actions: [
                DovoExportNoticeAction(
                  key: const ValueKey('export-lower-resolution'),
                  label: ExportStrings.lowerResolution,
                  onPressed: controller.lowerResolution,
                ),
                if (controller.canFreeUpSpace)
                  DovoExportNoticeAction(
                    key: const ValueKey('export-free-up-space'),
                    label: ExportStrings.freeUpSpace,
                    onPressed: controller.freeUpSpace,
                  ),
              ],
            ),
      actionKey: const ValueKey('export-start'),
      actionLabel: ExportStrings.exportButton,
      actionIcon: DovoIcons.share,
      onAction: busy ? null : controller.start,
    );
  }

  Widget _notice(ExportNotice notice) {
    final preset = setup.draft.settings.preset;
    final encode = setup.resolved.encode;
    final text = switch (notice.code) {
      ExportNoticeCode.aspectMismatch => ExportStrings.aspectMismatch(
          project: setup.projectAspect,
          output: notice.suggestedAspect ?? setup.projectAspect,
          preset: preset,
        ),
      ExportNoticeCode.resolutionClamped => ExportStrings.resolutionClamped(setup.limits.caps.maxExportShortSide),
      ExportNoticeCode.fpsClamped => ExportStrings.fpsClamped(encode.fps),
      ExportNoticeCode.hevcUnavailable => ExportStrings.hevcUnavailable,
      ExportNoticeCode.movUnavailable => ExportStrings.movUnavailable,
      ExportNoticeCode.bitrateClamped => ExportStrings.bitrateClamped,
    };
    final suggested = notice.suggestedAspect;
    return DovoExportNotice(
      key: ValueKey('export-notice-${notice.code.name}'),
      icon: DovoIcons.info,
      text: text,
      actions: [
        if (notice.code == ExportNoticeCode.aspectMismatch && suggested != null)
          DovoExportNoticeAction(
            key: const ValueKey('export-change-aspect'),
            label: ExportStrings.changeProjectTo(suggested),
            onPressed: onChangeAspect,
          ),
      ],
    );
  }
}

class _CustomSettings extends StatelessWidget {
  const _CustomSettings({required this.setup, required this.controller});

  final ExportUiSetup setup;
  final ExportController controller;

  @override
  Widget build(BuildContext context) {
    final s = setup.draft.settings;
    final limits = setup.limits;
    final encode = setup.resolved.encode;
    final auto = s.videoBitrateMbps == null;
    final shownMbps = (s.videoBitrateMbps ?? encode.videoBitrate / 1e6).clamp(minCustomVideoMbps, maxCustomVideoMbps).toDouble();
    return Column(
      key: const ValueKey('export-custom'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(ExportStrings.customSection, style: DovoFlowText.headline),
        const SizedBox(height: DovoSpacing.md),
        if (limits.canMov)
          DovoExportOptionRow(
            label: ExportStrings.formatRow,
            child: DovoChipGroup(children: [
              for (final c in ExportContainer.values)
                DovoChoiceChip(
                  key: ValueKey('export-container-${c.name}'),
                  label: ExportStrings.containerLabel(c),
                  selected: s.container == c,
                  onTap: () => controller.updateSettings((v) => v.copyWith(container: c)),
                ),
            ]),
          ),
        if (limits.canHevc)
          DovoExportOptionRow(
            label: ExportStrings.codecRow,
            child: DovoChipGroup(children: [
              for (final c in VideoCodec.values)
                DovoChoiceChip(
                  key: ValueKey('export-codec-${c.name}'),
                  label: ExportStrings.codecLabel(c),
                  selected: s.codec == c,
                  onTap: () => controller.updateSettings((v) => v.copyWith(codec: c)),
                ),
            ]),
          ),
        DovoExportOptionRow(
          label: ExportStrings.resolutionRow,
          caption: ExportStrings.resolutionSize(encode.width, encode.height),
          child: DovoChipGroup(children: [
            for (final side in limits.shortSides)
              DovoChoiceChip(
                key: ValueKey('export-size-$side'),
                label: ExportStrings.resolutionLabel(side),
                selected: s.shortSide == side,
                onTap: () => controller.updateSettings((v) => v.copyWith(shortSide: side)),
              ),
          ]),
        ),
        DovoExportOptionRow(
          label: ExportStrings.fpsRow,
          child: DovoChipGroup(children: [
            DovoChoiceChip(
              key: const ValueKey('export-fps-match'),
              label: ExportStrings.fpsMatchProject,
              selected: s.fps == null,
              onTap: () => controller.updateSettings((v) => v.copyWith(fps: null)),
            ),
            for (final f in limits.fpsOptions(s.shortSide))
              DovoChoiceChip(
                key: ValueKey('export-fps-$f'),
                label: ExportStrings.fpsLabel(f),
                selected: s.fps == f,
                onTap: () => controller.updateSettings((v) => v.copyWith(fps: f)),
              ),
          ]),
        ),
        DovoExportOptionRow(
          label: ExportStrings.qualityRow,
          child: DovoChipGroup(children: [
            for (final q in ExportQuality.values)
              DovoChoiceChip(
                key: ValueKey('export-quality-${q.name}'),
                label: ExportStrings.qualityLabel(q),
                selected: s.quality == q,
                onTap: () => controller.updateSettings((v) => v.copyWith(quality: q)),
              ),
          ]),
        ),
        DovoExportOptionRow(
          label: ExportStrings.videoBitrateRow,
          caption: auto ? null : ExportStrings.bitrateValue(shownMbps),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              DovoChipGroup(children: [
                DovoChoiceChip(
                  key: const ValueKey('export-bitrate-auto'),
                  label: ExportStrings.bitrateAuto(encode.videoBitrate / 1e6),
                  selected: auto,
                  onTap: () => controller.updateSettings((v) => v.copyWith(videoBitrateMbps: null)),
                ),
                DovoChoiceChip(
                  key: const ValueKey('export-bitrate-custom'),
                  label: ExportStrings.bitrateCustom,
                  selected: !auto,
                  onTap: () => controller.updateSettings((v) => v.copyWith(videoBitrateMbps: auto ? shownMbps.roundToDouble() : v.videoBitrateMbps)),
                ),
              ]),
              if (!auto)
                Padding(
                  padding: const EdgeInsets.only(top: DovoSpacing.sm),
                  child: DovoSlider(
                    key: const ValueKey('export-bitrate-slider'),
                    value: shownMbps,
                    min: minCustomVideoMbps,
                    max: maxCustomVideoMbps,
                    divisions: (maxCustomVideoMbps - minCustomVideoMbps).round(),
                    semanticLabel: ExportStrings.bitrateSlider,
                    semanticFormatter: ExportStrings.bitrateValue,
                    onChanged: (v) => controller.updateSettings((x) => x.copyWith(videoBitrateMbps: v.roundToDouble())),
                  ),
                ),
            ],
          ),
        ),
        DovoExportOptionRow(
          label: ExportStrings.audioBitrateRow,
          child: DovoChipGroup(children: [
            for (final k in const [96, 128, 192, 256, 320])
              DovoChoiceChip(
                key: ValueKey('export-audio-$k'),
                label: ExportStrings.audioLabel(k),
                selected: (s.audioBitrateKbps ?? 192) == k,
                onTap: () => controller.updateSettings((v) => v.copyWith(audioBitrateKbps: k)),
              ),
          ]),
        ),
      ],
    );
  }
}

class _Captions extends StatelessWidget {
  const _Captions({required this.setup, required this.controller});

  final ExportUiSetup setup;
  final ExportController controller;

  @override
  Widget build(BuildContext context) {
    final sides = setup.draft.settings.sideFiles;
    return Column(
      key: const ValueKey('export-captions'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(ExportStrings.captionsSection, style: DovoFlowText.section),
        for (final track in setup.subtitleTracks)
          DovoSwitchRow(
            key: ValueKey('export-burn-${track.id.value}'),
            title: ExportStrings.burnTrack(track.name),
            value: track.burnIn,
            onChanged: (on) => controller.setBurnIn(track.id, on),
          ),
        const SizedBox(height: DovoSpacing.sm),
        Text(ExportStrings.sideFilesRow, style: DovoFlowText.secondary),
        const SizedBox(height: DovoSpacing.xs),
        DovoChipGroup(children: [
          for (final f in SideFileFormat.values)
            DovoChoiceChip(
              key: ValueKey('export-side-${f.name}'),
              label: ExportStrings.sideFileLabel(f),
              selected: sides.contains(f),
              onTap: () => controller.setSideFile(f, !sides.contains(f)),
            ),
        ]),
        ExportSideFileOptions(setup: setup, controller: controller), // EXTENDED: AIS-21
      ],
    );
  }
}
