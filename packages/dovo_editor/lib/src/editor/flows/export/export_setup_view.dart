// OWNER: UX-39
//
// The settings part of the export sheet (ux.md §11.2): preset chips, the summary with the size
// estimate, notices (aspect mismatch with "Change project to 9:16", clamps), the Custom settings
// (format, codec, resolution, frame rate, quality, video and audio bitrate; everything gated by the
// device's capabilities), captions (burn-in per subtitle track, SRT / VTT side files), the
// destination, "Keep a copy in Dovo", an inline storage problem and the Export button.
//
// Custom components only (ARCH §1.3): `DovoChoiceChip`, `DovoSegmentedControl`, `DovoSwitchRow`,
// `DovoSlider`, `DovoButton`. Text wraps instead of truncating, so nothing overflows from 280 px
// at a text scale of 1.35.

import 'package:flutter/widgets.dart';
import 'package:dovo_editor_core/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../app/strings/export_strings.dart';
import 'export_controller.dart';
import 'export_sheet.dart' show ExportSideFileOptions; // EXTENDED: AIS-21

/// Text styles of the export sheet (Figtree, ARCH §1.3 rule 6).
abstract final class ExportText {
  /// Section label.
  static final TextStyle section = DovoTextStyles.label.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary);

  /// Body.
  static final TextStyle body = DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family);

  /// Secondary body.
  static final TextStyle secondary = DovoTextStyles.bodySecondary.copyWith(fontFamily: DovoFonts.family);

  /// Caption.
  static final TextStyle caption = DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, height: 1.35);

  /// Headline.
  static final TextStyle headline = DovoTextStyles.headline.copyWith(fontFamily: DovoFonts.family);

  /// Title.
  static final TextStyle title = DovoTextStyles.title.copyWith(fontFamily: DovoFonts.family);

  /// Big number.
  static final TextStyle big = DovoTextStyles.largeTitle.copyWith(fontFamily: DovoFonts.family, fontSize: 32);
}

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
    return Column(
      key: const ValueKey('export-setup'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(ExportStrings.presetsSection, style: ExportText.section),
        const SizedBox(height: DovoSpacing.sm),
        DovoChipGroup(
          children: [
            for (final id in presets)
              DovoChoiceChip(
                key: ValueKey('export-preset-${id.name}'),
                label: ExportStrings.presetLabel(id),
                selected: draft.settings.preset == id,
                onTap: () => controller.selectPreset(id),
              ),
          ],
        ),
        const SizedBox(height: DovoSpacing.md),
        _Summary(setup: setup, custom: custom, onEdit: () => controller.selectPreset(ExportPresetId.custom)),
        for (final notice in setup.resolved.notices) ...[
          const SizedBox(height: DovoSpacing.sm),
          _NoticeRow(setup: setup, notice: notice, onChangeAspect: onChangeAspect),
        ],
        if (custom) ...[
          const SizedBox(height: DovoSpacing.lg),
          _CustomSettings(setup: setup, controller: controller),
        ],
        if (setup.subtitleTracks.isNotEmpty) ...[
          const SizedBox(height: DovoSpacing.lg),
          _Captions(setup: setup, controller: controller),
        ],
        const SizedBox(height: DovoSpacing.lg),
        Text(ExportStrings.saveToSection, style: ExportText.section),
        const SizedBox(height: DovoSpacing.sm),
        DovoSegmentedControl<ExportDestination>(
          key: const ValueKey('export-destination'),
          value: draft.destination,
          options: [
            DovoOption(value: ExportDestination.photos, label: ExportStrings.photosDestination(platform), icon: DovoIcons.photos),
            const DovoOption(value: ExportDestination.files, label: ExportStrings.filesDestination, icon: DovoIcons.folder),
            const DovoOption(value: ExportDestination.share, label: ExportStrings.shareDestination, icon: DovoIcons.share),
          ],
          onChanged: controller.setDestination,
        ),
        const SizedBox(height: DovoSpacing.xs),
        DovoSwitchRow(
          key: const ValueKey('export-keep-copy'),
          title: ExportStrings.keepCopy,
          subtitle: ExportStrings.keepCopyHint,
          value: draft.keepCopy,
          onChanged: controller.setKeepCopy,
        ),
        if (setup.issue != null) ...[
          const SizedBox(height: DovoSpacing.md),
          _StorageIssue(setup: setup, controller: controller),
        ],
        const SizedBox(height: DovoSpacing.lg),
        DovoButton.primary(
          key: const ValueKey('export-start'),
          label: ExportStrings.exportButton,
          icon: DovoIcons.share,
          expand: true,
          onPressed: busy ? null : controller.start,
        ),
      ],
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary({required this.setup, required this.custom, required this.onEdit});

  final ExportUiSetup setup;
  final bool custom;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final e = setup.resolved.encode;
    final hardware = setup.limits.hardwareFor(e.codec);
    return DovoSurface(
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            ExportStrings.summary(width: e.width, height: e.height, fps: e.fps, codec: e.codec, estimatedBytes: setup.resolved.estimatedBytes),
            key: const ValueKey('export-summary'),
            style: ExportText.headline,
          ),
          const SizedBox(height: DovoSpacing.xs),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: DovoIcon(hardware ? DovoIcons.model : DovoIcons.pending, size: 16, color: DovoColors.textSecondary),
              ),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(
                child: Text(
                  hardware ? ExportStrings.hardwareEncoder : ExportStrings.softwareEncoder,
                  key: const ValueKey('export-encoder-note'),
                  style: ExportText.caption.copyWith(color: DovoColors.textSecondary),
                ),
              ),
            ],
          ),
          if (!custom) ...[
            const SizedBox(height: DovoSpacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: DovoButton.ghost(
                key: const ValueKey('export-edit'),
                label: ExportStrings.editSettings,
                icon: DovoIcons.adjust,
                size: DovoButtonSize.sm,
                onPressed: onEdit,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _NoticeRow extends StatelessWidget {
  const _NoticeRow({required this.setup, required this.notice, required this.onChangeAspect});

  final ExportUiSetup setup;
  final ExportNotice notice;
  final VoidCallback onChangeAspect;

  @override
  Widget build(BuildContext context) {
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
    final mismatch = notice.code == ExportNoticeCode.aspectMismatch;
    return DovoSurface(
      key: ValueKey('export-notice-${notice.code.name}'),
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: DovoIcon(DovoIcons.info, size: 18, color: DovoColors.warning),
              ),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(child: Text(text, style: ExportText.secondary)),
            ],
          ),
          if (mismatch && notice.suggestedAspect != null) ...[
            const SizedBox(height: DovoSpacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: DovoButton.secondary(
                key: const ValueKey('export-change-aspect'),
                label: ExportStrings.changeProjectTo(notice.suggestedAspect!),
                size: DovoButtonSize.sm,
                onPressed: onChangeAspect,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.child, this.caption});

  final String label;
  final Widget child;
  final String? caption;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: DovoSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: ExportText.section),
            const SizedBox(height: DovoSpacing.xs),
            child,
            if (caption != null) ...[
              const SizedBox(height: DovoSpacing.xs),
              Text(caption!, style: ExportText.caption),
            ],
          ],
        ),
      );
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
        Text(ExportStrings.customSection, style: ExportText.headline),
        const SizedBox(height: DovoSpacing.md),
        if (limits.canMov)
          _Row(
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
          _Row(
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
        _Row(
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
        _Row(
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
        _Row(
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
        _Row(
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
        _Row(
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
        Text(ExportStrings.captionsSection, style: ExportText.section),
        for (final track in setup.subtitleTracks)
          DovoSwitchRow(
            key: ValueKey('export-burn-${track.id.value}'),
            title: ExportStrings.burnTrack(track.name),
            value: track.burnIn,
            onChanged: (on) => controller.setBurnIn(track.id, on),
          ),
        const SizedBox(height: DovoSpacing.sm),
        Text(ExportStrings.sideFilesRow, style: ExportText.secondary),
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

class _StorageIssue extends StatelessWidget {
  const _StorageIssue({required this.setup, required this.controller});

  final ExportUiSetup setup;
  final ExportController controller;

  @override
  Widget build(BuildContext context) {
    final issue = setup.issue!;
    return DovoSurface(
      key: const ValueKey('export-storage-issue'),
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: DovoIcon(DovoIcons.storageWarning, size: 18, color: DovoColors.warning),
              ),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(ExportStrings.lowStorage(issue.neededBytes), style: ExportText.body),
                    const SizedBox(height: 2),
                    Text(ExportStrings.lowStorageFree(issue.freeBytes), style: ExportText.caption),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.md),
          DovoButtonBar(
            children: [
              DovoButton.secondary(
                key: const ValueKey('export-lower-resolution'),
                label: ExportStrings.lowerResolution,
                onPressed: controller.lowerResolution,
              ),
              if (controller.canFreeUpSpace)
                DovoButton.secondary(
                  key: const ValueKey('export-free-up-space'),
                  label: ExportStrings.freeUpSpace,
                  onPressed: controller.freeUpSpace,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
