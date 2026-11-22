// OWNER: AIS-18
//
// "Style for this line" of the cue section (AI_STUDIO_PLAN §4.3 U13): the style toolbar in
// whole-cue mode, a text size slider, one row per field the cue-level override sets (its value and
// a Reset that clears only that field, `ClearCueStyle` with `fields`) and "Reset to track style"
// (`ClearCueStyle` of the whole cue-level override). Word spans are left alone: they belong to the
// rich editor's selection styling.
//
// Also the edit helpers the cue section's rows share ([CueSectionEdits]): a slider gesture is one
// transaction, a discrete step or a switch one history entry.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/eval.dart' show CueStyleField;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show ApplyCueStyle, ClearCueStyle, EditCommand, EditResult;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/rich_text_strings.dart';
import '../../editor_scope.dart';
import '../../inspector/color_field.dart' show ColorFieldStrings;
import '../../inspector/inspector_rows.dart';
import '../../state/editor_controller.dart';
import '../../text/font_catalog.dart' show fontCatalogProvider;
import '../../../app/editor_providers.dart';
import '../transcript/style_toolbar.dart';

/// The keys of the cue section's parts (tests).
abstract final class CueSectionKeys {
  /// The section's scroll view.
  static const ValueKey<String> scroll = ValueKey<String>('cue.scroll');

  /// Back.
  static const ValueKey<String> back = ValueKey<String>('cue.back');

  /// No focused cue / cue gone.
  static const ValueKey<String> notice = ValueKey<String>('cue.notice');

  /// A row or control by [name].
  static ValueKey<String> row(String name) => ValueKey<String>('cue.$name');

  /// The Reset of override field [field].
  static ValueKey<String> reset(CueStyleField field) => ValueKey<String>('cue.reset.${field.name}');
}

/// Shared edit helpers of the cue section's rows.
mixin CueSectionEdits<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  final Map<String, InspectorEditSession> _sessions = {};
  final Map<String, double> _live = {};

  /// The open editor.
  EditorController get editor => ref.read(editorControllerProvider(EditorScope.idOf(context)).notifier);

  /// The edited cue's id (the coalescing keys).
  ItemId get cueId;

  @override
  void dispose() {
    for (final s in _sessions.values) {
      s.dispose();
    }
    super.dispose();
  }

  /// Applies [command] as one history entry (null: nothing to do).
  EditResult? run(EditCommand? command) => command == null ? null : editor.apply(command);

  InspectorEditSession _session(String key, String label) {
    final s = _sessions[key] ??= InspectorEditSession(editor: editor, label: label, coalesceKey: '');
    s
      ..editor = editor
      ..label = label
      ..coalesceKey = 'cue:$cueId:$key';
    return s;
  }

  /// A slider row: a drag is one transaction, a typed value one entry.
  Widget slider(
    String key, {
    required String label,
    required String history,
    required double value,
    required double min,
    required double max,
    required double step,
    required bool ready,
    required EditCommand Function(double v) command,
    double displayScale = 1,
    String unit = '',
    double? defaultValue,
  }) {
    final s = _session(key, history);
    double clamp(double v) => v.clamp(min, max).toDouble();
    return InspectorSliderRow(
      key: CueSectionKeys.row(key),
      label: label,
      value: _live[key] ?? clamp(value),
      min: min,
      max: max,
      step: step,
      displayScale: displayScale,
      unit: unit,
      defaultValue: defaultValue,
      enabled: ready,
      onChangeStart: (_) => s.start(),
      onChanged: (v) {
        setState(() => _live[key] = v);
        s.change(command(clamp(v)));
      },
      onChangeEnd: (_) {
        s.end();
        setState(() => _live.remove(key));
      },
      onSubmitted: (v) => s.apply(command(clamp(v))),
    );
  }
}

/// The label text style of the section.
TextStyle get cueLabelStyle => DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary);

/// The value text style of the section.
TextStyle get cueValueStyle => DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary);

/// The section's group title.
Widget cueGroupTitle(String title) => Padding(
      padding: const EdgeInsets.only(top: DanaviewSpacing.md, bottom: DanaviewSpacing.xs),
      child: Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textSecondary, fontWeight: FontWeight.w600),
      ),
    );

/// "Style for this line" of [cue] on [track].
class CueOverrideRows extends ConsumerStatefulWidget {
  /// Creates the rows.
  const CueOverrideRows({super.key, required this.track, required this.cue, required this.ready});

  /// The lane.
  final Track track;

  /// The cue.
  final SubtitleCue cue;

  /// Whether the rows edit.
  final bool ready;

  @override
  ConsumerState<CueOverrideRows> createState() => _CueOverrideRowsState();
}

class _CueOverrideRowsState extends ConsumerState<CueOverrideRows> with CueSectionEdits<CueOverrideRows> {
  @override
  ItemId get cueId => widget.cue.id;

  String _hex(int argb) => ColorFieldStrings.value(Color(argb | 0xFF000000));

  String _onOff(bool v) => v ? RichTextStrings.on : RichTextStrings.off;

  /// The rows of the fields [o] sets: (field, label, value).
  List<(CueStyleField, String, String)> _rows(CueStyleOverride o) {
    final catalog = ref.watch(fontCatalogProvider);
    return [
      if (o.fontFamily case final f?) (CueStyleField.fontFamily, RichTextStrings.font, catalog.displayName(f)),
      if (o.sizeScale case final v?) (CueStyleField.sizeScale, RichTextStrings.size, RichTextStrings.sizePercent(v)),
      if (o.bold case final v?) (CueStyleField.bold, RichTextStrings.bold, _onOff(v)),
      if (o.italic case final v?) (CueStyleField.italic, RichTextStrings.italic, _onOff(v)),
      if (o.underline case final v?) (CueStyleField.underline, RichTextStrings.underline, _onOff(v)),
      if (o.strike case final v?) (CueStyleField.strike, RichTextStrings.strike, _onOff(v)),
      if (o.color case final v?) (CueStyleField.color, RichTextStrings.colour, _hex(v)),
      if (!o.highlight.isInherit) (CueStyleField.highlight, RichTextStrings.highlight, o.highlight.hasValue ? _hex(o.highlight.value) : _onOff(false)),
      if (!o.outline.isInherit) (CueStyleField.outline, RichTextStrings.outline, o.outline.hasValue ? _hex(o.outline.value.color) : _onOff(false)),
      if (!o.shadow.isInherit) (CueStyleField.shadow, RichTextStrings.shadow, _onOff(o.shadow.hasValue)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cue = widget.cue;
    final ready = widget.ready;
    final o = cue.styleOverride ?? CueStyleOverride.none;
    final ids = {cue.id};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        cueGroupTitle(RichTextStrings.styleForLine),
        StyleToolbar(key: CueSectionKeys.row('toolbar'), track: widget.track, cues: [cue], enabled: ready),
        slider('size',
            label: RichTextStrings.size,
            history: RichTextStrings.historyStyle,
            value: o.sizeScale ?? 1,
            min: minCueSizeScale,
            max: maxCueSizeScale,
            step: 0.05,
            displayScale: 100,
            unit: RichTextStrings.percent,
            defaultValue: 1,
            ready: ready,
            command: (v) => ApplyCueStyle(ids, CueStyleOverride(sizeScale: (v * 100).roundToDouble() / 100))),
        for (final (field, label, value) in _rows(o))
          SizedBox(
            key: CueSectionKeys.row('field.${field.name}'),
            height: DanaviewSpacing.minTapTarget,
            child: Row(
              children: [
                Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: cueLabelStyle)),
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.sm),
                    child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: cueValueStyle),
                  ),
                ),
                DanaviewIconButton(
                  key: CueSectionKeys.reset(field),
                  icon: DanaviewIcons.reset,
                  size: 40,
                  iconSize: 18,
                  tooltip: RichTextStrings.resetField(label),
                  semanticLabel: RichTextStrings.resetField(label),
                  onPressed: ready ? () => run(ClearCueStyle(ids, fields: {field})) : null,
                ),
              ],
            ),
          ),
        const SizedBox(height: DanaviewSpacing.xs),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: DanaviewButton.secondary(
            key: CueSectionKeys.row('resetAll'),
            label: RichTextStrings.resetToTrack,
            icon: DanaviewIcons.reset,
            size: DanaviewButtonSize.sm,
            onPressed: ready && cue.styleOverride != null ? () => run(ClearCueStyle(ids)) : null,
          ),
        ),
      ],
    );
  }
}
