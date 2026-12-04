// Small text parts the inspector panels share: section headings, captions, the message a panel
// shows instead of its rows, and the quiet note with an icon.

import 'package:flutter/widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// The style of panel captions and hints.
TextStyle get panelCaptionStyle => DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary);

/// A section heading, [gap] above the rows it heads.
class PanelHeading extends StatelessWidget {
  /// Creates a heading.
  const PanelHeading(this.text, {super.key, this.gap = DovoSpacing.sm});

  /// The heading.
  final String text;

  /// Space under the heading.
  final double gap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(bottom: gap),
        child: Semantics(
          header: true,
          child: Text(
            text,
            style: DovoTextStyles.body
                .copyWith(fontFamily: DovoFonts.family, fontWeight: FontWeight.w600, color: DovoColors.textSecondary, fontSize: 13),
          ),
        ),
      );
}

/// A caption under a row.
class PanelCaption extends StatelessWidget {
  /// Creates a caption.
  const PanelCaption(this.text, {super.key});

  /// The caption.
  final String text;

  @override
  Widget build(BuildContext context) => Text(text, style: panelCaptionStyle);
}

/// What a panel shows instead of its rows (its clip is gone).
class PanelMessage extends StatelessWidget {
  /// Creates a message.
  const PanelMessage(this.text, {super.key});

  /// The message.
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(DovoSpacing.lg),
        child: Align(alignment: Alignment.topLeft, child: Text(text, style: panelCaptionStyle)),
      );
}

/// A quiet explanation with an icon (locked lane, muted audio, denied microphone), [gap] above
/// what follows.
class PanelNote extends StatelessWidget {
  /// Creates a note.
  const PanelNote({super.key, required this.text, required this.icon, this.gap = 0});

  /// The explanation.
  final String text;

  /// The icon before it.
  final IconData icon;

  /// Space under the note.
  final double gap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(bottom: gap),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: DovoColors.surfaceElevatedHigher,
            borderRadius: DovoRadius.controlAll,
            border: Border.fromBorderSide(DovoBorders.hairline),
          ),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(padding: const EdgeInsets.only(top: 1), child: DovoIcon(icon, size: 16, color: DovoColors.warning)),
              const SizedBox(width: 8),
              Expanded(child: Text(text, style: panelCaptionStyle.copyWith(color: DovoColors.textPrimary))),
            ]),
          ),
        ),
      );
}
