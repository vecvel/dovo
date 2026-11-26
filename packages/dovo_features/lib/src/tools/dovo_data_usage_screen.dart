import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../library/library_widgets.dart';
import 'media_data_usage.dart';
import 'media_tool_format.dart';
import 'media_tool_widgets.dart';

export 'media_data_usage.dart' show DataUsageMath, StreamQuality;

enum _Mode { data, watchTime }

/// Data usage calculator: how much data a stretch of video uses at a given quality, or how long
/// an amount of data lasts. Pure arithmetic on typical streaming bitrates; nothing is measured.
class DovoDataUsageScreen extends StatefulWidget {
  const DovoDataUsageScreen({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  State<DovoDataUsageScreen> createState() => _DovoDataUsageScreenState();
}

class _DovoDataUsageScreenState extends State<DovoDataUsageScreen> {
  _Mode _mode = _Mode.data;

  /// Null when a custom bitrate is used.
  StreamQuality? _quality = StreamQuality.fullHd1080;
  double _customMbps = 8;
  double _hours = 2;
  double _minutes = 0;
  double _gigabytes = 5;

  double get _mbps => _quality?.megabitsPerSecond ?? _customMbps;

  String get _qualityLabel => _quality?.label ?? 'a custom bitrate';

  Duration get _duration => Duration(hours: _hours.round(), minutes: _minutes.round());

  @override
  Widget build(BuildContext context) {
    final watching = _mode == _Mode.watchTime;
    return MediaToolPage(
      title: 'Data usage',
      subtitle: 'Streaming and download estimates',
      onBack: widget.onBack,
      children: [
        watching ? _watchTimeResult() : _dataResult(),
        DovoLibrarySectionHeader(watching ? 'Data you have' : 'How long'),
        DovoSurface(
          color: DovoColors.surface,
          padding: const EdgeInsets.fromLTRB(DovoSpacing.lg, DovoSpacing.md, DovoSpacing.md, DovoSpacing.sm),
          child: watching ? _dataInput() : _durationInput(),
        ),
        const DovoLibrarySectionHeader('Video quality'),
        DovoLibraryGroup(
          children: [
            for (final quality in StreamQuality.values)
              _qualityRow(
                title: quality.label,
                description: quality.description,
                icon: _qualityIcons[quality]!,
                mbps: quality.megabitsPerSecond,
                selected: _quality == quality,
                onTap: () => setState(() => _quality = quality),
              ),
            _qualityRow(
              title: 'Custom bitrate',
              icon: DovoIcons.adjust,
              mbps: _customMbps,
              selected: _quality == null,
              onTap: () => setState(() => _quality = null),
            ),
          ],
        ),
        if (_quality == null) ...[
          const SizedBox(height: DovoSpacing.md),
          DovoSurface(
            color: DovoColors.surface,
            padding: const EdgeInsets.fromLTRB(DovoSpacing.lg, DovoSpacing.md, DovoSpacing.md, DovoSpacing.sm),
            child: MediaStepperSlider(
              label: 'Bitrate',
              valueLabel: formatMbps(_customMbps),
              value: _customMbps,
              min: 0.5,
              max: 50,
              step: 0.5,
              onChanged: (v) => setState(() => _customMbps = v),
            ),
          ),
        ],
        const MediaToolFootnote(
          'Estimates use typical average bitrates. Real usage depends on the service, codec and '
          "scene, and downloading a video uses about as much data as streaming it. Media info shows a "
          "file's exact bitrate.",
        ),
      ],
    );
  }

  /// The result card's mode toggle (owner 2026-11-26): one round icon button, like the phone's
  /// mobile-data control. It shows the current mode's icon and each tap switches to the other mode.
  Widget _modeSwitch() {
    final watching = _mode == _Mode.watchTime;
    return AnimatedSwitcher(
      duration: DovoMotion.normal,
      transitionBuilder: (child, animation) => RotationTransition(
        turns: Tween<double>(begin: 0.75, end: 1).animate(animation),
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: DovoIconButton(
        key: ValueKey(watching ? 'data-usage-mode-watch' : 'data-usage-mode-data'),
        icon: watching ? DovoIcons.clock : DovoIcons.dataUsage,
        variant: DovoIconButtonVariant.primary,
        size: 36,
        iconSize: 18,
        tooltip: watching ? 'Show data needed' : 'Show watch time',
        semanticLabel: watching ? 'Watch time. Switch to data needed' : 'Data needed. Switch to watch time',
        onPressed: () => setState(() => _mode = watching ? _Mode.data : _Mode.watchTime),
      ),
    );
  }

  Widget _dataResult() {
    final duration = _duration;
    final total = DataUsageMath.bytesFor(_mbps, duration);
    final perHour = DataUsageMath.bytesPerHour(_mbps);
    return MediaResultCard(
      eyebrow: 'Estimated data',
      trailing: _modeSwitch(),
      value: formatDataSize(total),
      caption: duration == Duration.zero
          ? 'Choose how long you plan to watch.'
          : 'For ${formatWatchTime(duration)} of $_qualityLabel video (${formatMbps(_mbps)}).',
      stats: [
        (label: 'Per hour', value: formatDataSize(perHour)),
        (label: 'Per minute', value: formatDataSize(perHour / 60)),
      ],
    );
  }

  Widget _watchTimeResult() {
    final bytes = _gigabytes * DataUsageMath.bytesPerGigabyte;
    return MediaResultCard(
      eyebrow: 'Watch time',
      trailing: _modeSwitch(),
      value: formatWatchTime(DataUsageMath.watchTimeFor(_mbps, bytes)),
      caption: 'With ${formatDataSize(bytes)} of $_qualityLabel video (${formatMbps(_mbps)}).',
      stats: [
        (label: 'Per hour', value: formatDataSize(DataUsageMath.bytesPerHour(_mbps))),
        (label: 'Per GB', value: formatWatchTime(DataUsageMath.watchTimeFor(_mbps, DataUsageMath.bytesPerGigabyte))),
      ],
    );
  }

  Widget _durationInput() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MediaStepperSlider(
          label: 'Hours',
          valueLabel: _hours.round() == 1 ? '1\u00A0hour' : '${_hours.round()}\u00A0hours',
          value: _hours,
          min: 0,
          max: 24,
          step: 1,
          onChanged: (v) => setState(() => _hours = v),
        ),
        const SizedBox(height: DovoSpacing.md),
        MediaStepperSlider(
          label: 'Minutes',
          valueLabel: '${_minutes.round()}\u00A0min',
          value: _minutes,
          min: 0,
          max: 55,
          step: 5,
          onChanged: (v) => setState(() => _minutes = v),
        ),
      ],
    );
  }

  Widget _dataInput() {
    return MediaStepperSlider(
      label: 'Data allowance',
      valueLabel: formatDataSize(_gigabytes * DataUsageMath.bytesPerGigabyte),
      value: _gigabytes,
      min: 0.5,
      max: 100,
      step: 0.5,
      onChanged: (v) => setState(() => _gigabytes = v),
    );
  }

  /// A selectable quality with what it costs per hour, or how long the allowance lasts with it.
  ///
  /// The description goes in the subtitle rather than a badge, which can't shrink on narrow rows.
  Widget _qualityRow({
    required String title,
    String? description,
    required IconData icon,
    required double mbps,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final figure = _mode == _Mode.watchTime
        ? formatWatchTime(DataUsageMath.watchTimeFor(mbps, _gigabytes * DataUsageMath.bytesPerGigabyte))
        : '${formatDataSize(DataUsageMath.bytesPerHour(mbps))} per hour';
    final subtitle = [if (description != null) description, figure, formatMbps(mbps)].join(' · ');
    return DovoLibraryRow(
      leading: DovoIconTile(icon, color: selected ? DovoColors.primaryLight : DovoColors.textSecondary, size: 40),
      title: title,
      subtitle: subtitle,
      subtitleMaxLines: 2,
      highlighted: selected,
      onTap: onTap,
      semanticLabel: '$title, $subtitle${selected ? ', selected' : ''}',
      trailing: selected
          ? const Padding(
              padding: EdgeInsets.all(DovoSpacing.sm),
              child: DovoIcon(DovoIcons.check, size: 22, color: DovoColors.primaryLight),
            )
          : null,
    );
  }
}

const _qualityIcons = {
  StreamQuality.sd480: DovoIcons.qualitySd,
  StreamQuality.hd720: DovoIcons.qualityHd,
  StreamQuality.fullHd1080: DovoIcons.qualityHd,
  StreamQuality.qhd1440: DovoIcons.qualityHigh,
  StreamQuality.uhd4k: DovoIcons.quality4k,
};
