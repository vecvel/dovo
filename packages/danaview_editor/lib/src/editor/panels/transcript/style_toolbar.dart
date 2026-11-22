// OWNER: AIS-18
// EXTENDED: AIS-25 (the font sheet previews the selection or cue text; imported ids stay selected)
//
// The rich text style toolbar (AI_STUDIO_PLAN §4.3 U12).
//
// * B, I, U, S (toggle buttons with semantics state), Font (the FontPicker in a sheet; AIS-25
//   upgrades the picker behind the same API), Size (−/+ in 10 % steps of the track size, 50–300 %),
//   Colour, Highlight, Outline and Shadow (on/off with a colour swatch while on), Clear styling and
//   Ask AI (only when the host passes it). One row that scrolls sideways and never wraps.
// * Every control dispatches one command, so one history entry: `ApplyCueStyle` / `ClearCueStyle`
//   over the selected grapheme range, or over the whole cue(s) when there is no range. A whole-cue
//   change also resets the same fields of word spans that would hide it (one `CompositeCommand`).
//   Colour gestures are one transaction each (InspectorEditSession).
// * Toggle states show the resolved look of the range (track style, cue override, spans): on
//   only when every grapheme has it.
// * [StyleToolbarFrame] puts the toolbar above the rich cue editor's field and handles ⌘B / ⌘I /
//   ⌘U (Ctrl elsewhere) while the field has focus; the registry has no combo for them (AIS-01).
// * [showCueStyleSheet] styles several selected lines (whole cues) from the transcript.

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show CueStyleField, clearStyleFields;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show ApplyCueStyle, ClearCueStyle, CompositeCommand, EditCommand;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/editor_providers.dart';
import '../../../app/strings/rich_text_strings.dart';
import '../../editor_scope.dart';
import '../../inspector/color_field.dart';
import '../../inspector/inspector_rows.dart' show InspectorEditSession;
import '../../state/editor_controller.dart';
import '../../text/font_catalog.dart' show fontCatalogProvider;
import '../font_picker.dart';
import 'rich_cue_controller.dart';

/// A range that covers every grapheme of any cue (commands clamp it to each cue).
const GraphemeRange wholeCueRange = GraphemeRange(0, 0x3FFFFFFF);

/// Size steps of the toolbar (× the track size).
const double cueSizeStep = 0.1;

/// The highlight a toolbar switch turns on (a glyph background).
const int defaultCueHighlight = 0xFFFFD400;

/// The keys of the toolbar's parts (tests).
abstract final class StyleToolbarKeys {
  /// The toolbar.
  static const ValueKey<String> toolbar = ValueKey<String>('styleToolbar');

  /// The control named [name] (bold, italic, underline, strike, font, smaller, size, larger,
  /// colour, highlight, highlightColour, outline, outlineColour, shadow, clear, askAi, line).
  static ValueKey<String> control(String name) => ValueKey<String>('styleToolbar.$name');

  /// The font sheet's picker.
  static const ValueKey<String> fonts = ValueKey<String>('styleToolbar.fonts');

  /// The several-lines sheet.
  static const ValueKey<String> sheet = ValueKey<String>('styleToolbar.sheet');
}

// -------------------------------------------------------------------------------------------------
// Model: the resolved look and the commands
// -------------------------------------------------------------------------------------------------

/// The look of a range of cues as the toolbar shows it: a flag is on only when every grapheme has
/// it; the values are those of the first grapheme.
@immutable
final class CueStyleSummary {
  /// Creates a summary.
  const CueStyleSummary({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.highlight = false,
    this.outline = false,
    this.shadow = false,
    required this.fontFamily,
    this.sizeScale = 1,
    required this.color,
    this.highlightColor = defaultCueHighlight,
    this.outlineColor = 0xFF000000,
  });

  /// The look of [range] of [cues] (every grapheme when null) over [track]'s style.
  factory CueStyleSummary.of(SubtitleStyle track, List<SubtitleCue> cues, GraphemeRange? range) {
    var first = true;
    var bold = true, italic = true, underline = true, strike = true, highlight = true, outline = true, shadow = true;
    var font = track.fontFamily, size = 1.0, color = track.color;
    var hlColor = defaultCueHighlight, olColor = track.outline?.color ?? 0xFF000000;
    for (final cue in cues) {
      final n = cue.text.characters.length;
      final from = range == null ? 0 : range.start.clamp(0, n);
      final to = range == null ? n : range.end.clamp(0, n);
      var s = 0;
      for (var k = from; k < to; k++) {
        while (s < cue.spans.length && cue.spans[s].range.end <= k) {
          s++;
        }
        final span = s < cue.spans.length && cue.spans[s].range.contains(k) ? cue.spans[s].style : null;
        final g = _Look.of(track)
          ..apply(cue.styleOverride)
          ..apply(span);
        bold &= g.bold;
        italic &= g.italic;
        underline &= g.underline;
        strike &= g.strike;
        highlight &= g.highlight != null;
        outline &= g.outline != null;
        shadow &= g.shadow;
        if (first) {
          first = false;
          font = g.font;
          size = g.size;
          color = g.color;
          hlColor = g.highlight ?? hlColor;
          olColor = g.outline ?? olColor;
        }
      }
    }
    if (first) {
      return CueStyleSummary(fontFamily: track.fontFamily, color: track.color, bold: track.bold, italic: track.italic, outline: track.outline != null, shadow: track.shadow != null);
    }
    return CueStyleSummary(
      bold: bold,
      italic: italic,
      underline: underline,
      strike: strike,
      highlight: highlight,
      outline: outline,
      shadow: shadow,
      fontFamily: font,
      sizeScale: size,
      color: color,
      highlightColor: hlColor,
      outlineColor: olColor,
    );
  }

  /// Flags.
  final bool bold, italic, underline, strike, highlight, outline, shadow;

  /// The font id.
  final String fontFamily;

  /// × the track size.
  final double sizeScale;

  /// Text colour (ARGB).
  final int color;

  /// Highlight colour (ARGB; the default when off).
  final int highlightColor;

  /// Outline colour (ARGB; black when off).
  final int outlineColor;

  /// The flag of a toggle [field] (bold, italic, underline, strike, highlight, outline, shadow).
  bool flag(CueStyleField field) => switch (field) {
        CueStyleField.bold => bold,
        CueStyleField.italic => italic,
        CueStyleField.underline => underline,
        CueStyleField.strike => strike,
        CueStyleField.highlight => highlight,
        CueStyleField.outline => outline,
        CueStyleField.shadow => shadow,
        _ => false,
      };
}

/// One grapheme's resolved look (mutable while layering).
final class _Look {
  _Look.of(SubtitleStyle t)
      : bold = t.bold,
        italic = t.italic,
        font = t.fontFamily,
        color = t.color,
        outline = t.outline?.color,
        shadow = t.shadow != null;

  bool bold, italic, underline = false, strike = false, shadow;
  String font;
  double size = 1;
  int color;
  int? highlight, outline;

  void apply(CueStyleOverride? o) {
    if (o == null) return;
    bold = o.bold ?? bold;
    italic = o.italic ?? italic;
    underline = o.underline ?? underline;
    strike = o.strike ?? strike;
    font = o.fontFamily ?? font;
    size = o.sizeScale ?? size;
    color = o.color ?? color;
    if (!o.highlight.isInherit) highlight = o.highlight.valueOrNull;
    if (!o.outline.isInherit) outline = o.outline.valueOrNull?.color;
    if (!o.shadow.isInherit) shadow = o.shadow.hasValue;
  }
}

/// The fields [patch] sets.
Set<CueStyleField> cueStyleFieldsOf(CueStyleOverride patch) => {
      if (patch.fontFamily != null) CueStyleField.fontFamily,
      if (patch.sizeScale != null) CueStyleField.sizeScale,
      if (patch.bold != null) CueStyleField.bold,
      if (patch.italic != null) CueStyleField.italic,
      if (patch.underline != null) CueStyleField.underline,
      if (patch.strike != null) CueStyleField.strike,
      if (patch.color != null) CueStyleField.color,
      if (!patch.highlight.isInherit) CueStyleField.highlight,
      if (!patch.outline.isInherit) CueStyleField.outline,
      if (!patch.shadow.isInherit) CueStyleField.shadow,
    };

/// The commands of the toolbar for [cues] and grapheme [range] (null: the whole cues).
@immutable
final class CueStyleEdits {
  /// Creates the edits.
  const CueStyleEdits(this.cues, this.range);

  /// The cues.
  final List<SubtitleCue> cues;

  /// The graphemes, or null for the whole cues.
  final GraphemeRange? range;

  Set<ItemId> get _ids => {for (final c in cues) c.id};

  /// Sets [patch]: over the range, or as the cue-level override (resetting the same fields of
  /// spans that would hide it, in the same command).
  EditCommand? apply(CueStyleOverride patch) {
    if (cues.isEmpty || patch.isEmpty) return null;
    final r = range;
    if (r != null) return ApplyCueStyle(_ids, patch, range: r);
    final fields = cueStyleFieldsOf(patch);
    final hidden = cues.any((c) => c.spans.any((s) => clearStyleFields(s.style, fields) != s.style));
    if (!hidden) return ApplyCueStyle(_ids, patch);
    return CompositeCommand(RichTextStrings.historyStyle, [
      ClearCueStyle(_ids, range: wholeCueRange, fields: fields),
      ApplyCueStyle(_ids, patch),
    ]);
  }

  /// Flips a toggle [field] against [summary].
  EditCommand? toggle(CueStyleField field, CueStyleSummary summary) {
    final on = !summary.flag(field);
    return apply(switch (field) {
      CueStyleField.bold => CueStyleOverride(bold: on),
      CueStyleField.italic => CueStyleOverride(italic: on),
      CueStyleField.underline => CueStyleOverride(underline: on),
      CueStyleField.strike => CueStyleOverride(strike: on),
      CueStyleField.highlight => CueStyleOverride(highlight: on ? Opt.value(summary.highlightColor) : const Opt.off()),
      CueStyleField.outline => CueStyleOverride(outline: on ? const Opt.value(StrokeStyle()) : const Opt.off()),
      CueStyleField.shadow => CueStyleOverride(shadow: on ? const Opt.value(ShadowStyle()) : const Opt.off()),
      _ => CueStyleOverride.none,
    });
  }

  /// The size one step smaller ([up] false) or larger than [summary]'s, or null at the limit.
  EditCommand? stepSize(CueStyleSummary summary, {required bool up}) {
    final next = ((summary.sizeScale + (up ? cueSizeStep : -cueSizeStep)) * 10).roundToDouble() / 10;
    if (next < minCueSizeScale - 1e-9 || next > maxCueSizeScale + 1e-9) return null;
    return apply(CueStyleOverride(sizeScale: next.clamp(minCueSizeScale, maxCueSizeScale).toDouble()));
  }

  /// Clears every style of the range, or of the whole cues (override and spans).
  EditCommand? clear() {
    if (cues.isEmpty) return null;
    final r = range;
    if (r != null) return ClearCueStyle(_ids, range: r);
    return CompositeCommand(RichTextStrings.clear, [ClearCueStyle(_ids), ClearCueStyle(_ids, range: wholeCueRange)]);
  }
}

// -------------------------------------------------------------------------------------------------
// The toolbar
// -------------------------------------------------------------------------------------------------

/// The style toolbar for [cues] of [track] over [range] (null: the whole cues).
class StyleToolbar extends ConsumerStatefulWidget {
  /// Creates the toolbar.
  const StyleToolbar({
    super.key,
    required this.track,
    required this.cues,
    this.range,
    this.enabled = true,
    this.onAskAi,
    this.onLineSettings,
  });

  /// The subtitle track.
  final Track track;

  /// The styled cues.
  final List<SubtitleCue> cues;

  /// The selected graphemes, or null for the whole cues.
  final GraphemeRange? range;

  /// Whether the controls edit.
  final bool enabled;

  /// Ask AI about the cues (null hides the button).
  final VoidCallback? onAskAi;

  /// Opens the cue section (null hides the button).
  final VoidCallback? onLineSettings;

  @override
  ConsumerState<StyleToolbar> createState() => StyleToolbarState();
}

/// The state of [StyleToolbar] (public for the frame's shortcuts).
class StyleToolbarState extends ConsumerState<StyleToolbar> {
  final Map<String, InspectorEditSession> _sessions = {};
  final Map<String, Color> _live = {};

  EditorController get _editor => ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier);

  SubtitleStyle get _trackStyle => (widget.track.subtitle ?? const SubtitleTrackData()).style;

  CueStyleSummary get _summary => CueStyleSummary.of(_trackStyle, widget.cues, widget.range);

  CueStyleEdits get _cueEdits => CueStyleEdits(widget.cues, widget.range);

  @override
  void dispose() {
    for (final s in _sessions.values) {
      s.dispose();
    }
    super.dispose();
  }

  void _run(EditCommand? command) {
    if (command == null || !widget.enabled) return;
    _editor.apply(command);
  }

  /// Flips [field] (the frame's ⌘B / ⌘I / ⌘U).
  void toggle(CueStyleField field) => _run(_cueEdits.toggle(field, _summary));

  InspectorEditSession _session(String key) {
    final editor = _editor;
    final s = _sessions[key] ??= InspectorEditSession(editor: editor, label: RichTextStrings.historyStyle, coalesceKey: '');
    final first = widget.cues.isEmpty ? '' : widget.cues.first.id;
    s
      ..editor = editor
      ..coalesceKey = 'cuestyle:$first:$key';
    return s;
  }

  Widget _colour(String key, String label, int argb, CueStyleOverride Function(int c) patch) {
    final s = _session(key);
    int pack(Color c) => (c.toARGB32() & 0x00FFFFFF) | 0xFF000000;
    return ColorField(
      key: StyleToolbarKeys.control(key),
      label: label,
      size: 28,
      color: _live[key] ?? Color(argb | 0xFF000000),
      enabled: widget.enabled && widget.cues.isNotEmpty,
      onChangeStart: (_) => s.start(),
      onChanged: (c) {
        setState(() => _live[key] = c);
        final command = _cueEdits.apply(patch(pack(c)));
        if (command == null) return;
        s.active ? s.change(command) : s.apply(command);
      },
      onChangeEnd: (_) {
        s.end();
        setState(() => _live.remove(key));
      },
    );
  }

  /// The font picker's live preview (AIS-25, U16): the selected graphemes, else the first cue.
  String? get _fontPreviewText {
    if (widget.cues.isEmpty) return null;
    final text = widget.cues.first.text;
    final r = widget.range;
    if (r == null || r.isEmpty) return text;
    final chars = text.characters;
    final start = r.start.clamp(0, chars.length);
    final end = r.end.clamp(start, chars.length);
    return start == end ? text : chars.getRange(start, end).toString();
  }

  Future<void> _pickFont(CueStyleSummary summary) async {
    final catalog = ref.read(fontCatalogProvider);
    final id = EditorScope.idOf(context);
    await showDanaviewSheet<void>(
      context,
      title: RichTextStrings.font,
      builder: (sheet) => SingleChildScrollView(
        child: FontPicker(
          key: StyleToolbarKeys.fonts,
          catalog: catalog,
          selectedId: FontPicker.selectionOf(catalog, summary.fontFamily),
          previewText: _fontPreviewText,
          enabled: widget.enabled,
          onSelected: (fontId) {
            final command = _cueEdits.apply(CueStyleOverride(fontFamily: fontId));
            if (command != null) ref.read(editorControllerProvider(id).notifier).apply(command);
            Navigator.of(sheet).maybePop();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = _summary;
    final on = widget.enabled && widget.cues.isNotEmpty;
    final edits = _cueEdits;
    Widget toggle(String name, IconData icon, String label, CueStyleField field) => _StyleToggle(
          key: StyleToolbarKeys.control(name),
          icon: icon,
          label: label,
          value: summary.flag(field),
          onPressed: on ? () => _run(edits.toggle(field, summary)) : null,
        );
    Widget icon(String name, IconData glyph, String label, VoidCallback? onPressed) => DanaviewIconButton(
          key: StyleToolbarKeys.control(name),
          icon: glyph,
          size: 40,
          iconSize: 20,
          tooltip: label,
          semanticLabel: label,
          onPressed: onPressed,
        );
    const gap = SizedBox(width: DanaviewSpacing.xs);
    final smaller = edits.stepSize(summary, up: false);
    final larger = edits.stepSize(summary, up: true);
    return Semantics(
      key: StyleToolbarKeys.toolbar,
      container: true,
      label: RichTextStrings.toolbar,
      hint: widget.range == null ? RichTextStrings.appliesToCues : RichTextStrings.appliesToSelection,
      child: ClipRect(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              toggle('bold', DanaviewIcons.bold, RichTextStrings.bold, CueStyleField.bold),
              toggle('italic', DanaviewIcons.italic, RichTextStrings.italic, CueStyleField.italic),
              toggle('underline', DanaviewIcons.underline, RichTextStrings.underline, CueStyleField.underline),
              toggle('strike', DanaviewIcons.strikethrough, RichTextStrings.strike, CueStyleField.strike),
              gap,
              icon('font', DanaviewIcons.font, RichTextStrings.font, on ? () => _pickFont(summary) : null),
              icon('smaller', DanaviewIcons.remove, RichTextStrings.smaller, on && smaller != null ? () => _run(smaller) : null),
              Semantics(
                key: StyleToolbarKeys.control('size'),
                label: RichTextStrings.sizeSemantics(summary.sizeScale),
                excludeSemantics: true,
                child: Text(
                  RichTextStrings.sizePercent(summary.sizeScale),
                  maxLines: 1,
                  style: DanaviewTextStyles.caption.copyWith(
                    fontFamily: DanaviewFonts.family,
                    color: DanaviewColors.textSecondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              icon('larger', DanaviewIcons.add, RichTextStrings.larger, on && larger != null ? () => _run(larger) : null),
              gap,
              _colour('colour', RichTextStrings.colour, summary.color, (c) => CueStyleOverride(color: c)),
              toggle('highlight', DanaviewIcons.highlighter, RichTextStrings.highlight, CueStyleField.highlight),
              if (summary.highlight)
                _colour('highlightColour', RichTextStrings.highlightColour, summary.highlightColor, (c) => CueStyleOverride(highlight: Opt.value(c))),
              toggle('outline', DanaviewIcons.pen, RichTextStrings.outline, CueStyleField.outline),
              if (summary.outline)
                _colour('outlineColour', RichTextStrings.outlineColour, summary.outlineColor,
                    (c) => CueStyleOverride(outline: Opt.value(StrokeStyle(color: c)))),
              toggle('shadow', DanaviewIcons.blur, RichTextStrings.shadow, CueStyleField.shadow),
              gap,
              icon('clear', DanaviewIcons.formatClear, RichTextStrings.clear, on ? () => _run(edits.clear()) : null),
              if (widget.onAskAi != null) icon('askAi', DanaviewIcons.askAi, RichTextStrings.askAi, widget.onAskAi),
              if (widget.onLineSettings != null) icon('line', DanaviewIcons.settings, RichTextStrings.lineSettings, widget.onLineSettings),
            ],
          ),
        ),
      ),
    );
  }
}

/// A square toggle button: the glyph on a tonal fill while on; semantics carry the toggled state.
class _StyleToggle extends StatelessWidget {
  const _StyleToggle({super.key, required this.icon, required this.label, required this.value, required this.onPressed});

  final IconData icon;
  final String label;
  final bool value;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return DanaviewPressable.builder(
      onTap: onPressed,
      toggled: value,
      semanticLabel: label,
      tooltip: label,
      builder: (context, state) {
        final box = Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: value ? DanaviewColors.primaryTonal : const Color(0x00000000),
            borderRadius: DanaviewRadius.controlAll,
          ),
          foregroundDecoration: DanaviewDepth.focusRing(focused: state.focused, borderRadius: DanaviewRadius.controlAll),
          child: DanaviewIcon(icon, size: 20, color: value ? DanaviewColors.primaryLight : DanaviewColors.textPrimary),
        );
        return Opacity(
          opacity: onPressed == null ? DanaviewColors.disabledOpacity : 1,
          child: SizedBox(width: DanaviewSpacing.minTapTarget, height: DanaviewSpacing.minTapTarget, child: Center(child: box)),
        );
      },
    );
  }
}

// -------------------------------------------------------------------------------------------------
// In the rich editor
// -------------------------------------------------------------------------------------------------

/// The toolbar above the rich cue editor's field (see the file header): its range follows the
/// field's selection (a collapsed cursor styles the whole cue).
class StyleToolbarFrame extends StatefulWidget {
  /// Creates the frame around [child] (the editor's field).
  const StyleToolbarFrame({
    super.key,
    required this.track,
    required this.cue,
    required this.controller,
    required this.child,
    this.enabled = true,
    this.onAskAi,
    this.onLineSettings,
  });

  /// The subtitle track.
  final Track track;

  /// The edited cue.
  final SubtitleCue cue;

  /// The editor's controller (selection).
  final RichCueController controller;

  /// The field.
  final Widget child;

  /// Whether the toolbar edits.
  final bool enabled;

  /// Ask AI (null hides the button).
  final VoidCallback? onAskAi;

  /// Opens the cue section (null hides the button).
  final VoidCallback? onLineSettings;

  @override
  State<StyleToolbarFrame> createState() => _StyleToolbarFrameState();
}

class _StyleToolbarFrameState extends State<StyleToolbarFrame> {
  final GlobalKey<StyleToolbarState> _toolbar = GlobalKey<StyleToolbarState>(debugLabel: 'StyleToolbarFrame.toolbar');

  /// Whether the field shows the model's text (no composing, nothing pending).
  bool get _inSync => !widget.controller.isComposing && widget.controller.text == widget.cue.text;

  GraphemeRange? get _range {
    final r = widget.controller.graphemeSelection;
    return r == null || r.isEmpty ? null : r;
  }

  void _toggle(CueStyleField field) {
    if (!widget.enabled || !_inSync) return;
    _toolbar.currentState?.toggle(field);
  }

  @override
  Widget build(BuildContext context) {
    final bindings = <ShortcutActivator, VoidCallback>{
      for (final (key, field) in [
        (LogicalKeyboardKey.keyB, CueStyleField.bold),
        (LogicalKeyboardKey.keyI, CueStyleField.italic),
        (LogicalKeyboardKey.keyU, CueStyleField.underline),
      ]) ...{
        SingleActivator(key, meta: true): () => _toggle(field),
        SingleActivator(key, control: true): () => _toggle(field),
      },
    };
    return CallbackShortcuts(
      bindings: bindings,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListenableBuilder(
            listenable: widget.controller,
            builder: (context, _) => StyleToolbar(
              key: _toolbar,
              track: widget.track,
              cues: [widget.cue],
              range: _inSync ? _range : null,
              enabled: widget.enabled && _inSync,
              onAskAi: widget.onAskAi,
              onLineSettings: widget.onLineSettings,
            ),
          ),
          const SizedBox(height: DanaviewSpacing.xs),
          widget.child,
        ],
      ),
    );
  }
}

// -------------------------------------------------------------------------------------------------
// Several lines
// -------------------------------------------------------------------------------------------------

/// Styles the whole cues [cueIds] of [track] in project [projectId] from a sheet.
Future<void> showCueStyleSheet(BuildContext context, {required ProjectId projectId, required TrackId track, required List<ItemId> cueIds}) =>
    showDanaviewSheet<void>(
      context,
      title: RichTextStrings.styleLines(cueIds.length),
      builder: (_) => EditorScope(projectId: projectId, child: CueStyleSheet(track: track, cueIds: cueIds)),
    );

/// The content of [showCueStyleSheet]: the toolbar over the current versions of the cues.
class CueStyleSheet extends ConsumerWidget {
  /// Creates the sheet content.
  const CueStyleSheet({super.key, required this.track, required this.cueIds});

  /// The lane.
  final TrackId track;

  /// The cues.
  final List<ItemId> cueIds;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = EditorScope.idOf(context);
    final project = ref.watch(editorControllerProvider(id).select((s) => s.project));
    final canEdit = ref.watch(editorControllerProvider(id).select((s) => s.isReady));
    final lane = project?.tracks.where((t) => t.id == track).firstOrNull;
    if (project == null || lane == null) return const SizedBox.shrink();
    final cues = [
      for (final c in cueIds)
        if (project.index.locate(c)?.item case final SubtitleCue cue) cue,
    ];
    return KeyedSubtree(
      key: StyleToolbarKeys.sheet,
      child: StyleToolbar(track: lane, cues: cues, enabled: canEdit && !lane.locked),
    );
  }
}
