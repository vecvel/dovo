// OWNER: AIS-17
//
// One line of the transcript view (AI_STUDIO_PLAN §4.3 U11):
//
//   ▌ 00:01:12.08   [Speaker]  [Emotion]                       ✓
//   ▌ The caption's rich text (up to four lines; the §4.1 display rules)
//   ▌ [Bebas · 120%]
//
// * The timestamp is its own button: a tap seeks exactly to the cue's start (the transcript keeps
//   the player paused). The rest of the row opens the rich editor, or toggles the line while line
//   selection is on. Long-press (or Shift-click) starts line selection.
// * The bar and the background mark the line under the playhead; they listen to the view's
//   `current` notifier, so the playhead never rebuilds the list.
// * Rows have exact extents ([TranscriptRowMetrics]) so 3,000 lines scroll lazily and any line's
//   offset is known without building the lines above it.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show HardwareKeyboard;
import 'package:flutter/widgets.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/transcript_strings.dart';
import 'rich_cue_controller.dart';

/// The timestamp of [t] on [rate]: `00:01:12.08` (hours, minutes, seconds, frames; tabular).
String transcriptTimestamp(TimeUs t, FrameRate rate) {
  final k = rate.frameIndexOf(t < 0 ? 0 : t);
  final perSecond = math.max(1, (rate.num / rate.den).round());
  final total = k ~/ perSecond;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(total ~/ 3600)}:${two((total % 3600) ~/ 60)}:${two(total % 60)}.${two(k % perSecond)}';
}

/// The speaker name of [cue] in [speakers], or null.
String? speakerNameOf(SubtitleCue cue, Map<SpeakerId, Speaker> speakers) {
  final id = cue.speaker;
  if (id == null) return null;
  final name = speakers[id]?.name.trim();
  return name == null || name.isEmpty ? null : name;
}

/// The emotion chip label of [cue], or null (none, or neutral).
String? emotionLabelOf(SubtitleCue cue) {
  final e = cue.emotion;
  if (e == null || e.label == EmotionLabel.neutral) return null;
  return TranscriptStrings.emotion(e.label, e.intensity);
}

/// The row text style.
TextStyle get transcriptTextStyle => DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary);

TextStyle get _timestampStyle => DanaviewTextStyles.caption.copyWith(
      fontFamily: DanaviewFonts.family,
      color: DanaviewColors.textSecondary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

/// Row geometry (fixed, so extents are known before rows are built).
abstract final class TranscriptRowLayout {
  /// Vertical margin around a row.
  static const double margin = 1;

  /// Vertical padding inside a row.
  static const double padV = DanaviewSpacing.xxs;

  /// Horizontal padding inside a row.
  static const double padH = DanaviewSpacing.sm;

  /// The current-line bar.
  static const double bar = 3;

  /// Gap after the bar.
  static const double barGap = DanaviewSpacing.sm;

  /// The header line (the timestamp button is a 44 px target).
  static const double header = DanaviewSpacing.controlHeight;

  /// Gap between lines of the row.
  static const double gap = DanaviewSpacing.xxs;

  /// Lines of text shown per row.
  static const int lines = 4;

  /// Rounding slack (sub-pixel line metrics).
  static const double slack = 2;
}

/// Exact row extents for one width and text scale (TextPainter with the rows' spans), cached per
/// cue instance.
class TranscriptRowMetrics {
  /// Metrics for [scaler] and [base] (the inherited text style).
  TranscriptRowMetrics({required this.scaler, required this.base});

  /// The text scaler.
  final TextScaler scaler;

  /// The inherited style.
  final TextStyle base;

  final Map<SubtitleCue, double> _cache = Map<SubtitleCue, double>.identity();
  double _width = 0;
  double? _badge;

  /// The cross-axis extent of the list (text wraps at it minus the row chrome).
  double get width => _width;
  set width(double w) {
    if (w == _width) return;
    _width = w;
    _cache.clear();
  }

  double get _textWidth =>
      math.max(1, _width - 2 * TranscriptRowLayout.padH - TranscriptRowLayout.bar - TranscriptRowLayout.barGap);

  double _textHeight(SubtitleCue cue) {
    final tp = TextPainter(
      text: buildCueDisplaySpan(text: cue.text, spans: cue.spans, base: base.merge(transcriptTextStyle)),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: TranscriptRowLayout.lines,
      ellipsis: '…',
    )..layout(maxWidth: _textWidth);
    final h = tp.height;
    tp.dispose();
    return h;
  }

  /// The height of the style badge line.
  double get badgeHeight => _badge ??= () {
        final tp = TextPainter(
          text: TextSpan(text: 'Ag', style: base.merge(const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, height: 1.3))),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
          maxLines: 1,
        )..layout();
        final h = tp.height + 4;
        tp.dispose();
        return h.ceilToDouble() + 1;
      }();

  /// The extent of [cue]'s row.
  double extentOf(SubtitleCue cue) => _cache[cue] ??= 2 * TranscriptRowLayout.margin +
      2 * TranscriptRowLayout.padV +
      TranscriptRowLayout.header +
      _textHeight(cue) +
      (cueStyleBadges(cue).isEmpty ? 0 : TranscriptRowLayout.gap + badgeHeight) +
      TranscriptRowLayout.gap +
      TranscriptRowLayout.slack;

  /// The offset of row [index] of [cues] from the first row's top.
  double offsetOf(List<SubtitleCue> cues, int index) {
    var y = 0.0;
    for (var i = 0; i < index && i < cues.length; i++) {
      y += extentOf(cues[i]);
    }
    return y;
  }
}

/// One transcript line (see the file header).
class TranscriptRow extends StatelessWidget {
  /// Creates the row.
  const TranscriptRow({
    super.key,
    required this.index,
    required this.cue,
    required this.rate,
    required this.current,
    required this.metrics,
    this.speaker,
    this.emotion,
    this.selecting = false,
    this.selected = false,
    this.activeMatch = false,
    this.marks = const [],
    required this.onSeek,
    required this.onTap,
    required this.onLongPress,
    this.onShiftTap,
  });

  /// The row's index in the list.
  final int index;

  /// The cue.
  final SubtitleCue cue;

  /// The project's frame rate.
  final FrameRate rate;

  /// The index of the line under the playhead.
  final ValueListenable<int?> current;

  /// The list's metrics (the badge line's height).
  final TranscriptRowMetrics metrics;

  /// The speaker name, or null.
  final String? speaker;

  /// The emotion label, or null.
  final String? emotion;

  /// Whether line selection is on.
  final bool selecting;

  /// Whether this line is selected.
  final bool selected;

  /// Whether this line holds the active find match.
  final bool activeMatch;

  /// Find matches in the text (UTF-16 ranges).
  final List<TextRange> marks;

  /// Seeks to the cue's start (the timestamp).
  final VoidCallback onSeek;

  /// A tap on the line (edit, or toggle while selecting).
  final VoidCallback onTap;

  /// A long-press (starts line selection).
  final VoidCallback onLongPress;

  /// A Shift-click (extends line selection); null falls back to [onTap].
  final VoidCallback? onShiftTap;

  @override
  Widget build(BuildContext context) {
    final timestamp = transcriptTimestamp(cue.start, rate);
    final badges = cueStyleBadges(cue);
    final label = TranscriptStrings.rowLabel(timestamp, speaker, emotion, cue.text);
    final text = buildCueDisplaySpan(text: cue.text, spans: cue.spans, base: transcriptTextStyle, marks: marks);
    return ValueListenableBuilder<int?>(
      valueListenable: current,
      builder: (context, current, _) {
        final isCurrent = current == index;
        final background = selected
            ? DanaviewColors.primaryTonal
            : isCurrent
                ? DanaviewColors.primarySoft
                : activeMatch
                    ? DanaviewColors.highlightTile
                    : null;
        return Semantics(
          value: [if (isCurrent) TranscriptStrings.current, if (selected) TranscriptStrings.selected].join(', '),
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: TranscriptRowLayout.margin),
            decoration: BoxDecoration(color: background, borderRadius: DanaviewRadius.controlAll),
            child: DanaviewPressable(
              onTap: () {
                final shift = onShiftTap;
                if (shift != null && HardwareKeyboard.instance.isShiftPressed) {
                  shift();
                } else {
                  onTap();
                }
              },
              onLongPress: onLongPress,
              borderRadius: DanaviewRadius.controlAll,
              selected: selecting ? selected : null,
              semanticLabel: label,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: TranscriptRowLayout.padH, vertical: TranscriptRowLayout.padV),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: TranscriptRowLayout.bar,
                      height: 16,
                      margin: const EdgeInsets.only(top: (TranscriptRowLayout.header - 16) / 2, right: TranscriptRowLayout.barGap),
                      decoration: BoxDecoration(
                        color: isCurrent ? DanaviewColors.primaryLight : DanaviewColors.hairline,
                        borderRadius: DanaviewRadius.xsAll,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            height: TranscriptRowLayout.header,
                            child: Row(
                              children: [
                                DanaviewPressable(
                                  key: ValueKey<String>('transcript.seek.${cue.id}'),
                                  onTap: onSeek,
                                  borderRadius: DanaviewRadius.controlAll,
                                  semanticLabel: TranscriptStrings.seekTo(timestamp),
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(minWidth: 44, minHeight: TranscriptRowLayout.header),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.xxs),
                                      child: Align(
                                        alignment: AlignmentDirectional.centerStart,
                                        widthFactor: 1,
                                        child: ExcludeSemantics(
                                          child: Text(timestamp, maxLines: 1, softWrap: false, style: _timestampStyle),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: DanaviewSpacing.xs),
                                Expanded(
                                  child: ExcludeSemantics(child: TranscriptChips(speaker: speaker, emotion: emotion)),
                                ),
                                if (selecting && selected)
                                  const Padding(
                                    padding: EdgeInsets.only(left: DanaviewSpacing.xs),
                                    child: DanaviewIcon(DanaviewIcons.checkCircle, size: 20, color: DanaviewColors.primaryLight),
                                  ),
                              ],
                            ),
                          ),
                          ExcludeSemantics(
                            child: Text.rich(text, maxLines: TranscriptRowLayout.lines, overflow: TextOverflow.ellipsis),
                          ),
                          if (badges.isNotEmpty) ...[
                            const SizedBox(height: TranscriptRowLayout.gap),
                            SizedBox(
                              height: metrics.badgeHeight,
                              child: ExcludeSemantics(child: _ClippedStrip(children: [for (final b in badges) DanaviewBadge(b, color: DanaviewColors.textSecondary, icon: DanaviewIcons.font)])),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The speaker and emotion chips of a line, in one row clipped to its width (they never wrap or
/// squeeze; the row's semantics label carries them in full).
class TranscriptChips extends StatelessWidget {
  /// Creates the chips.
  const TranscriptChips({super.key, required this.speaker, required this.emotion});

  /// The speaker name, or null.
  final String? speaker;

  /// The emotion label, or null.
  final String? emotion;

  @override
  Widget build(BuildContext context) => _ClippedStrip(children: [
        if (speaker != null) DanaviewBadge(speaker!, color: DanaviewColors.textSecondary, icon: DanaviewIcons.speakers),
        if (emotion != null) DanaviewBadge(emotion!, color: DanaviewColors.textSecondary, icon: DanaviewIcons.emoji),
      ]);
}

/// A single line of [children] at their natural widths, clipped at the end of the space it gets.
class _ClippedStrip extends StatelessWidget {
  const _ClippedStrip({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    return ClipRect(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const NeverScrollableScrollPhysics(),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(width: DanaviewSpacing.xs),
              children[i],
            ],
          ],
        ),
      ),
    );
  }
}
