// OWNER: AIS-17
// EXTENDED: AIS-18 (the style toolbar above the rich editor's field, U12)
//
// The transcript view (`SubtitlesPanelSection.transcript`, AI_STUDIO_PLAN §4.3 U11) of one
// subtitle track, hosted by the captions panel (UX-31, extended by AIS-17).
//
// * A virtualized list of lines ([TranscriptRow]): timestamp (tap seeks exactly; the player stays
//   paused), speaker chip, emotion chip and the rich text. Exact row extents keep 3,000 lines
//   within the frame budget and give any line's offset without building the lines above it.
// * The line under the playhead is highlighted and followed while playing: the playhead moves a
//   `ValueNotifier` the rows listen to and scrolls imperatively, so the view itself never rebuilds
//   for it. Scrolling by hand pauses following; the Follow chip resumes it.
// * Tapping a line's text edits it in place ([RichCueEditor], one editor at a time): typing is
//   coalesced `SetCueText`, ⌘/Ctrl+Return splits at the cursor (`SplitCueAtGrapheme`) and the
//   editor moves to the second half, Backspace at the start joins with the previous line
//   (`MergeCues`; undoable, no confirmation) and the editor stays at the join.
// * Long-press or Shift-click starts line selection: a bar with Ask AI (only when its action is
//   available), Style and Speaker (when the host passes them; AIS-18), Merge (neighbouring lines)
//   and Delete. The selection is mirrored to the editor's selection (the timeline shows it).
// * "Find in transcript" (pinned with the Follow chip above the list): matches are tinted, the
//   active one is scrolled into view, with previous/next.
// * Empty track: "No captions on this track yet." A locked track or a read-only project shows the
//   lines without editing.

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show DeleteCues, EditCommand, MergeCues, SetCueText, SplitCueAtGrapheme;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/transcript_strings.dart';
import '../../contracts/contracts.dart' show SubtitlesInspector, SubtitlesPanelSection;
import '../../editor_scope.dart';
import '../../state/editor_controller.dart';
import '../../state/editor_state.dart' show SelectMode;
import '../../timeline/timeline_semantics.dart' show editorAnnounce;
import 'rich_cue_editor.dart';
import 'style_toolbar.dart';
import 'transcript_controller.dart';
import 'transcript_row.dart';

/// The keys of the view's parts (tests and semantics).
abstract final class TranscriptViewKeys {
  /// The scroll view.
  static const ValueKey<String> scroll = ValueKey<String>('transcript.scroll');

  /// The empty state.
  static const ValueKey<String> empty = ValueKey<String>('transcript.empty');

  /// The pinned find / selection bar.
  static const ValueKey<String> bar = ValueKey<String>('transcript.bar');

  /// The find field.
  static const ValueKey<String> find = ValueKey<String>('transcript.find');

  /// Previous match.
  static const ValueKey<String> previous = ValueKey<String>('transcript.previous');

  /// Next match.
  static const ValueKey<String> next = ValueKey<String>('transcript.next');

  /// The match counter.
  static const ValueKey<String> count = ValueKey<String>('transcript.count');

  /// The Follow chip.
  static const ValueKey<String> follow = ValueKey<String>('transcript.follow');

  /// The row of [cue].
  static ValueKey<String> row(ItemId cue) => ValueKey<String>('transcript.row.$cue');

  /// The timestamp button of [cue].
  static ValueKey<String> seek(ItemId cue) => ValueKey<String>('transcript.seek.$cue');

  /// The editing row.
  static const ValueKey<String> editing = ValueKey<String>('transcript.editing');

  /// A selection bar action by [name] (askAi, style, speaker, merge, delete, close).
  static ValueKey<String> action(String name) => ValueKey<String>('transcript.action.$name');
}

/// The transcript view of [track] below [header] (see the file header).
class TranscriptView extends ConsumerStatefulWidget {
  /// Creates the view.
  const TranscriptView({
    super.key,
    required this.header,
    required this.track,
    required this.rate,
    required this.ready,
    this.onAskAi,
    this.onStyle,
    this.onSpeaker,
  });

  /// The panel header (scrolls with the list).
  final Widget header;

  /// The subtitle track.
  final Track track;

  /// The project's frame rate.
  final FrameRate rate;

  /// Whether the track can be edited (project editable, track unlocked).
  final bool ready;

  /// Ask AI on the selected lines (null hides the button).
  final ValueChanged<List<SubtitleCue>>? onAskAi;

  /// Style the selected lines (null hides the button; AIS-18).
  final ValueChanged<List<SubtitleCue>>? onStyle;

  /// Set the speaker of the selected lines (null hides the button; AIS-18).
  final ValueChanged<List<SubtitleCue>>? onSpeaker;

  /// How many times a view built itself (tests: the playhead must not rebuild it).
  @visibleForTesting
  static int debugBuilds = 0;

  @override
  ConsumerState<TranscriptView> createState() => TranscriptViewState();
}

/// The state of [TranscriptView] (public for tests: its controller).
class TranscriptViewState extends ConsumerState<TranscriptView> {
  final TranscriptController _controller = TranscriptController();
  final ScrollController _scroll = ScrollController();
  final TextEditingController _findText = TextEditingController();
  final GlobalKey _headerKey = GlobalKey(debugLabel: 'TranscriptView.header');
  final GlobalKey _barKey = GlobalKey(debugLabel: 'TranscriptView.bar');
  final GlobalKey _editingKey = GlobalKey(debugLabel: 'TranscriptView.editing');

  ValueListenable<TimeUs>? _playhead;
  ValueListenable<bool>? _playing;
  TranscriptRowMetrics? _metrics;
  int? _editCursor;
  ItemId? _editingShown;

  /// The view's controller (tests).
  TranscriptController get controller => _controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onController);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final playhead = ref.read(playheadProvider(EditorScope.idOf(context)));
    if (!identical(playhead, _playhead)) {
      _playhead?.removeListener(_onPlayhead);
      _playhead = playhead..addListener(_onPlayhead);
      _playing = playhead.playing;
    }
    _controller.setCues(_cuesOf(widget.track), playhead: _playhead?.value);
  }

  @override
  void didUpdateWidget(TranscriptView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.id != widget.track.id) {
      _controller
        ..stopEditing()
        ..clearSelection();
    }
    if (!identical(oldWidget.track, widget.track)) _controller.setCues(_cuesOf(widget.track), playhead: _playhead?.value);
  }

  @override
  void dispose() {
    _playhead?.removeListener(_onPlayhead);
    _controller
      ..removeListener(_onController)
      ..dispose();
    _scroll.dispose();
    _findText.dispose();
    super.dispose();
  }

  static List<SubtitleCue> _cuesOf(Track track) => [for (final i in track.items) if (i is SubtitleCue) i];

  EditorController get _editor => ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier);

  void _onController() {
    final editing = _controller.editing;
    if (editing != _editingShown) {
      _editingShown = editing;
      _editCursor = _controller.takeEditCursor();
    }
    if (mounted) setState(() {});
  }

  // ---- Playhead and scrolling -------------------------------------------------------------------

  void _onPlayhead() {
    final playhead = _playhead;
    if (playhead == null) return;
    final reveal = _controller.onPlayhead(playhead.value, playing: _playing?.value ?? false);
    if (reveal != null) _reveal(reveal);
  }

  double _extentOfKey(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box.size.height : 0;
  }

  /// The scroll offset of the top of row [index], or null before the first layout.
  double? _rowOffset(int index) {
    final metrics = _metrics;
    if (metrics == null || metrics.width <= 0 || _headerKey.currentContext == null) return null;
    final cues = _controller.cues;
    var offset = _extentOfKey(_headerKey) + 2 * DanaviewSpacing.sm + _extentOfKey(_barKey);
    offset += metrics.offsetOf(cues, index);
    final editing = _editingIndex;
    if (editing >= 0 && index > editing) offset += _extentOfKey(_editingKey) - metrics.extentOf(cues[editing]);
    return offset;
  }

  /// Scrolls row [index] into view (to [alignment] of the space below the pinned bar) unless it is
  /// fully visible.
  void _reveal(int index, {double alignment = 0.3}) {
    final cues = _controller.cues;
    if (!_scroll.hasClients || index < 0 || index >= cues.length) return;
    final top = _rowOffset(index);
    final metrics = _metrics;
    if (top == null || metrics == null) return;
    final p = _scroll.position;
    final pinned = _pinBar ? _extentOfKey(_barKey) : 0.0;
    final extent = index == _editingIndex ? _extentOfKey(_editingKey) : metrics.extentOf(cues[index]);
    final bottom = top + extent;
    if (top >= p.pixels + pinned && bottom <= p.pixels + p.viewportDimension) return;
    final room = (p.viewportDimension - pinned).clamp(0.0, double.infinity);
    final target = (top - pinned - room * alignment).clamp(p.minScrollExtent, p.maxScrollExtent);
    _scroll.jumpTo(target);
  }

  /// Reveals [index] after the next layout (twice: the first lays out the parts that place it).
  void _revealSoon(int? index) {
    if (index == null) return;
    void go(int left) => WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _reveal(index, alignment: 0.2);
          if (left > 0) {
            go(left - 1);
            WidgetsBinding.instance.scheduleFrame();
          }
        });
    go(1);
    WidgetsBinding.instance.scheduleFrame();
  }

  bool _onScrollNotification(UserScrollNotification n) {
    if (n.direction != ScrollDirection.idle && _controller.following.value) _controller.pauseFollow();
    return false;
  }

  // ---- Actions ----------------------------------------------------------------------------------

  EditResult _apply(EditCommand command, {String? coalesceKey}) => _editor.apply(command, coalesceKey: coalesceKey);

  int get _editingIndex {
    final id = _controller.editing;
    if (id == null) return -1;
    final cues = _controller.cues;
    for (var i = 0; i < cues.length; i++) {
      if (cues[i].id == id) return i;
    }
    return -1;
  }

  void _seek(SubtitleCue cue) {
    final playhead = ref.read(playheadProvider(EditorScope.idOf(context)));
    if (playhead.playing.value) playhead.pause();
    playhead.seekExact(cue.start);
  }

  void _tapRow(SubtitleCue cue) {
    if (_controller.selecting) {
      _controller.toggle(cue.id);
      _syncSelection();
      return;
    }
    if (!widget.ready) {
      _editor.select(cue.id);
      return;
    }
    _editor.select(cue.id);
    _controller.edit(cue.id);
  }

  void _longPressRow(SubtitleCue cue) {
    _controller.startSelection(cue.id);
    _syncSelection();
  }

  void _shiftTapRow(SubtitleCue cue) {
    _controller.extendTo(cue.id);
    _syncSelection();
  }

  /// Mirrors the line selection to the editor's selection.
  void _syncSelection() {
    final selected = _controller.selectedCues;
    if (selected.isEmpty) return;
    final editor = _editor;
    editor.select(selected.first.id);
    for (final c in selected.skip(1)) {
      editor.select(c.id, mode: SelectMode.extend);
    }
  }

  bool _commit(ItemId cue, String text) => _apply(SetCueText(cue, text), coalesceKey: SetCueText.coalesceKey(cue)) is EditApplied;

  void _split(SubtitleCue cue, int k) {
    if (_apply(SplitCueAtGrapheme(cue.id, k)) is! EditApplied) return;
    final cues = _cuesOf(_currentTrack() ?? widget.track);
    final at = cues.indexWhere((c) => c.id == cue.id);
    if (at >= 0 && at + 1 < cues.length) {
      _controller.setCues(cues, playhead: _playhead?.value);
      _controller.edit(cues[at + 1].id, cursor: 0);
      _editor.select(cues[at + 1].id);
    }
    editorAnnounce(context, TranscriptStrings.splitDone);
  }

  void _mergePrevious(SubtitleCue cue) {
    final cues = _controller.cues;
    final at = cues.indexWhere((c) => c.id == cue.id);
    if (at <= 0) return;
    final previous = cues[at - 1];
    if (_apply(MergeCues({previous.id, cue.id})) is! EditApplied) return;
    final after = _cuesOf(_currentTrack() ?? widget.track);
    final merged = after.where((c) => c.id == previous.id).firstOrNull;
    if (merged != null) {
      final tail = cue.text.trimLeft().length;
      _controller.setCues(after, playhead: _playhead?.value);
      _controller.edit(merged.id, cursor: (merged.text.length - tail).clamp(0, merged.text.length));
    }
    editorAnnounce(context, TranscriptStrings.mergeDone);
  }

  Track? _currentTrack() {
    final project = ref.read(editorControllerProvider(EditorScope.idOf(context))).project;
    final at = project?.index.trackIndexOf(widget.track.id);
    return at == null ? null : project!.tracks[at];
  }

  void _deleteSelected() {
    final ids = _controller.selected;
    if (ids.isEmpty) return;
    if (_apply(DeleteCues(ids)) is! EditApplied) return;
    _controller.clearSelection();
    editorAnnounce(context, TranscriptStrings.deleted(ids.length));
  }

  void _mergeSelected() {
    if (!_controller.selectionIsContiguous) return;
    if (_apply(MergeCues(_controller.selected)) is! EditApplied) return;
    _controller.clearSelection();
    editorAnnounce(context, TranscriptStrings.mergeDone);
  }

  void _find(String query) => _revealSoon(_controller.setQuery(query));

  // ---- Build ------------------------------------------------------------------------------------

  TranscriptRowMetrics _metricsFor(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final base = DefaultTextStyle.of(context).style;
    final m = _metrics;
    if (m != null && m.scaler == scaler && m.base == base) return m;
    return _metrics = TranscriptRowMetrics(scaler: scaler, base: base);
  }

  @override
  Widget build(BuildContext context) {
    TranscriptView.debugBuilds++;
    final metrics = _metricsFor(context);
    final cues = _controller.cues;
    final speakers = {for (final s in widget.track.subtitle?.speakers ?? const <Speaker>[]) s.id: s};
    final editing = _editingIndex;
    return LayoutBuilder(builder: (context, constraints) {
      // A short panel (the dock above the keyboard) keeps its height for the lines: the bar
      // scrolls away instead of staying pinned.
      _pinBar = !constraints.hasBoundedHeight || constraints.maxHeight >= minHeightToPin;
      return _list(cues, speakers, metrics, editing);
    });
  }

  /// The panel height below which the find bar scrolls with the lines instead of staying pinned.
  static const double minHeightToPin = 240;

  bool _pinBar = true;

  Widget _list(List<SubtitleCue> cues, Map<SpeakerId, Speaker> speakers, TranscriptRowMetrics metrics, int editing) {
    return NotificationListener<UserScrollNotification>(
      onNotification: _onScrollNotification,
      child: CustomScrollView(
        key: TranscriptViewKeys.scroll,
        controller: _scroll,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(DanaviewSpacing.lg, DanaviewSpacing.sm, DanaviewSpacing.lg, DanaviewSpacing.sm),
            sliver: SliverToBoxAdapter(child: KeyedSubtree(key: _headerKey, child: widget.header)),
          ),
          if (cues.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.lg),
              sliver: SliverToBoxAdapter(
                child: Text(
                  TranscriptStrings.empty,
                  key: TranscriptViewKeys.empty,
                  style: DanaviewTextStyles.bodySecondary.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary),
                ),
              ),
            )
          else ...[
            if (_pinBar)
              PinnedHeaderSliver(child: KeyedSubtree(key: _barKey, child: _bar()))
            else
              SliverToBoxAdapter(child: KeyedSubtree(key: _barKey, child: _bar())),
            _rows(cues, speakers, metrics, from: 0, to: editing >= 0 ? editing : cues.length),
            if (editing >= 0) ...[
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.sm),
                sliver: SliverToBoxAdapter(
                  child: _EditingRow(
                    key: _editingKey,
                    cue: cues[editing],
                    rate: widget.rate,
                    speaker: speakerNameOf(cues[editing], speakers),
                    emotion: emotionLabelOf(cues[editing]),
                    editor: RichCueEditor(
                      key: TranscriptViewKeys.editing,
                      cue: cues[editing],
                      enabled: widget.ready,
                      initialCursor: _editCursor,
                      marks: _controller.matchRangesIn(cues[editing].text),
                      onCommit: (text) => _commit(cues[editing].id, text),
                      onSplit: widget.ready ? (k) => _split(cues[editing], k) : null,
                      onMergePrevious: widget.ready && editing > 0 ? () => _mergePrevious(cues[editing]) : null,
                      onDone: _controller.stopEditing,
                      fieldBuilder: (context, controller, field) => StyleToolbarFrame(
                        track: widget.track,
                        cue: cues[editing],
                        controller: controller,
                        enabled: widget.ready,
                        onAskAi: widget.onAskAi == null ? null : () => widget.onAskAi!([cues[editing]]),
                        onLineSettings: () => _editor.openInspector(
                            SubtitlesInspector(track: widget.track.id, cue: cues[editing].id, section: SubtitlesPanelSection.cue)),
                        child: field,
                      ),
                    ),
                    onSeek: () => _seek(cues[editing]),
                  ),
                ),
              ),
              _rows(cues, speakers, metrics, from: editing + 1, to: cues.length),
            ],
            const SliverToBoxAdapter(child: SizedBox(height: DanaviewSpacing.lg)),
          ],
        ],
      ),
    );
  }

  /// Rows [from]..[to) of [cues] with exact extents (lazily built).
  Widget _rows(List<SubtitleCue> cues, Map<SpeakerId, Speaker> speakers, TranscriptRowMetrics metrics, {required int from, required int to}) {
    if (to <= from) return const SliverToBoxAdapter(child: SizedBox.shrink());
    final active = _controller.activeMatchIndex;
    final selecting = _controller.selecting;
    final selected = _controller.selected;
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.sm),
      sliver: SliverVariedExtentList.builder(
        itemCount: to - from,
        itemExtentBuilder: (i, dims) {
          final index = from + i;
          if (index >= to) return null;
          metrics.width = dims.crossAxisExtent;
          return metrics.extentOf(cues[index]);
        },
        itemBuilder: (context, i) {
          final index = from + i;
          final cue = cues[index];
          return TranscriptRow(
            key: TranscriptViewKeys.row(cue.id),
            index: index,
            cue: cue,
            rate: widget.rate,
            current: _controller.current,
            metrics: metrics,
            speaker: speakerNameOf(cue, speakers),
            emotion: emotionLabelOf(cue),
            selecting: selecting,
            selected: selected.contains(cue.id),
            activeMatch: active == index,
            marks: _controller.matchRangesIn(cue.text),
            onSeek: () => _seek(cue),
            onTap: () => _tapRow(cue),
            onLongPress: () => _longPressRow(cue),
            onShiftTap: () => _shiftTapRow(cue),
          );
        },
      ),
    );
  }

  Widget _bar() {
    return ColoredBox(
      key: TranscriptViewKeys.bar,
      color: DanaviewColors.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(DanaviewSpacing.lg, DanaviewSpacing.xs, DanaviewSpacing.lg, DanaviewSpacing.xs),
        child: _controller.selecting ? _selectionBar() : _findBar(),
      ),
    );
  }

  Widget _findBar() {
    final query = _controller.query;
    final matches = _controller.matches;
    return ValueListenableBuilder<bool>(
      valueListenable: _controller.following,
      builder: (context, following, _) {
        final showStatus = query.isNotEmpty || !following;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: DanaviewSearchField(
                    key: TranscriptViewKeys.find,
                    controller: _findText,
                    hint: TranscriptStrings.find,
                    semanticLabel: TranscriptStrings.find,
                    onChanged: _find,
                    onSubmitted: (_) => _revealSoon(_controller.nextMatch()),
                  ),
                ),
                if (matches.isNotEmpty) ...[
                  const SizedBox(width: DanaviewSpacing.xxs),
                  DanaviewIconButton(
                    key: TranscriptViewKeys.previous,
                    icon: DanaviewIcons.chevronUp,
                    size: 44,
                    semanticLabel: TranscriptStrings.previousMatch,
                    tooltip: TranscriptStrings.previousMatch,
                    onPressed: () => _revealSoon(_controller.previousMatch()),
                  ),
                  DanaviewIconButton(
                    key: TranscriptViewKeys.next,
                    icon: DanaviewIcons.chevronDown,
                    size: 44,
                    semanticLabel: TranscriptStrings.nextMatch,
                    tooltip: TranscriptStrings.nextMatch,
                    onPressed: () => _revealSoon(_controller.nextMatch()),
                  ),
                ],
              ],
            ),
            if (showStatus)
              Padding(
                padding: const EdgeInsets.only(top: DanaviewSpacing.xxs),
                child: Row(
                  children: [
                    Expanded(
                      child: query.isEmpty
                          ? const SizedBox.shrink()
                          : Text(
                              matches.isEmpty
                                  ? TranscriptStrings.noMatches
                                  : TranscriptStrings.matchCount(_controller.activeMatch + 1, matches.length),
                              key: TranscriptViewKeys.count,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: DanaviewTextStyles.caption.copyWith(
                                fontFamily: DanaviewFonts.family,
                                color: DanaviewColors.textSecondary,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                    ),
                    if (!following)
                      Semantics(
                        label: TranscriptStrings.followSemantics,
                        child: DanaviewChoiceChip(
                          key: TranscriptViewKeys.follow,
                          label: TranscriptStrings.follow,
                          icon: DanaviewIcons.jumpTo,
                          selected: false,
                          onTap: () {
                            final index = _controller.resumeFollow();
                            if (index != null) _reveal(index);
                          },
                        ),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _selectionBar() {
    final selected = _controller.selectedCues;
    final ready = widget.ready;
    final canMerge = ready && _controller.selectionIsContiguous;
    Widget button(String name, String label, IconData icon, VoidCallback? onPressed, {bool destructive = false, String? tooltip}) {
      final key = TranscriptViewKeys.action(name);
      return Padding(
        padding: const EdgeInsets.only(right: DanaviewSpacing.xs),
        child: destructive
            ? DanaviewButton.destructive(key: key, label: label, icon: icon, size: DanaviewButtonSize.sm, onPressed: onPressed)
            : DanaviewButton.secondary(key: key, label: label, icon: icon, size: DanaviewButtonSize.sm, tooltip: tooltip, onPressed: onPressed),
      );
    }

    final askAi = widget.onAskAi;
    final style = widget.onStyle;
    final speaker = widget.onSpeaker;
    return Semantics(
      container: true,
      label: TranscriptStrings.selectionBar,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  TranscriptStrings.selectedCount(selected.length),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary),
                ),
              ),
              DanaviewIconButton(
                key: TranscriptViewKeys.action('close'),
                icon: DanaviewIcons.close,
                size: 44,
                semanticLabel: TranscriptStrings.endSelection,
                tooltip: TranscriptStrings.endSelection,
                onPressed: _controller.clearSelection,
              ),
            ],
          ),
          ClipRect(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (askAi != null) button('askAi', TranscriptStrings.askAi, DanaviewIcons.askAi, () => askAi(selected)),
                  if (style != null) button('style', TranscriptStrings.style, DanaviewIcons.captionStyle, ready ? () => style(selected) : null),
                  if (speaker != null) button('speaker', TranscriptStrings.speaker, DanaviewIcons.speakers, ready ? () => speaker(selected) : null),
                  button('merge', TranscriptStrings.merge, DanaviewIcons.merge, canMerge ? _mergeSelected : null,
                      tooltip: canMerge ? null : TranscriptStrings.mergeNeedsAdjacent),
                  button('delete', TranscriptStrings.delete, DanaviewIcons.delete, ready ? _deleteSelected : null, destructive: true),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The line being edited: its header (timestamp button, chips) above the rich editor.
class _EditingRow extends StatelessWidget {
  const _EditingRow({
    super.key,
    required this.cue,
    required this.rate,
    required this.speaker,
    required this.emotion,
    required this.editor,
    required this.onSeek,
  });

  final SubtitleCue cue;
  final FrameRate rate;
  final String? speaker;
  final String? emotion;
  final Widget editor;
  final VoidCallback onSeek;

  @override
  Widget build(BuildContext context) {
    final timestamp = transcriptTimestamp(cue.start, rate);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: TranscriptRowLayout.margin),
      padding: const EdgeInsets.fromLTRB(TranscriptRowLayout.padH, 0, TranscriptRowLayout.padH, DanaviewSpacing.sm),
      decoration: const BoxDecoration(color: DanaviewColors.surfaceElevated, borderRadius: DanaviewRadius.controlAll),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: TranscriptRowLayout.header,
            child: Row(
              children: [
                DanaviewPressable(
                  key: TranscriptViewKeys.seek(cue.id),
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
                          child: Text(
                            timestamp,
                            maxLines: 1,
                            softWrap: false,
                            style: DanaviewTextStyles.caption.copyWith(
                              fontFamily: DanaviewFonts.family,
                              color: DanaviewColors.textSecondary,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: DanaviewSpacing.xs),
                Expanded(child: ExcludeSemantics(child: TranscriptChips(speaker: speaker, emotion: emotion))),
              ],
            ),
          ),
          editor,
        ],
      ),
    );
  }
}
