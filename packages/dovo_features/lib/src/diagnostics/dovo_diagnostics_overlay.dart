import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import '../player/dovo_player_actions.dart';

/// "Stats for Nerds", the body of the player's stats bottom sheet (the sheet gives the title,
/// close button, scroll and safe areas). Live: only the rows rebuild as the stats tick, so the
/// sheet's scroll position and layout stay put.
class DovoDiagnosticsOverlay extends ConsumerWidget {
  const DovoDiagnosticsOverlay({super.key});

  static const String _unknown = '—';

  static List<(String, String)> _rows(DiagnosticsStats stats) => <(String, String)>[
        ('Resolution', stats.resolution ?? _unknown),
        ('FPS', '${stats.fps.toStringAsFixed(2)} / est ${stats.estimatedFps.toStringAsFixed(2)}'),
        ('Video codec', stats.videoCodec ?? _unknown),
        ('Audio codec', stats.audioCodec ?? _unknown),
        ('HW decode', stats.hwdec ?? _unknown),
        ('Dropped frames', '${stats.droppedFrames} / ${stats.voDelayedFrames} delayed'),
        ('A/V desync', '${(stats.avDesync * 1000).toStringAsFixed(1)} ms'),
        ('Video bitrate', '${stats.videoBitrate.toStringAsFixed(1)} kbps'),
        ('Audio channels', stats.audioChannels ?? _unknown),
        ('Color space', stats.colorSpace ?? _unknown),
      ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    void copyReport() {
      final state = ref.read(playerControllerProvider);
      final report = StringBuffer('--- Dovo Diagnostics ---\n');
      for (final (label, value) in _rows(state.stats)) {
        report.writeln('$label: $value');
      }
      report
        ..writeln('Media: ${state.currentSource?.uri ?? _unknown}')
        ..write('--------------------------------');
      Clipboard.setData(ClipboardData(text: report.toString()));
      showPlayerToast(context, 'Diagnostics copied to clipboard', kind: DovoToastKind.success);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Consumer(
          builder: (context, ref, _) {
            final stats = ref.watch(playerControllerProvider.select((s) => s.stats));
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final (label, value) in _rows(stats)) _StatRow(label: label, value: value)],
            );
          },
        ),
        const SizedBox(height: DovoSpacing.md),
        DovoButton.secondary(
          label: 'Copy report',
          icon: DovoIcons.copy,
          size: DovoButtonSize.sm,
          expand: true,
          onPressed: copyReport,
        ),
      ],
    );
  }
}

class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 140),
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: DovoColors.textPrimary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
