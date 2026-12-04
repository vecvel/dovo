// OWNER: UX-16
//
// Inspector rows (ux.md §9.3). The labelled rows themselves (DovoSliderRow, DovoNumberRow,
// DovoToggleRow, DovoChoiceRow, DovoColorRow) are the kit's editor chrome; this file connects them
// to the open project:
// * InspectorPropertyRow generates the right row from `PropertyKey` metadata (CORE-05: name, unit,
//   range, default, step, display scale, keyframable) for one item of the open editor and writes
//   through `SetProperty` (keyframe-aware at the playhead):
//     slider drag     onChangeStart → (first move) beginTransaction(label) → tx.update per move
//                     → onChangeEnd tx.commit(): one history entry, one plan patch;
//     discrete steps  (arrow keys, semantics increase/decrease, a tap on the track): one command
//                     each, coalesced into one history entry while they come < 500 ms apart;
//     typed value, reset and switches: one command each.
//   Keyframed properties show their value at the playhead; static ones never listen to it.
// * `InspectorRows.forItem(item, keys)` builds the rows of a list of keys (panels list the keys
//   of a section; keys that do not apply to the item are left out).

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_editor_core/eval.dart' show evaluate;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show EditCommand, SetProperty;
import 'package:dovo_render/plan.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../app/editor_providers.dart';
import '../editor_scope.dart';
import '../state/editor_controller.dart';
import '../state/playhead_controller.dart';
import 'keyframe_toggle.dart';

/// Copy of the inspector rows.
abstract final class InspectorRowStrings {
  /// The row label of [key] (the UI's table keyed by id; the core display name otherwise).
  static String labelOf(PropertyKey<Object?> key) => _labels[key.id] ?? key.displayName;

  static const Map<String, String> _labels = {
    'transform.opacity': 'Opacity',
    'audio.volume': 'Volume',
  };

  /// "Position X".
  static String axis(String label, int axis) => '$label ${axis == 0 ? 'X' : 'Y'}';
}

/// Formatting and helpers shared by the rows.
abstract final class InspectorRows {
  /// The clock of the 500 ms step coalescing (tests replace it).
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  /// Steps closer than this join one history entry.
  static const Duration stepCoalesceWindow = Duration(milliseconds: 500);

  /// The rows of [keys] for [item] (keys that do not apply are skipped at build time).
  static List<Widget> forItem(ItemId item, Iterable<PropertyKey<Object?>> keys,
          {Map<String, List<DovoOption<Object?>>> options = const {}}) =>
      [
        for (final k in keys) InspectorPropertyRow(key: ValueKey<String>('row.${k.id}'), item: item, property: k, options: options[k.id]),
      ];
}

// -------------------------------------------------------------------------------------------------
// Rows generated from PropertyKey metadata
// -------------------------------------------------------------------------------------------------

/// Turns slider and colour gestures into history entries (see the file comment).
class InspectorEditSession {
  /// Creates the session for edits of [editor] labelled [label]; [coalesceKey] names the property
  /// (steps of the same property within 500 ms join one entry).
  InspectorEditSession({required this.editor, required this.label, required this.coalesceKey});

  /// The editor.
  EditorController editor;

  /// History label.
  String label;

  /// Coalescing key base.
  String coalesceKey;

  EditTransaction? _tx;
  EditCommand? _pending;
  int _changes = 0;
  bool _active = false;
  DateTime? _lastStep;
  int _serial = 0;

  /// Whether a gesture is running.
  bool get active => _active;

  /// A gesture starts.
  void start() {
    _active = true;
    _changes = 0;
    _pending = null;
  }

  /// A gesture moves to [command]'s value. The first change is held: a single change followed by
  /// [end] is a discrete step; a second change opens the transaction.
  void change(EditCommand command) {
    if (!_active) start();
    _changes++;
    final tx = _tx;
    if (tx != null) {
      tx.update(command);
      return;
    }
    if (_changes == 1) {
      _pending = command;
      return;
    }
    _pending = null;
    (_tx = editor.beginTransaction(label)).update(command);
  }

  /// The gesture ends: commits the transaction, or applies the single step.
  void end() {
    final tx = _tx;
    final pending = _pending;
    _tx = null;
    _pending = null;
    _active = false;
    _changes = 0;
    if (tx != null) {
      if (tx.isOpen) tx.commit();
    } else if (pending != null) {
      step(pending);
    }
  }

  /// One discrete step, joined with the previous one when it came less than 500 ms ago.
  void step(EditCommand command) {
    final now = InspectorRows.clock();
    final last = _lastStep;
    if (last == null || now.difference(last) >= InspectorRows.stepCoalesceWindow) _serial++;
    _lastStep = now;
    editor.apply(command, coalesceKey: '$coalesceKey#$_serial');
  }

  /// One command outside any gesture (typed value, reset, switch).
  void apply(EditCommand command) {
    _lastStep = null;
    editor.apply(command);
  }

  /// Commits an open gesture (the row goes away mid-drag).
  void dispose() {
    final tx = _tx;
    _tx = null;
    if (tx != null && tx.isOpen) tx.commit();
  }
}

/// A slider row whose edits go through [session]: a drag is one transaction, a typed value one
/// entry. While dragging, [onLive] gets the shown value ([live]), and null when the drag ends.
DovoSliderRow sessionSliderRow({
  required Key key,
  required InspectorEditSession session,
  required String label,
  required double value,
  required double? live,
  required ValueChanged<double?> onLive,
  required double min,
  required double max,
  required double step,
  required bool enabled,
  required EditCommand Function(double v) command,
  double displayScale = 1,
  String unit = '',
  int? fractionDigits,
  double? defaultValue,
}) {
  double clamp(double v) => v.clamp(min, max).toDouble();
  return DovoSliderRow(
    key: key,
    label: label,
    value: live ?? clamp(value),
    min: min,
    max: max,
    step: step,
    displayScale: displayScale,
    unit: unit,
    fractionDigits: fractionDigits,
    defaultValue: defaultValue,
    enabled: enabled,
    onChangeStart: (_) => session.start(),
    onChanged: (v) {
      onLive(v);
      session.change(command(clamp(v)));
    },
    onChangeEnd: (_) {
      session.end();
      onLive(null);
    },
    onSubmitted: (v) => session.apply(command(clamp(v))),
  );
}

/// The row of [property] for [item] in the open editor, generated from the property's metadata.
class InspectorPropertyRow extends ConsumerStatefulWidget {
  /// Creates the row; [options] are required for choice properties (else the row is empty).
  const InspectorPropertyRow({super.key, required this.item, required this.property, this.label, this.options});

  /// The item.
  final ItemId item;

  /// The property.
  final PropertyKey<Object?> property;

  /// Label override.
  final String? label;

  /// Options of a choice property.
  final List<DovoOption<Object?>>? options;

  @override
  ConsumerState<InspectorPropertyRow> createState() => _InspectorPropertyRowState();
}

class _InspectorPropertyRowState extends ConsumerState<InspectorPropertyRow> {
  InspectorEditSession? _session;
  double? _live;
  int? _liveAxis;
  Color? _liveColor;

  @override
  void dispose() {
    _session?.dispose();
    super.dispose();
  }

  InspectorEditSession _sessionFor(EditorController editor) {
    final label = 'Change ${widget.property.displayName.toLowerCase()}';
    final key = '${widget.item}:${widget.property.id}';
    final s = _session ??= InspectorEditSession(editor: editor, label: label, coalesceKey: key);
    s
      ..editor = editor
      ..label = label
      ..coalesceKey = key;
    return s;
  }

  @override
  Widget build(BuildContext context) {
    final id = EditorScope.idOf(context);
    final key = widget.property;
    final item = ref.watch(editorControllerProvider(id).select((s) => s.project?.index.item(widget.item)));
    if (item == null || !key.appliesToItem(item)) return const SizedBox.shrink();
    final ready = ref.watch(editorControllerProvider(id).select((s) => s.isReady));
    final playhead = ref.watch(playheadProvider(id));
    final editor = ref.read(editorControllerProvider(id).notifier);
    final session = _sessionFor(editor);
    final animated = key.keyframable && KeyframeOps.isAnimated(keyframesOf(item), key);
    final label = widget.label ?? InspectorRowStrings.labelOf(key);
    if (!animated) return _row(item, playhead, session, label, ready, playhead.value);
    return ValueListenableBuilder<TimeUs>(
      valueListenable: playhead,
      builder: (context, t, _) => _row(item, playhead, session, label, ready, t),
    );
  }

  Object? _valueAt(TimelineItem item, TimeUs t) {
    final local = (t - item.start).clamp(0, math.max(0, item.duration - 1)).toInt();
    return evaluate<Object?>(item, widget.property, local);
  }

  Widget? _toggle(TimelineItem item, String label) =>
      widget.property.keyframable ? PropertyKeyframeToggle(item: item.id, property: widget.property, label: label) : null;

  Widget _row(TimelineItem item, PlayheadController playhead, InspectorEditSession session, String label, bool ready, TimeUs t) {
    final key = widget.property;
    final value = _valueAt(item, t);
    final items = [item.id];
    switch (key.valueKind) {
      case PropertyValueKind.number || PropertyValueKind.duration:
        final isInt = key.valueKind == PropertyValueKind.duration || value is int;
        EditCommand command(double v) {
          if (isInt) {
            final k = key as PropertyKey<int>;
            return SetProperty<int>(items, k, k.clamp(v.round()), at: playhead.value);
          }
          final k = key as PropertyKey<double>;
          return SetProperty<double>(items, k, k.clamp(v), at: playhead.value);
        }
        final current = (value as num?)?.toDouble() ?? 0;
        return DovoSliderRow(
          label: label,
          value: _liveAxis == -1 ? (_live ?? current) : current,
          min: key.min,
          max: key.max,
          step: key.step,
          displayScale: key.displayScale,
          unit: key.unit,
          defaultValue: (key.defaultValue as num?)?.toDouble(),
          enabled: ready,
          keyframeToggle: _toggle(item, label),
          onChangeStart: (_) => session.start(),
          onChanged: (v) {
            setState(() {
              _live = v;
              _liveAxis = -1;
            });
            session.change(command(v));
          },
          onChangeEnd: (_) {
            session.end();
            setState(() => _live = _liveAxis = null);
          },
          onSubmitted: (v) => session.apply(command(v)),
        );
      case PropertyValueKind.vec2:
        final current = value is Vec2 ? value : Vec2.zero;
        final def = key.defaultValue is Vec2 ? key.defaultValue! as Vec2 : Vec2.zero;
        Widget axisRow(int axis) {
          final axisLabel = InspectorRowStrings.axis(label, axis);
          EditCommand command(double v) {
            final base = _valueAt(item, playhead.value);
            final b = base is Vec2 ? base : current;
            final next = axis == 0 ? Vec2(v, b.y) : Vec2(b.x, v);
            final k = key as PropertyKey<Vec2>;
            return SetProperty<Vec2>(items, k, k.clamp(next), at: playhead.value);
          }

          final shown = axis == 0 ? current.x : current.y;
          return DovoSliderRow(
            key: ValueKey<int>(axis),
            label: axisLabel,
            value: _liveAxis == axis ? (_live ?? shown) : shown,
            min: key.min,
            max: key.max,
            step: key.step,
            displayScale: key.displayScale,
            unit: key.unit,
            defaultValue: axis == 0 ? def.x : def.y,
            enabled: ready,
            keyframeToggle: _toggle(item, label),
            onChangeStart: (_) => session.start(),
            onChanged: (v) {
              setState(() {
                _live = v;
                _liveAxis = axis;
              });
              session.change(command(v));
            },
            onChangeEnd: (_) {
              session.end();
              setState(() => _live = _liveAxis = null);
            },
            onSubmitted: (v) => session.apply(command(v)),
          );
        }

        return Column(mainAxisSize: MainAxisSize.min, children: [axisRow(0), axisRow(1)]);
      case PropertyValueKind.toggle:
        return DovoToggleRow(
          label: label,
          value: value == true,
          onChanged: ready ? (v) => session.apply(SetProperty<bool>(items, key as PropertyKey<bool>, v, at: playhead.value)) : null,
        );
      case PropertyValueKind.choice:
        final options = widget.options;
        if (options == null || options.isEmpty) return const SizedBox.shrink();
        return DovoChoiceRow<Object?>(
          label: label,
          value: value,
          options: options,
          enabled: ready,
          onChanged: (v) => session.apply(SetProperty<Object?>(items, key, v, at: playhead.value)),
        );
      case PropertyValueKind.color:
        final color = _liveColor ?? Color(value is int ? value : 0xFFFFFFFF);
        EditCommand command(Color c) => SetProperty<int>(items, key as PropertyKey<int>, c.toARGB32(), at: playhead.value);
        return DovoColorRow(
          label: label,
          color: color,
          enabled: ready,
          onChangeStart: (_) => session.start(),
          onChanged: (c) {
            if (!session.active) {
              session.apply(command(c));
              return;
            }
            setState(() => _liveColor = c);
            session.change(command(c));
          },
          onChangeEnd: (_) {
            session.end();
            setState(() => _liveColor = null);
          },
        );
      case PropertyValueKind.text || PropertyValueKind.rect:
        // Free text (font ids) and rectangles (crop) have dedicated editors in their panels.
        return const SizedBox.shrink();
    }
  }
}
