// OWNER: UX-39
//
// The settings layout of an editor's export sheet: preset chips, a summary card, notices, the
// media's own sections (custom settings, captions), where to save, switches, an inline problem and
// the primary button. Every part comes from the caller as plain data (labels, choices, keys,
// callbacks) or as a section built from the pieces below; the layout knows no media type, so a new
// editor plugs in its own formats, options and preview without changing it.
//
// Text wraps instead of truncating, so nothing overflows from 280 px at a text scale of 1.35.

import 'package:flutter/widgets.dart';

import '../components/dovo_button.dart';
import '../components/dovo_button_bar.dart';
import '../components/dovo_chips.dart';
import '../components/dovo_menu.dart';
import '../components/dovo_sheet.dart';
import '../components/dovo_surface.dart';
import '../components/dovo_switch.dart';
import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// Text styles of the editors' flow sheets (export, auto captions): Figtree only.
abstract final class DovoFlowText {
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

/// One chip of a choice row.
@immutable
final class DovoExportChoice {
  /// Creates the choice.
  const DovoExportChoice({required this.label, required this.selected, required this.onTap, this.key});

  /// Chip label.
  final String label;

  /// Whether it is the chosen one.
  final bool selected;

  /// Chooses it.
  final VoidCallback onTap;

  /// Key of the chip.
  final Key? key;
}

/// A switch of the sheet ("Keep a copy").
@immutable
final class DovoExportToggle {
  /// Creates the switch.
  const DovoExportToggle({required this.title, required this.value, required this.onChanged, this.subtitle, this.key});

  /// Title.
  final String title;

  /// Second line, or null.
  final String? subtitle;

  /// Value.
  final bool value;

  /// Edits.
  final ValueChanged<bool> onChanged;

  /// Key of the row.
  final Key? key;
}

/// What a notice is about.
enum DovoExportNoticeKind {
  /// Something the settings changed or can't do: one line and at most one small action.
  info,

  /// A problem that stops the export (low storage): a line, a detail line and full-size actions.
  problem,
}

/// An action of a notice.
@immutable
final class DovoExportNoticeAction {
  /// Creates the action.
  const DovoExportNoticeAction({required this.label, required this.onPressed, this.key});

  /// Button label.
  final String label;

  /// Runs it.
  final VoidCallback onPressed;

  /// Key of the button.
  final Key? key;
}

/// Chips of a choice row: one line that scrolls sideways ([DovoChipGroup]).
class DovoExportChoices extends StatelessWidget {
  /// Creates the row of [choices].
  const DovoExportChoices({super.key, required this.choices});

  /// The chips.
  final List<DovoExportChoice> choices;

  @override
  Widget build(BuildContext context) => DovoChipGroup(
        children: [
          for (final c in choices) DovoChoiceChip(key: c.key, label: c.label, selected: c.selected, onTap: c.onTap),
        ],
      );
}

/// A labelled setting: [label], the control and an optional [caption] under it.
class DovoExportOptionRow extends StatelessWidget {
  /// Creates the row.
  const DovoExportOptionRow({super.key, required this.label, required this.child, this.caption});

  /// Label.
  final String label;

  /// The control.
  final Widget child;

  /// Caption under the control, or null.
  final String? caption;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: DovoSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: DovoFlowText.section),
            const SizedBox(height: DovoSpacing.xs),
            child,
            if (caption != null) ...[
              const SizedBox(height: DovoSpacing.xs),
              Text(caption!, style: DovoFlowText.caption),
            ],
          ],
        ),
      );
}

/// The summary card: what the export makes, a note with its icon, and "Edit settings".
class DovoExportSummary extends StatelessWidget {
  /// Creates the card.
  const DovoExportSummary({
    super.key,
    required this.text,
    required this.note,
    required this.noteIcon,
    this.textKey,
    this.noteKey,
    this.editLabel,
    this.onEdit,
    this.editKey,
  });

  /// What the export makes ("1920×1080 · 30 fps · H.264 · about 85 MB").
  final String text;

  /// The note under it.
  final String note;

  /// The note's icon.
  final IconData noteIcon;

  /// Key of [text].
  final Key? textKey;

  /// Key of [note].
  final Key? noteKey;

  /// "Edit settings", or null for no button.
  final String? editLabel;

  /// Opens the settings.
  final VoidCallback? onEdit;

  /// Key of the edit button.
  final Key? editKey;

  @override
  Widget build(BuildContext context) {
    return DovoSurface(
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, key: textKey, style: DovoFlowText.headline),
          const SizedBox(height: DovoSpacing.xs),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: DovoIcon(noteIcon, size: 16, color: DovoColors.textSecondary),
              ),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(
                child: Text(note, key: noteKey, style: DovoFlowText.caption.copyWith(color: DovoColors.textSecondary)),
              ),
            ],
          ),
          if (editLabel != null) ...[
            const SizedBox(height: DovoSpacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: DovoButton.ghost(
                key: editKey,
                label: editLabel!,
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

/// A notice card: an icon, the [text] and its actions (see [DovoExportNoticeKind]).
class DovoExportNotice extends StatelessWidget {
  /// Creates the notice.
  const DovoExportNotice({
    super.key,
    required this.icon,
    required this.text,
    this.kind = DovoExportNoticeKind.info,
    this.detail,
    this.actions = const [],
  });

  /// The icon.
  final IconData icon;

  /// What it says.
  final String text;

  /// Info or problem.
  final DovoExportNoticeKind kind;

  /// The detail line of a problem, or null.
  final String? detail;

  /// What the person can do about it.
  final List<DovoExportNoticeAction> actions;

  @override
  Widget build(BuildContext context) {
    final problem = kind == DovoExportNoticeKind.problem;
    return DovoSurface(
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: DovoIcon(icon, size: 18, color: DovoColors.warning),
              ),
              const SizedBox(width: DovoSpacing.sm),
              Expanded(
                child: problem
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(text, style: DovoFlowText.body),
                          if (detail != null) ...[
                            const SizedBox(height: 2),
                            Text(detail!, style: DovoFlowText.caption),
                          ],
                        ],
                      )
                    : Text(text, style: DovoFlowText.secondary),
              ),
            ],
          ),
          if (problem) ...[
            const SizedBox(height: DovoSpacing.md),
            DovoButtonBar(
              children: [
                for (final a in actions) DovoButton.secondary(key: a.key, label: a.label, onPressed: a.onPressed),
              ],
            ),
          ] else
            for (final a in actions) ...[
              const SizedBox(height: DovoSpacing.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: DovoButton.secondary(key: a.key, label: a.label, size: DovoButtonSize.sm, onPressed: a.onPressed),
              ),
            ],
        ],
      ),
    );
  }
}

/// The settings layout of an export sheet.
class DovoExportLayout<T> extends StatelessWidget {
  /// Creates the layout.
  const DovoExportLayout({
    super.key,
    required this.presetsLabel,
    required this.presets,
    required this.summary,
    required this.destinationLabel,
    required this.destination,
    required this.destinations,
    required this.onDestination,
    required this.actionLabel,
    required this.actionIcon,
    required this.onAction,
    this.notices = const [],
    this.sections = const [],
    this.toggles = const [],
    this.issue,
    this.destinationKey,
    this.actionKey,
  });

  /// Label of the presets.
  final String presetsLabel;

  /// The preset chips.
  final List<DovoExportChoice> presets;

  /// The summary card ([DovoExportSummary]).
  final Widget summary;

  /// Notices under the summary ([DovoExportNotice]).
  final List<Widget> notices;

  /// The media's own sections (custom settings, captions), each after a large gap.
  final List<Widget> sections;

  /// Label of the destination.
  final String destinationLabel;

  /// Where the export goes.
  final T destination;

  /// The destinations.
  final List<DovoOption<T>> destinations;

  /// Changes the destination.
  final ValueChanged<T> onDestination;

  /// Key of the destination control.
  final Key? destinationKey;

  /// Switches under the destination.
  final List<DovoExportToggle> toggles;

  /// A problem that stops the export ([DovoExportNotice] of kind problem), or null.
  final Widget? issue;

  /// The primary button's label.
  final String actionLabel;

  /// The primary button's icon.
  final IconData actionIcon;

  /// Starts the export; null while it can't.
  final VoidCallback? onAction;

  /// Key of the primary button.
  final Key? actionKey;

  @override
  Widget build(BuildContext context) {
    // The settings scroll; the action stays pinned under them (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        DovoButton.primary(
          key: actionKey,
          label: actionLabel,
          icon: actionIcon,
          expand: true,
          onPressed: onAction,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(presetsLabel, style: DovoFlowText.section),
          const SizedBox(height: DovoSpacing.sm),
          DovoExportChoices(choices: presets),
          const SizedBox(height: DovoSpacing.md),
          summary,
          for (final notice in notices) ...[
            const SizedBox(height: DovoSpacing.sm),
            notice,
          ],
          for (final section in sections) ...[
            const SizedBox(height: DovoSpacing.lg),
            section,
          ],
          const SizedBox(height: DovoSpacing.lg),
          Text(destinationLabel, style: DovoFlowText.section),
          const SizedBox(height: DovoSpacing.sm),
          DovoSegmentedControl<T>(
            key: destinationKey,
            value: destination,
            options: destinations,
            onChanged: onDestination,
          ),
          for (final t in toggles) ...[
            const SizedBox(height: DovoSpacing.xs),
            DovoSwitchRow(key: t.key, title: t.title, subtitle: t.subtitle, value: t.value, onChanged: t.onChanged),
          ],
          if (issue != null) ...[
            const SizedBox(height: DovoSpacing.md),
            issue!,
          ],
        ],
      ),
    );
  }
}
