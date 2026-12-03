import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../controllers/providers.dart';
import '../../library/home/leading_space_trim.dart';
import '../../library/library_widgets.dart';
import 'media_tool_format.dart' show formatDataSize;
import 'media_tool_widgets.dart';
import 'network_format.dart';
import 'network_tool_providers.dart';

export 'network_tool_providers.dart' show streamProbeProvider;

/// Checks a video or stream link before playing it: whether it answers, what it is, whether it can
/// seek, its quality levels, and what would stop it from playing.
class DovoStreamCheckScreen extends ConsumerStatefulWidget {
  const DovoStreamCheckScreen({super.key, required this.onBack, required this.onOpenPlayer});

  final VoidCallback onBack;
  final VoidCallback onOpenPlayer;

  @override
  ConsumerState<DovoStreamCheckScreen> createState() => _DovoStreamCheckScreenState();
}

class _DovoStreamCheckScreenState extends ConsumerState<DovoStreamCheckScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  String? _inputError;
  bool _attempted = false;
  bool _checking = false;
  NetworkCancelToken? _cancel;

  /// The link the shown result (or notice) is about.
  MediaRef? _checked;
  StreamProbeResult? _result;

  /// Why a valid link couldn't be checked (not http, or a local file).
  String? _unsupported;
  String? _failure;

  /// Whether the clipboard holds text (Paste is off when it doesn't); checked again on return
  /// to the app, after copying a link elsewhere.
  bool _canPaste = false;
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(onResume: _checkClipboard);

  @override
  void initState() {
    super.initState();
    _lifecycle;
    _checkClipboard();
  }

  void _checkClipboard() {
    Clipboard.hasStrings().then((has) {
      if (mounted && has != _canPaste) setState(() => _canPaste = has);
    }, onError: (Object _) {});
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _cancel?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    if (!_attempted) return;
    setState(() => _inputError = MediaUrl.validationError(_controller.text));
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return setState(() => _canPaste = false);
    _controller.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _onChanged(text);
  }

  Future<void> _check() async {
    if (_checking) return;
    final error = MediaUrl.validationError(_controller.text);
    final media = error == null ? MediaUrl.tryParse(_controller.text) : null;
    if (media == null) {
      setState(() {
        _attempted = true;
        _inputError = error ?? 'Enter a valid link.';
        // The previous link's result would read as the answer for what was just typed.
        _checked = null;
        _result = null;
        _failure = null;
        _unsupported = null;
      });
      return;
    }
    _focusNode.unfocus();
    final uri = Uri.parse(media.pathOrUri);
    final scheme = uri.scheme.toLowerCase();
    setState(() {
      _attempted = false;
      _inputError = null;
      _checked = media;
      _result = null;
      _failure = null;
      _unsupported = !media.isRemote
          ? "Links to files on this device can't be checked here, but Dovo can play them."
          : scheme != 'http' && scheme != 'https'
              ? "${scheme.toUpperCase()} links can't be checked here, but Dovo can still try to play them."
              : null;
    });
    if (_unsupported != null) return;

    final token = _cancel = NetworkCancelToken();
    setState(() => _checking = true);
    try {
      final result = await ref.read(streamProbeProvider).check(uri, cancel: token);
      if (!mounted || token.isCancelled) return;
      setState(() => _result = result);
    } on StreamProbeException catch (e) {
      if (!mounted || token.isCancelled) return;
      setState(() => _failure = e.message);
    } catch (e) {
      debugPrint('[StreamCheck] $e');
      if (!mounted || token.isCancelled) return;
      setState(() => _failure = "Couldn't check this link. Try again.");
    } finally {
      if (mounted && identical(_cancel, token)) setState(() => _checking = false);
    }
  }

  void _cancelCheck() {
    _cancel?.cancel();
    setState(() {
      _checking = false;
      _checked = null;
    });
  }

  void _play() {
    final media = _checked;
    if (media == null) return;
    ref.read(queueControllerProvider.notifier).playFrom([media]).catchError((Object e) {
      debugPrint('[StreamCheck] playFrom failed: $e');
    });
    widget.onOpenPlayer();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: 'Stream check',
          subtitle: 'Will this link play?',
          onBack: widget.onBack,
        ),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return DovoFrameScrollView.single(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: insets.copyWith(
                top: dovoInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _form(),
                  const SizedBox(height: DovoSpacing.xl),
                  ..._outcome(),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _form() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Its capitals, not its line box, sit dovoInnerTopInset under the bar.
        const LeadingSpaceTrim.toFirstText(
          // In line with the section titles and the text inside the cards below.
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: DovoRowMetrics.inset),
            child: Text(
              'Paste the address of a video or live stream to see whether it will play, and why not if it '
              "won't.",
              style: DovoTextStyles.bodySecondary,
            ),
          ),
        ),
        const SizedBox(height: DovoSpacing.md),
        DovoTextField(
          controller: _controller,
          focusNode: _focusNode,
          hint: 'https://example.com/video.m3u8',
          prefixIcon: DovoIcons.link,
          errorText: _inputError,
          enabled: !_checking,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onChanged: _onChanged,
          onSubmitted: (_) => _check(),
          semanticLabel: 'Link to check',
        ),
        const SizedBox(height: DovoSpacing.md),
        DovoButtonBar(
          children: [
            DovoButton.secondary(
              label: 'Paste',
              icon: DovoIcons.paste,
              onPressed: _checking || !_canPaste ? null : _paste,
            ),
            DovoButton.primary(
              label: _checking ? 'Checking…' : 'Check link',
              icon: DovoIcons.checklist,
              onPressed: _checking ? null : _check,
            ),
          ],
        ),
      ],
    );
  }

  List<Widget> _outcome() {
    final media = _checked;
    if (_checking && media != null) return [_CheckingCard(host: _hostOf(media), onCancel: _cancelCheck)];
    if (_unsupported != null) {
      return [
        DovoInlineEmpty(
          icon: DovoIcons.stream,
          iconColor: DovoColors.textSecondary,
          title: "This kind of link can't be checked",
          message: _unsupported,
          action: DovoButton.tonal(
            label: 'Play in Dovo',
            icon: DovoIcons.play,
            size: DovoButtonSize.sm,
            onPressed: _play,
          ),
        ),
      ];
    }
    if (_failure != null) {
      return [
        DovoInlineEmpty(
          icon: DovoIcons.error,
          iconColor: DovoColors.errorLight,
          title: "Couldn't check this link",
          message: _failure,
          action: DovoButton.secondary(
            label: 'Try again',
            icon: DovoIcons.refresh,
            size: DovoButtonSize.sm,
            onPressed: _check,
          ),
        ),
      ];
    }
    final result = _result;
    if (result == null || media == null) {
      return const [
        DovoInlineEmpty(
          icon: DovoIcons.checklist,
          iconColor: DovoColors.textSecondary,
          title: 'Check before you play',
          message: 'Works with direct video and audio files, HLS (.m3u8) and DASH (.mpd) links. '
              'Only a small part of the file is downloaded.',
        ),
      ];
    }
    return _resultSections(result, media);
  }

  List<Widget> _resultSections(StreamProbeResult result, MediaRef media) {
    final manifest = result.manifest;
    final variants = [...?manifest?.variants]..sort((a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0));
    return [
      _SummaryCard(result: result, title: _resultTitle(result, media), onPlay: _play),
      if (result.issues.isNotEmpty) ...[
        const DovoLibrarySectionHeader('What we found', topSpacing: 24),
        DovoLibraryGroup(
          dividers: false,
          children: [for (final issue in _sortedIssues(result.issues)) _IssueRow(issue: issue)],
        ),
      ],
      const DovoLibrarySectionHeader('Details', topSpacing: 24),
      MediaInfoGroup(rows: [for (final (label, value) in _details(result)) MediaInfoRow(label, value)]),
      if (variants.isNotEmpty) ...[
        DovoLibrarySectionHeader('Quality levels (${variants.length})', topSpacing: 24),
        DovoLibraryGroup(children: [for (final variant in variants) _variantRow(variant)]),
      ],
      if (result.redirects.isNotEmpty) ...[
        DovoLibrarySectionHeader(
          result.redirects.length == 1 ? 'Redirect' : 'Redirects (${result.redirects.length})',
          topSpacing: 24,
        ),
        DovoLibraryGroup(children: [for (final redirect in result.redirects) _redirectRow(redirect)]),
      ],
    ];
  }

  /// The file name, or the host for a page or a link without one (`watch` says nothing).
  static String _resultTitle(StreamProbeResult result, MediaRef media) {
    final url = result.requestedUrl;
    final last = url.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
    final named = last != null && RegExp(r'\.[A-Za-z0-9]{2,5}$').hasMatch(last);
    if ((result.kind == StreamKind.webPage || !named) && url.host.isNotEmpty) return url.host;
    return media.title;
  }

  static List<StreamIssue> _sortedIssues(List<StreamIssue> issues) =>
      [...issues]..sort((a, b) => a.level.index.compareTo(b.level.index));

  static List<(String, String)> _details(StreamProbeResult result) {
    final manifest = result.manifest;
    final ttfb = result.timeToFirstByte;
    final status = result.statusCode;
    final answered = status != null && status >= 200 && status < 300;
    return [
      ('Status', status == null ? 'No response' : '$status ${result.reasonPhrase ?? ''}'.trim()),
      ('Format', _formatLabel(result)),
      if (manifest != null) ('Stream', _streamLabel(manifest)),
      if (manifest != null && manifest.isMaster && (manifest.audioTracks > 0 || manifest.subtitleTracks > 0))
        ('Tracks', _tracksLabel(manifest)),
      if (manifest?.encryption != null) ('Encryption', manifest!.drm ? '${manifest.encryption} (DRM)' : manifest.encryption!),
      if (status != null) ('Content type', result.contentType ?? 'Not sent'),
      if (result.contentLength != null) ('Size', formatDataSize(result.contentLength!)),
      // Seeking means nothing for a web page or a server that answered with an error.
      if (answered && result.kind != StreamKind.webPage) ('Seeking', _seekLabel(result)),
      if (ttfb != null) ('Response time', _responseTime(ttfb)),
      if (result.server != null) ('Server', result.server!),
      ('Address', _readableUrl(result.finalUrl)),
    ];
  }

  static String _responseTime(Duration ttfb) => ttfb.inMilliseconds < 1000
      ? '${ttfb.inMilliseconds}\u00A0ms'
      : '${(ttfb.inMilliseconds / 1000).toStringAsFixed(1)}\u00A0s';

  static String _streamLabel(StreamManifestInfo manifest) {
    final duration = manifest.duration;
    return switch (manifest.isLive) {
      true => 'Live',
      false when duration != null && duration > Duration.zero => 'On demand · ${formatStreamDuration(duration)}',
      false => 'On demand',
      null when duration != null && duration > Duration.zero => 'At least ${formatStreamDuration(duration)}',
      null => 'Unknown',
    };
  }

  static String _tracksLabel(StreamManifestInfo manifest) {
    String count(int n, String noun) => n == 1 ? '1 $noun' : '$n ${noun}s';
    return [
      if (manifest.audioTracks > 0) count(manifest.audioTracks, 'audio track'),
      if (manifest.subtitleTracks > 0) count(manifest.subtitleTracks, 'subtitle track'),
    ].join(' · ');
  }

  static String _seekLabel(StreamProbeResult result) {
    if (result.kind == StreamKind.hls || result.kind == StreamKind.dash) {
      return result.manifest?.isLive == true ? 'Within the live window' : 'Supported';
    }
    return switch (result.seekable) {
      true => 'Supported',
      false => 'Not supported',
      null => result.acceptsRanges == true ? 'Advertised, not confirmed' : 'Unknown',
    };
  }

  Widget _variantRow(StreamVariant variant) {
    final height = variant.height;
    final title = height == null
        ? 'Audio only'
        : '${height}p${variant.width == null ? '' : ' · ${variant.width}×$height'}';
    final details = [
      if (variant.bandwidth != null) formatBitrate(variant.bandwidth!),
      if (variant.frameRate != null) '${_fps(variant.frameRate!)} fps',
      if (variant.codecs != null) variant.codecs!.replaceAll(',', ', '),
    ];
    return DovoLibraryRow(
      leading: DovoIconTile(
        height != null && height >= 2160
            ? DovoIcons.quality4k
            : height != null && height >= 720
                ? DovoIcons.qualityHd
                : height == null
                    ? DovoIcons.audio
                    : DovoIcons.qualitySd,
      ),
      title: title,
      subtitle: details.isEmpty ? null : details.join(' · '),
      subtitleMaxLines: 2,
    );
  }

  static String _fps(double fps) => fps == fps.roundToDouble() ? fps.toStringAsFixed(0) : fps.toStringAsFixed(2);

  Widget _redirectRow(StreamRedirect redirect) {
    return DovoLibraryRow(
      leading: const DovoIconTile(DovoIcons.route),
      title: '${redirect.statusCode} ${_redirectName(redirect.statusCode)}',
      subtitle: _readableUrl(redirect.to),
      subtitleMaxLines: 3,
    );
  }

  static String _redirectName(int status) => switch (status) {
        301 => 'Moved permanently',
        302 => 'Found',
        303 => 'See other',
        307 => 'Temporary redirect',
        308 => 'Permanent redirect',
        _ => 'Redirect',
      };
}

/// The address with `%20` and friends decoded, as people type it.
String _readableUrl(Uri url) {
  final text = url.toString();
  try {
    return Uri.decodeFull(text);
  } on ArgumentError {
    return text;
  } on FormatException {
    // Percent-encoded bytes that aren't UTF-8.
    return text;
  }
}

String? _hostOf(MediaRef media) {
  final host = Uri.tryParse(media.pathOrUri)?.host ?? '';
  return host.isEmpty ? null : host;
}

/// `HLS master playlist`, `MP4 video`, `Web page`, …
String _formatLabel(StreamProbeResult result) {
  final container = result.container;
  return switch (result.kind) {
    StreamKind.hls => result.manifest?.isMaster == true ? 'HLS master playlist' : 'HLS playlist',
    StreamKind.dash => 'DASH manifest',
    StreamKind.video => container == null ? 'Video file' : '$container video',
    StreamKind.audio => container == null ? 'Audio file' : 'Audio ($container)',
    StreamKind.webPage => 'Web page',
    StreamKind.unknown => result.statusCode == null ? 'Unknown (no response)' : 'Unknown',
  };
}

typedef _VerdictStyle = ({String label, String message, IconData icon, Color color});

_VerdictStyle _verdictStyle(StreamVerdict verdict) => switch (verdict) {
      StreamVerdict.playable => (
          label: 'Playable',
          message: 'This link should play in Dovo.',
          icon: DovoIcons.checkCircle,
          color: DovoColors.success,
        ),
      StreamVerdict.mightNotPlay => (
          label: 'Might not play',
          message: 'It may play, but check the warnings below.',
          icon: DovoIcons.warning,
          color: DovoColors.warning,
        ),
      StreamVerdict.notPlayable => (
          label: 'Not playable',
          message: "This link won't play as it is. See what we found below.",
          icon: DovoIcons.error,
          color: DovoColors.errorLight,
        ),
    };

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.result, required this.title, required this.onPlay});

  final StreamProbeResult result;
  final String title;
  final VoidCallback onPlay;

  String get _summary {
    final manifest = result.manifest;
    final parts = <String>[_formatLabel(result)];
    if (manifest != null) {
      if (manifest.isLive == true) parts.add('Live');
      if (manifest.isLive == false && manifest.duration != null && manifest.duration! > Duration.zero) {
        parts.add(formatStreamDuration(manifest.duration!));
      }
      final heights = manifest.variants.map((v) => v.height).whereType<int>();
      if (manifest.variants.isNotEmpty) {
        parts.add(manifest.variants.length == 1 ? '1 quality level' : '${manifest.variants.length} quality levels');
      }
      if (heights.isNotEmpty) parts.add('up to ${heights.reduce((a, b) => a > b ? a : b)}p');
    } else if (result.kind == StreamKind.video || result.kind == StreamKind.audio) {
      if (result.contentLength != null) parts.add(formatDataSize(result.contentLength!));
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final verdict = result.verdict;
    final style = _verdictStyle(verdict);
    return DovoSurface(
      color: DovoColors.surface,
      shadow: DovoShadow.subtle,
      padding: const EdgeInsets.all(DovoRowMetrics.inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DovoIconTile(style.icon, color: style.color, size: 40),
              const SizedBox(width: DovoSpacing.md),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      label: 'Verdict: ${style.label}',
                      excludeSemantics: true,
                      child: DovoBadge(style.label, color: style.color),
                    ),
                    const SizedBox(height: 6),
                    Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: DovoTextStyles.headline),
                    const SizedBox(height: 2),
                    Text(_summary, maxLines: 3, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.md),
          Text(style.message, style: DovoTextStyles.bodySecondary),
          if (verdict != StreamVerdict.notPlayable) ...[
            const SizedBox(height: DovoSpacing.lg),
            // Full width on phones; a capped, start-aligned button on wide layouts.
            LayoutBuilder(
              builder: (context, constraints) => Align(
                alignment: AlignmentDirectional.centerStart,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: constraints.maxWidth < 400 ? double.infinity : 320),
                  child: verdict == StreamVerdict.playable
                      ? DovoButton.primary(
                          label: 'Play in Dovo',
                          icon: DovoIcons.play,
                          expand: true,
                          onPressed: onPlay,
                        )
                      : DovoButton.secondary(
                          label: 'Play anyway',
                          icon: DovoIcons.play,
                          expand: true,
                          onPressed: onPlay,
                        ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CheckingCard extends StatelessWidget {
  const _CheckingCard({required this.host, required this.onCancel});

  final String? host;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final cancel = DovoButton.ghost(label: 'Cancel', size: DovoButtonSize.sm, onPressed: onCancel);
    return DovoSurface(
      color: DovoColors.surface,
      // 12 pt to what it draws on every side; the Cancel label too, not its padding.
      padding: EdgeInsetsDirectional.fromSTEB(
        DovoRowMetrics.inset,
        DovoRowMetrics.inset,
        DovoRowMetrics.endInset(context, cancel),
        DovoRowMetrics.inset,
      ),
      child: Row(
        children: [
          const DovoSpinner(size: 22, semanticLabel: 'Checking link'),
          const SizedBox(width: DovoSpacing.md),
          // The host on a line of its own: a domain has nowhere to wrap and would break mid-word.
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Contacting the server…',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: DovoTextStyles.body,
                ),
                if (host != null)
                  Text(
                    host!,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.caption,
                  ),
              ],
            ),
          ),
          const SizedBox(width: DovoSpacing.sm),
          cancel,
        ],
      ),
    );
  }
}

class _IssueRow extends StatelessWidget {
  const _IssueRow({required this.issue});

  final StreamIssue issue;

  @override
  Widget build(BuildContext context) {
    final (icon, color, label) = switch (issue.level) {
      StreamIssueLevel.error => (DovoIcons.error, DovoColors.errorLight, 'Problem'),
      StreamIssueLevel.warning => (DovoIcons.warning, DovoColors.warning, 'Warning'),
      StreamIssueLevel.info => (DovoIcons.info, DovoColors.primaryLight, 'Note'),
    };
    return Semantics(
      label: '$label: ${issue.message}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.all(DovoRowMetrics.inset),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 18, color: color)),
            const SizedBox(width: 10),
            Expanded(child: Text(issue.message, style: DovoTextStyles.body)),
          ],
        ),
      ),
    );
  }
}
