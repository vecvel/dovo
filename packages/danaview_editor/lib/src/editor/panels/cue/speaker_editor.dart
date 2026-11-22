// OWNER: AIS-18
//
// Speakers of a subtitle track (AI_STUDIO_PLAN §4.3 U13, D-59):
//
// * [SpeakerRow]: the cue section's speaker picker (No speaker + the track's speakers;
//   `AssignSpeaker`) and "Edit speakers…".
// * [showSpeakerEditor]: the speaker table editor in a sheet. Rename, change colour (cycles the
//   speaker palette), add, merge into another speaker (its lines move there) and delete (its lines
//   lose their speaker) are drafted, then Save applies one `SetTrackSpeakers` (one history entry).
// * [showSpeakerPicker]: sets the speaker of several selected transcript lines (`AssignSpeaker`).
// Names and line text are never logged (rule 30).

import 'package:flutter/services.dart' show TextCapitalization;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show speakerColorOf, speakerPalette;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show AssignSpeaker, SetTrackSpeakers, newSpeakerId;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/rich_text_strings.dart';
import '../../editor_scope.dart';
import 'cue_override_rows.dart' show CueSectionKeys, cueLabelStyle, cueValueStyle;

/// The keys of the speaker surfaces (tests).
abstract final class SpeakerEditorKeys {
  /// The editor sheet.
  static const ValueKey<String> editor = ValueKey<String>('speakers.editor');

  /// The picker sheet.
  static const ValueKey<String> picker = ValueKey<String>('speakers.picker');

  /// The name field of row [i].
  static ValueKey<String> name(int i) => ValueKey<String>('speakers.name.$i');

  /// The colour button of row [i].
  static ValueKey<String> colour(int i) => ValueKey<String>('speakers.colour.$i');

  /// The menu of row [i].
  static ValueKey<String> menu(int i) => ValueKey<String>('speakers.menu.$i');

  /// Add speaker.
  static const ValueKey<String> add = ValueKey<String>('speakers.add');

  /// Save.
  static const ValueKey<String> save = ValueKey<String>('speakers.save');

  /// Cancel.
  static const ValueKey<String> cancel = ValueKey<String>('speakers.cancel');

  /// The problem line.
  static const ValueKey<String> problem = ValueKey<String>('speakers.problem');

  /// A picker option ('' for No speaker, else the speaker id).
  static ValueKey<String> option(String id) => ValueKey<String>('speakers.option.$id');
}

// -------------------------------------------------------------------------------------------------
// Draft
// -------------------------------------------------------------------------------------------------

/// One drafted speaker ([newSpeakerId] for one added in the draft).
@immutable
final class SpeakerDraftEntry {
  /// Creates an entry.
  const SpeakerDraftEntry({required this.id, required this.name, required this.colorIndex});

  /// The id.
  final SpeakerId id;

  /// The name.
  final String name;

  /// The palette index.
  final int colorIndex;

  /// A copy.
  SpeakerDraftEntry copyWith({String? name, int? colorIndex}) =>
      SpeakerDraftEntry(id: id, name: name ?? this.name, colorIndex: colorIndex ?? this.colorIndex);
}

/// The speaker table being edited; [command] turns it into one `SetTrackSpeakers`.
final class SpeakerTableDraft {
  /// A draft of [track]'s table.
  SpeakerTableDraft(this.track, List<Speaker> speakers)
      : _original = List.unmodifiable(speakers),
        entries = [for (final s in speakers) SpeakerDraftEntry(id: s.id, name: s.name, colorIndex: s.colorIndex)];

  /// The lane.
  final TrackId track;

  final List<Speaker> _original;

  /// The drafted rows, in order.
  final List<SpeakerDraftEntry> entries;

  /// Old speaker → the existing speaker whose lines it joins.
  final Map<SpeakerId, SpeakerId> merges = {};

  /// Adds a speaker named "Speaker n" with the next palette colour.
  void add() {
    final used = {for (final e in entries) e.colorIndex % speakerPalette.length};
    var colour = 0;
    while (used.contains(colour) && colour < speakerPalette.length - 1) {
      colour++;
    }
    entries.add(SpeakerDraftEntry(id: newSpeakerId, name: RichTextStrings.speakerN(entries.length + 1), colorIndex: colour));
  }

  /// Renames row [i].
  void rename(int i, String name) => entries[i] = entries[i].copyWith(name: name);

  /// Moves row [i] to the next palette colour.
  void nextColour(int i) => entries[i] = entries[i].copyWith(colorIndex: (entries[i].colorIndex + 1) % speakerPalette.length);

  /// Deletes row [i] (its lines lose their speaker).
  void delete(int i) {
    final gone = entries.removeAt(i).id;
    merges.removeWhere((from, to) => to == gone);
  }

  /// Merges row [i] into row [into] (its lines move there). Only saved speakers merge.
  void mergeInto(int i, int into) {
    final from = entries[i].id;
    final to = entries[into].id;
    if (from == newSpeakerId || to == newSpeakerId || from == to) return;
    for (final k in [...merges.keys]) {
      if (merges[k] == from) merges[k] = to;
    }
    merges[from] = to;
    entries.removeAt(i);
  }

  /// Why the draft can't be saved, or null.
  String? get problem {
    if (entries.any((e) => e.name.trim().isEmpty)) return RichTextStrings.blankName;
    if (entries.length > maxSpeakersPerTrack) return RichTextStrings.tooMany(maxSpeakersPerTrack);
    return null;
  }

  /// The command that saves the draft, or null when nothing changed (or it can't be saved).
  SetTrackSpeakers? command() {
    if (problem != null) return null;
    final speakers = [for (final e in entries) Speaker(id: e.id, name: e.name.trim(), colorIndex: e.colorIndex)];
    if (merges.isEmpty && _listEquals(speakers, _original)) return null;
    return SetTrackSpeakers(track, speakers, merge: Map.of(merges));
  }

  static bool _listEquals(List<Speaker> a, List<Speaker> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

// -------------------------------------------------------------------------------------------------
// The cue section's row
// -------------------------------------------------------------------------------------------------

/// The speaker picker of [cue] on [track] and "Edit speakers…".
class SpeakerRow extends ConsumerWidget {
  /// Creates the row.
  const SpeakerRow({super.key, required this.track, required this.cue, required this.ready});

  /// The lane.
  final Track track;

  /// The cue.
  final SubtitleCue cue;

  /// Whether the row edits.
  final bool ready;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final speakers = (track.subtitle ?? const SubtitleTrackData()).speakers;
    final current = cue.speaker?.value ?? '';
    final id = EditorScope.idOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(RichTextStrings.speaker, maxLines: 1, overflow: TextOverflow.ellipsis, style: cueLabelStyle),
          const SizedBox(height: DanaviewSpacing.xs),
          Wrap(
            spacing: DanaviewSpacing.sm,
            runSpacing: DanaviewSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DanaviewDropdown<String>(
                key: CueSectionKeys.row('speaker'),
                value: current,
                enabled: ready,
                icon: DanaviewIcons.speakers,
                tooltip: RichTextStrings.speaker,
                options: [
                  const DanaviewOption<String>(value: '', label: RichTextStrings.noSpeaker),
                  for (final s in speakers) DanaviewOption<String>(value: s.id.value, label: s.name),
                ],
                onChanged: (v) {
                  if (v == current) return;
                  ref.read(editorControllerProvider(id).notifier).apply(AssignSpeaker({cue.id}, v.isEmpty ? null : SpeakerId(v)));
                },
              ),
              DanaviewButton.ghost(
                key: CueSectionKeys.row('editSpeakers'),
                label: RichTextStrings.editSpeakers,
                size: DanaviewButtonSize.sm,
                onPressed: ready ? () => showSpeakerEditor(context, projectId: id, track: track.id) : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------------------------------------------
// The editor sheet
// -------------------------------------------------------------------------------------------------

/// Opens the speaker table editor of [track].
Future<void> showSpeakerEditor(BuildContext context, {required ProjectId projectId, required TrackId track}) => showDanaviewSheet<void>(
      context,
      title: RichTextStrings.speakers,
      builder: (_) => EditorScope(projectId: projectId, child: SpeakerEditorSheet(track: track)),
    );

/// The content of [showSpeakerEditor].
class SpeakerEditorSheet extends ConsumerStatefulWidget {
  /// Creates the sheet content.
  const SpeakerEditorSheet({super.key, required this.track});

  /// The lane.
  final TrackId track;

  @override
  ConsumerState<SpeakerEditorSheet> createState() => SpeakerEditorSheetState();
}

/// The state of [SpeakerEditorSheet] (public for tests: the draft).
class SpeakerEditorSheetState extends ConsumerState<SpeakerEditorSheet> {
  SpeakerTableDraft? _draft;
  final List<TextEditingController> _names = [];
  bool _tried = false;

  /// The draft (tests).
  SpeakerTableDraft get draft => _draft!;

  Track? _lane() {
    final project = ref.read(editorControllerProvider(EditorScope.idOf(context))).project;
    return project?.tracks.where((t) => t.id == widget.track).firstOrNull;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_draft != null) return;
    final lane = _lane();
    _draft = SpeakerTableDraft(widget.track, (lane?.subtitle ?? const SubtitleTrackData()).speakers);
    _syncNames();
  }

  void _syncNames() {
    final entries = draft.entries;
    while (_names.length > entries.length) {
      _names.removeLast().dispose();
    }
    for (var i = 0; i < entries.length; i++) {
      if (i < _names.length) {
        if (_names[i].text != entries[i].name) _names[i].text = entries[i].name;
      } else {
        _names.add(TextEditingController(text: entries[i].name));
      }
    }
  }

  @override
  void dispose() {
    for (final c in _names) {
      c.dispose();
    }
    super.dispose();
  }

  void _edit(void Function(SpeakerTableDraft d) change) {
    setState(() {
      change(draft);
      _syncNames();
    });
  }

  void _save() {
    setState(() => _tried = true);
    if (draft.problem != null) return;
    final command = draft.command();
    if (command != null) ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier).apply(command);
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final lane = _lane();
    final entries = draft.entries;
    final counts = <SpeakerId, int>{};
    for (final i in lane?.items ?? const <TimelineItem>[]) {
      if (i is SubtitleCue && i.speaker != null) counts[i.speaker!] = (counts[i.speaker!] ?? 0) + 1;
    }
    final problem = _tried ? draft.problem : null;
    return Column(
      key: SpeakerEditorKeys.editor,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.sm),
                    child: Text(RichTextStrings.noSpeakers, style: cueValueStyle),
                  ),
                for (var i = 0; i < entries.length; i++) _row(i, entries, counts),
              ],
            ),
          ),
        ),
        const SizedBox(height: DanaviewSpacing.xs),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: DanaviewButton.ghost(
            key: SpeakerEditorKeys.add,
            label: RichTextStrings.addSpeaker,
            icon: DanaviewIcons.add,
            size: DanaviewButtonSize.sm,
            onPressed: entries.length < maxSpeakersPerTrack ? () => _edit((d) => d.add()) : null,
          ),
        ),
        if (problem != null)
          Padding(
            key: SpeakerEditorKeys.problem,
            padding: const EdgeInsets.only(top: DanaviewSpacing.xs),
            child: Text(problem, maxLines: 3, overflow: TextOverflow.ellipsis, style: cueValueStyle.copyWith(color: DanaviewColors.errorLight)),
          ),
        const SizedBox(height: DanaviewSpacing.sm),
        Row(
          children: [
            Expanded(
              child: DanaviewButton.secondary(
                key: SpeakerEditorKeys.cancel,
                label: RichTextStrings.cancel,
                expand: true,
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
            const SizedBox(width: DanaviewSpacing.sm),
            Expanded(
              child: DanaviewButton.primary(key: SpeakerEditorKeys.save, label: RichTextStrings.save, expand: true, onPressed: _save),
            ),
          ],
        ),
      ],
    );
  }

  Widget _row(int i, List<SpeakerDraftEntry> entries, Map<SpeakerId, int> counts) {
    final e = entries[i];
    final colourName = RichTextStrings.speakerColours[e.colorIndex % RichTextStrings.speakerColours.length];
    final name = e.name.trim().isEmpty ? RichTextStrings.speakerN(i + 1) : e.name;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DanaviewSpacing.xxs),
      child: Row(
        children: [
          DanaviewPressable(
            key: SpeakerEditorKeys.colour(i),
            semanticLabel: RichTextStrings.speakerColour(colourName),
            tooltip: colourName,
            onTap: () => _edit((d) => d.nextColour(i)),
            child: SizedBox(
              width: DanaviewSpacing.minTapTarget,
              height: DanaviewSpacing.minTapTarget,
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(speakerColorOf(Speaker(id: e.id, name: name, colorIndex: e.colorIndex))),
                    shape: BoxShape.circle,
                    border: const Border.fromBorderSide(DanaviewBorders.hairline),
                  ),
                  child: const SizedBox(width: 22, height: 22),
                ),
              ),
            ),
          ),
          const SizedBox(width: DanaviewSpacing.xs),
          Expanded(
            child: DanaviewTextField(
              key: SpeakerEditorKeys.name(i),
              controller: _names[i],
              hint: RichTextStrings.speakerName,
              semanticLabel: RichTextStrings.speakerName,
              showClearButton: false,
              textCapitalization: TextCapitalization.words,
              onChanged: (v) => setState(() => draft.rename(i, v)),
            ),
          ),
          if (e.id != newSpeakerId && (counts[e.id] ?? 0) > 0) ...[
            const SizedBox(width: DanaviewSpacing.xs),
            Text(RichTextStrings.lineCount(counts[e.id]!), maxLines: 1, style: cueValueStyle),
          ],
          DanaviewMenuIconTrigger(
            key: SpeakerEditorKeys.menu(i),
            icon: DanaviewIcons.more,
            size: 44,
            tooltip: RichTextStrings.speakerMenu(name),
            semanticLabel: RichTextStrings.speakerMenu(name),
            entries: [
              for (var j = 0; j < entries.length; j++)
                if (j != i && e.id != newSpeakerId && entries[j].id != newSpeakerId)
                  DanaviewMenuItem(
                    label: RichTextStrings.mergeInto(entries[j].name.trim().isEmpty ? RichTextStrings.speakerN(j + 1) : entries[j].name),
                    icon: DanaviewIcons.merge,
                    onTap: () => _edit((d) => d.mergeInto(i, j)),
                  ),
              DanaviewMenuItem(
                label: RichTextStrings.deleteSpeaker,
                icon: DanaviewIcons.delete,
                destructive: true,
                onTap: () => _edit((d) => d.delete(i)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------------------------------------------
// The picker sheet (several lines)
// -------------------------------------------------------------------------------------------------

/// Sets the speaker of [cueIds] on [track] from a sheet.
Future<void> showSpeakerPicker(BuildContext context, {required ProjectId projectId, required TrackId track, required List<ItemId> cueIds}) =>
    showDanaviewSheet<void>(
      context,
      title: RichTextStrings.speakerFor(cueIds.length),
      builder: (_) => EditorScope(projectId: projectId, child: SpeakerPickerSheet(track: track, cueIds: cueIds)),
    );

/// The content of [showSpeakerPicker].
class SpeakerPickerSheet extends ConsumerWidget {
  /// Creates the sheet content.
  const SpeakerPickerSheet({super.key, required this.track, required this.cueIds});

  /// The lane.
  final TrackId track;

  /// The cues.
  final List<ItemId> cueIds;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = EditorScope.idOf(context);
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final lane = project?.tracks.where((t) => t.id == track).firstOrNull;
    final speakers = (lane?.subtitle ?? const SubtitleTrackData()).speakers;
    void pick(SpeakerId? speaker) {
      ref.read(editorControllerProvider(id).notifier).apply(AssignSpeaker(cueIds.toSet(), speaker));
      Navigator.of(context).maybePop();
    }

    Widget option(String key, String label, Color? colour, VoidCallback onTap) => DanaviewListTile(
          key: SpeakerEditorKeys.option(key),
          title: label,
          leading: colour == null
              ? const DanaviewIcon(DanaviewIcons.removeCircle, size: 20, color: DanaviewColors.textSecondary)
              : DecoratedBox(decoration: BoxDecoration(color: colour, shape: BoxShape.circle), child: const SizedBox(width: 18, height: 18)),
          onTap: onTap,
        );

    return SingleChildScrollView(
      key: SpeakerEditorKeys.picker,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          option('', RichTextStrings.noSpeaker, null, () => pick(null)),
          for (final s in speakers) option(s.id.value, s.name, Color(speakerColorOf(s)), () => pick(s.id)),
          const SizedBox(height: DanaviewSpacing.xs),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DanaviewButton.ghost(
              label: RichTextStrings.editSpeakers,
              size: DanaviewButtonSize.sm,
              onPressed: () {
                final nav = Navigator.of(context)..pop();
                showSpeakerEditor(nav.context, projectId: id, track: track);
              },
            ),
          ),
        ],
      ),
    );
  }
}
