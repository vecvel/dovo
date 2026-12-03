import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import '../player/dovo_player_actions.dart';
import '../more/tools/media_tool_format.dart';

/// "Stats for Nerds", the body of the player's stats bottom sheet (the sheet gives the title,
/// close button, scroll and safe areas). General file rows appear first above the live stream and
/// codec metrics. Live: only the rows rebuild as the stats tick, so scroll position stays put.
class DovoDiagnosticsOverlay extends ConsumerStatefulWidget {
  const DovoDiagnosticsOverlay({super.key});

  static const String _unknown = '—';

  static List<(String, String)> _rows(DiagnosticsStats stats) {
    String kbps(double v) => v > 0 ? '${v.toStringAsFixed(v >= 100 ? 0 : 1)} kbps' : _unknown;
    final fps = stats.fps > 0
        ? (stats.estimatedFps > 0
            ? '${stats.fps.toStringAsFixed(2)} / est ${stats.estimatedFps.toStringAsFixed(2)}'
            : stats.fps.toStringAsFixed(3))
        : _unknown;
    final buffered = stats.cacheDuration > Duration.zero
        ? '${(stats.cacheDuration.inMilliseconds / 1000).toStringAsFixed(1)} s ahead'
        : _unknown;
    return <(String, String)>[
      ('Container', stats.container ?? _unknown),
      ('Resolution', stats.resolution ?? _unknown),
      ('Frame rate', fps),
      ('Video codec', stats.videoCodec ?? _unknown),
      ('Decoder', stats.hwdec ?? _unknown),
      ('Bit depth', stats.bitDepth ?? _unknown),
      ('Color space', stats.colorSpace ?? _unknown),
      ('Primaries · HDR', stats.primaries ?? _unknown),
      ('Video bitrate', kbps(stats.videoBitrate)),
      (
        'Dropped frames',
        '${stats.droppedFrames}${stats.voDelayedFrames > 0 ? ' / ${stats.voDelayedFrames} delayed' : ''}'
      ),
      ('Audio codec', stats.audioCodec ?? _unknown),
      ('Audio channels', stats.audioChannels ?? _unknown),
      ('Sample rate', stats.audioSampleRate == null ? _unknown : '${stats.audioSampleRate} Hz'),
      ('Audio bitrate', kbps(stats.audioBitrate)),
      if (stats.avDesync != 0) ('A/V desync', '${(stats.avDesync * 1000).toStringAsFixed(1)} ms'),
      ('Buffered', buffered),
    ];
  }

  @override
  ConsumerState<DovoDiagnosticsOverlay> createState() => _DovoDiagnosticsOverlayState();
}

class _DovoDiagnosticsOverlayState extends ConsumerState<DovoDiagnosticsOverlay> {
  String? _statPath;
  FileStat? _fileStat;

  void _ensureFileStat(MediaSource? source) {
    final path = _localFilePath(source);
    if (path == _statPath) return;
    _statPath = path;
    _fileStat = null;
    if (path == null || kIsWeb) return;
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.notFound) _fileStat = stat;
    } on FileSystemException {
      _fileStat = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = ref.watch(playerControllerProvider.select((s) => s.currentSource));
    final media = ref.watch(playerControllerProvider.select((s) => s.currentMediaRef));
    final duration = ref.watch(playerControllerProvider.select((s) => s.duration));
    _ensureFileStat(source);

    final generalRows = _generalRows(source: source, media: media, duration: duration, stat: _fileStat);

    void copyReport() {
      Clipboard.setData(ClipboardData(text: diagnosticsReport(ref.read(playerControllerProvider))));
      showPlayerToast(context, 'Diagnostics copied to clipboard', kind: DovoToastKind.success);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (generalRows.isNotEmpty) ...[
          for (final (label, value, maxLines) in generalRows)
            _StatRow(label: label, value: value, valueMaxLines: maxLines),
          const Divider(height: DovoSpacing.md, thickness: 1, color: DovoColors.border),
        ],
        Consumer(
          builder: (context, ref, _) {
            final stats = ref.watch(playerControllerProvider.select((s) => s.stats));
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final (label, value) in DovoDiagnosticsOverlay._rows(stats)) _StatRow(label: label, value: value)],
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

List<(String, String, int)> _generalRows({
  required MediaSource? source,
  required MediaRef? media,
  required Duration duration,
  required FileStat? stat,
}) {
  final fileName = _fullFileName(source, media);
  final host = _linkHost(source);
  final totalDuration = duration > Duration.zero ? duration : (media?.duration ?? Duration.zero);
  return <(String, String, int)>[
    if (fileName != null) ('Name', fileName, 6),
    if (host != null) ('Host', host, 1),
    if (stat != null && stat.size >= 0) ('Size', '${formatDataSize(stat.size)} (${formatThousands(stat.size)} bytes)', 1),
    if (stat != null && stat.size >= 0) ('Modified', formatDateTime(stat.modified), 1),
    if (totalDuration > Duration.zero) ('Duration', formatPlaybackDuration(totalDuration), 1),
  ];
}

String? _localFilePath(MediaSource? source) {
  if (source == null) return null;
  final raw = source.uri.trim();
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  final scheme = (_linkScheme.firstMatch(raw)?.group(1) ?? uri?.scheme ?? '').toLowerCase();
  if (scheme.length > 1 && scheme != 'file') return null;
  if (scheme == 'file' && uri != null) {
    try {
      return uri.toFilePath();
    } on UnsupportedError {
      return uri.path;
    }
  }
  return raw;
}

String? _linkHost(MediaSource? source) {
  if (source == null) return null;
  final raw = source.uri.trim();
  final uri = Uri.tryParse(raw);
  final scheme = (_linkScheme.firstMatch(raw)?.group(1) ?? uri?.scheme ?? '').toLowerCase();
  if (scheme.length <= 1 || scheme == 'file' || scheme == 'content') return null;
  final host = uri?.host.toLowerCase() ?? '';
  return host.isEmpty ? null : host;
}

String? _fullFileName(MediaSource? source, MediaRef? media) {
  if (source != null) {
    final label = diagnosticsMediaLabel(source);
    const fileSuffix = ' (file)';
    if (label.endsWith(fileSuffix)) {
      final name = label.substring(0, label.length - fileSuffix.length);
      if (name != DovoDiagnosticsOverlay._unknown && name.isNotEmpty) return name;
    }
  }
  final title = media?.title.trim() ?? '';
  return title.isEmpty ? null : title;
}

/// The text Stats › Copy report puts on the clipboard: the stats rows and what plays, named
/// without its location — a link by its host only (no path, query, user info or port), a file by
/// its name only (no folder).
String diagnosticsReport(PlayerState state) {
  final report = StringBuffer('--- Dovo Diagnostics ---\n');
  for (final (label, value) in DovoDiagnosticsOverlay._rows(state.stats)) {
    report.writeln('$label: $value');
  }
  report
    ..writeln('Media: ${diagnosticsMediaLabel(state.currentSource)}')
    ..write('--------------------------------');
  return report.toString();
}

/// [source] for the copied report: `example.com (link)` for a link, `movie.mkv (file)` for a file.
String diagnosticsMediaLabel(MediaSource? source) {
  const unknown = DovoDiagnosticsOverlay._unknown;
  if (source == null) return unknown;
  final raw = source.uri.trim();
  // Decided from the text, not the parse: a link Uri can't parse (a bad port, a broken IPv6 host)
  // is still a link and must never be named as a file. A one-letter scheme is a Windows drive
  // (C:\...), not a link.
  final uri = Uri.tryParse(raw);
  final scheme = (_linkScheme.firstMatch(raw)?.group(1) ?? uri?.scheme ?? '').toLowerCase();
  final isLink = scheme.length > 1 && scheme != 'file' && scheme != 'content';
  if (isLink) {
    final host = uri?.host.toLowerCase() ?? '';
    return host.isEmpty ? '$unknown (link)' : '$host (link)';
  }
  var path = uri != null && scheme.isNotEmpty ? uri.path : raw;
  if (uri != null && scheme.isNotEmpty) {
    try {
      path = Uri.decodeComponent(path);
    } on ArgumentError {
      // Keep it encoded; only its last part is used.
    }
  }
  // Android's content URIs name the file after the last ':' of a document id.
  final parts = path.split(scheme == 'content' ? RegExp(r'[/\\:]') : RegExp(r'[/\\]'));
  var name = parts.lastWhere((p) => p.trim().isNotEmpty, orElse: () => '');
  // A file or content URI Uri couldn't parse still carries its query and fragment: cut them off.
  // A plain path keeps its name whole ('Episode #3.mkv').
  if (uri == null && scheme.isNotEmpty) name = name.split(RegExp('[?#]')).first;
  name = name.trim();
  return name.isEmpty ? '$unknown (file)' : '$name (file)';
}

/// A link's scheme at the start of the text: two or more scheme characters, then `://`.
final RegExp _linkScheme = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]+)://');

class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value, this.valueMaxLines = 1});

  final String label;
  final String value;
  final int valueMaxLines;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 140),
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              maxLines: valueMaxLines,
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
