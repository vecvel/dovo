// OWNER: UX-16
//
// The labelled rows of an editor's adjustment panels, plain data in and callbacks out:
// * DovoSliderRow: label, an optional keyframe toggle (any widget), DovoSlider (bipolar ranges fill
//   from `origin: 0`), the value as text that turns into a DovoNumberField when tapped; a double tap
//   on the label (or the semantics action) resets to the default (not on the track, where it would
//   delay taps). Values are in model units; the text shows `value x displayScale` with the unit.
// * DovoNumberRow (DovoNumberField), DovoToggleRow (DovoSwitchRow), DovoChoiceRow
//   (DovoSegmentedControl), DovoColorRow (DovoColorField over DovoColorPicker).
// What a change does (history, keyframes, engine) stays with the editor that builds the rows.

import 'dart:math' as math;

import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/widgets.dart';

import '../components/dovo_chips.dart';
import '../components/dovo_menu.dart';
import '../components/dovo_number_field.dart';
import '../components/dovo_pressable.dart';
import '../components/dovo_slider.dart';
import '../components/dovo_switch.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_color_field.dart';
import 'dovo_expanded_hit_area.dart';

/// How the rows show values.
abstract final class DovoValueFormat {
  /// Semantics action that resets a row.
  static const String resetLabel = 'Reset to default';

  /// Fraction digits that show [displayStep] exactly (0..3).
  static int digitsFor(double displayStep) {
    if (!(displayStep > 0) || !displayStep.isFinite) return 0;
    for (var d = 0; d <= 3; d++) {
      final scaled = displayStep * math.pow(10, d);
      if ((scaled - scaled.roundToDouble()).abs() < 1e-6) return d;
    }
    return 3;
  }

  /// [value] (model units) as shown: scaled, rounded and with its unit ("45 %", "-12°", "0.5 s").
  static String format(double value, {double displayScale = 1, int fractionDigits = 0, String unit = ''}) {
    var shown = value * displayScale;
    if (shown.abs() < math.pow(10, -fractionDigits) / 2) shown = 0;
    final text = shown.toStringAsFixed(fractionDigits);
    if (unit.isEmpty) return text;
    return unit == '°' || unit == '%' ? '$text$unit' : '$text $unit';
  }
}

TextStyle get _labelStyle => DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family);
TextStyle get _valueStyle => DovoTextStyles.caption.copyWith(
      fontFamily: DovoFonts.family,
      color: DovoColors.textSecondary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

/// Slider-like row with keyframe toggle and value entry. Values are in model units;
/// the text shows `value × displayScale` with [unit].
class DovoSliderRow extends StatefulWidget {
  /// Creates the row.
  const DovoSliderRow({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    this.defaultValue,
    this.step = 0,
    this.displayScale = 1,
    this.unit = '',
    this.fractionDigits,
    this.origin,
    this.keyframeToggle,
    this.onChangeStart,
    this.onChanged,
    this.onChangeEnd,
    this.onSubmitted,
    this.enabled = true,
  });

  /// Label.
  final String label;

  /// Value (model units).
  final double value;

  /// Smallest value.
  final double min;

  /// Largest value.
  final double max;

  /// Default (double-tap reset); null disables reset.
  final double? defaultValue;

  /// Step (model units); 0 for continuous.
  final double step;

  /// Display factor (100 for percentages).
  final double displayScale;

  /// Display unit.
  final String unit;

  /// Shown fraction digits (default: from [step]).
  final int? fractionDigits;

  /// Where the fill starts; defaults to 0 for ranges that cross 0 (bipolar values).
  final double? origin;

  /// The keyframe toggle, or null.
  final Widget? keyframeToggle;

  /// A drag or step starts.
  final ValueChanged<double>? onChangeStart;

  /// Every change.
  final ValueChanged<double>? onChanged;

  /// A drag or step ends.
  final ValueChanged<double>? onChangeEnd;

  /// A typed value or a reset (one command).
  final ValueChanged<double>? onSubmitted;

  /// Whether the row accepts edits.
  final bool enabled;

  /// Fraction digits used for [step] and [displayScale].
  int get digits => fractionDigits ?? DovoValueFormat.digitsFor(step * displayScale);

  /// The value text.
  String get valueText => DovoValueFormat.format(value, displayScale: displayScale, fractionDigits: digits, unit: unit);

  @override
  State<DovoSliderRow> createState() => _DovoSliderRowState();
}

class _DovoSliderRowState extends State<DovoSliderRow> {
  bool _editing = false;
  final FocusNode _fieldFocus = FocusNode(debugLabel: 'DovoSliderRow.field');

  @override
  void initState() {
    super.initState();
    _fieldFocus.addListener(_onFieldFocus);
  }

  void _onFieldFocus() {
    if (!_fieldFocus.hasFocus && _editing && mounted) setState(() => _editing = false);
  }

  @override
  void dispose() {
    _fieldFocus.removeListener(_onFieldFocus);
    _fieldFocus.dispose();
    super.dispose();
  }

  void _reset() {
    final d = widget.defaultValue;
    if (d == null || !widget.enabled) return;
    widget.onSubmitted?.call(d);
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final enabled = w.enabled && w.onChanged != null;
    final min = math.min(w.min, w.max);
    final max = math.max(w.min, w.max);
    final value = w.value.clamp(min, max).toDouble();
    final span = max - min;
    final divisions = w.step > 0 && span > 0 && span / w.step <= 2000 ? (span / w.step).round() : null;
    final origin = w.origin ?? (min < 0 && max > 0 ? 0.0 : null);
    final displayStep = w.step > 0 ? w.step * w.displayScale : math.pow(10, -w.digits).toDouble();

    final Widget valueWidget = _editing
        ? SizedBox(
            width: 112,
            child: DovoNumberField(
              value: value * w.displayScale,
              min: min * w.displayScale,
              max: max * w.displayScale,
              step: displayStep,
              fractionDigits: w.digits,
              unit: w.unit.isEmpty ? null : w.unit,
              semanticLabel: w.label,
              showSteppers: false,
              autofocus: true,
              focusNode: _fieldFocus,
              enabled: enabled,
              onChanged: (shown) {
                w.onSubmitted?.call(shown / w.displayScale);
                setState(() => _editing = false);
              },
            ),
          )
        // The chip stays 32 px tall in the row; its hit area and screen-reader frame are 44×44
        // (DovoExpandedHitArea), and the pressable's label carries the value, so it is read once.
        : DovoExpandedHitArea(
            child: DovoPressable(
              onTap: enabled && w.onSubmitted != null ? () => setState(() => _editing = true) : null,
              semanticLabel: '${w.label}, ${w.valueText}',
              borderRadius: DovoRadius.controlAll,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 44, minHeight: 32),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    widthFactor: 1,
                    child: ExcludeSemantics(child: Text(w.valueText, maxLines: 1, softWrap: false, style: _valueStyle)),
                  ),
                ),
              ),
            ),
          );

    return Semantics(
      customSemanticsActions:
          w.defaultValue == null || !enabled ? null : {const CustomSemanticsAction(label: DovoValueFormat.resetLabel): _reset},
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xxs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onDoubleTap: w.defaultValue == null || !enabled ? null : _reset,
                    child: Text(w.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: _labelStyle),
                  ),
                ),
                if (w.keyframeToggle != null) w.keyframeToggle!,
                Flexible(child: valueWidget),
              ],
            ),
            SizedBox(
              height: 32,
              child: DovoSlider(
                value: value,
                min: min,
                max: span > 0 ? max : min + 1,
                divisions: divisions,
                origin: origin,
                semanticLabel: w.label,
                semanticFormatter: (v) => DovoValueFormat.format(v, displayScale: w.displayScale, fractionDigits: w.digits, unit: w.unit),
                onChangeStart: enabled ? w.onChangeStart : null,
                onChanged: enabled && span > 0 ? w.onChanged : null,
                onChangeEnd: enabled ? w.onChangeEnd : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Numeric row: label and a DovoNumberField.
class DovoNumberRow extends StatelessWidget {
  /// Creates the row; values are in display units.
  const DovoNumberRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.min = double.negativeInfinity,
    this.max = double.infinity,
    this.step = 1,
    this.fractionDigits,
    this.unit,
    this.keyframeToggle,
    this.enabled = true,
  });

  /// Label.
  final String label;

  /// Value.
  final double value;

  /// Committed edits.
  final ValueChanged<double>? onChanged;

  /// Smallest value.
  final double min;

  /// Largest value.
  final double max;

  /// Step.
  final double step;

  /// Fraction digits.
  final int? fractionDigits;

  /// Unit.
  final String? unit;

  /// The keyframe toggle, or null.
  final Widget? keyframeToggle;

  /// Whether the row accepts edits.
  final bool enabled;

  /// Widest the number field grows (half the row at most); steppers show from
  /// [DovoNumberField.minWidthForSteppers].
  static const double maxFieldWidth = 184;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Wide panels give the field room past the stepper threshold so a value such as
          // "3.00 s" is not clipped between the steppers.
          final fieldWidth = math.min(maxFieldWidth, constraints.maxWidth * 0.5);
          return Row(
            children: [
              Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: _labelStyle)),
              if (keyframeToggle != null) keyframeToggle!,
              SizedBox(
                width: fieldWidth,
                child: DovoNumberField(
                  value: value,
                  min: min,
                  max: max,
                  step: step,
                  fractionDigits: fractionDigits,
                  unit: unit,
                  semanticLabel: label,
                  showSteppers: fieldWidth >= DovoNumberField.minWidthForSteppers,
                  enabled: enabled,
                  onChanged: enabled ? onChanged : null,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Switch row.
class DovoToggleRow extends StatelessWidget {
  /// Creates the row.
  const DovoToggleRow({super.key, required this.label, required this.value, required this.onChanged, this.subtitle});

  /// Label.
  final String label;

  /// Value.
  final bool value;

  /// Edits (null disables the row).
  final ValueChanged<bool>? onChanged;

  /// Optional second line.
  final String? subtitle;

  @override
  Widget build(BuildContext context) => DovoSwitchRow(title: label, subtitle: subtitle, value: value, onChanged: onChanged, dense: true);
}

/// Segmented or chip choice row.
class DovoChoiceRow<T> extends StatelessWidget {
  /// Creates the row.
  const DovoChoiceRow(
      {super.key, required this.label, required this.value, required this.options, required this.onChanged, this.enabled = true});

  /// Label.
  final String label;

  /// Value.
  final T value;

  /// Options.
  final List<DovoOption<T>> options;

  /// Edits.
  final ValueChanged<T> onChanged;

  /// Whether the row accepts edits.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: _labelStyle),
          const SizedBox(height: DovoSpacing.xs),
          DovoSegmentedControl<T>(value: value, options: options, onChanged: onChanged, enabled: enabled),
        ],
      ),
    );
  }
}

/// Colour swatch row.
class DovoColorRow extends StatelessWidget {
  /// Creates the row.
  const DovoColorRow({
    super.key,
    required this.label,
    required this.color,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    this.showOpacity = false,
    this.enabled = true,
  });

  /// Label.
  final String label;

  /// Colour.
  final Color color;

  /// Every edit.
  final ValueChanged<Color> onChanged;

  /// A gesture starts.
  final ValueChanged<Color>? onChangeStart;

  /// A gesture ends.
  final ValueChanged<Color>? onChangeEnd;

  /// Shows the opacity strip.
  final bool showOpacity;

  /// Whether the row accepts edits.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xxs),
      child: Row(
        children: [
          Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: _labelStyle)),
          // The value sits against the swatch, not halfway along the row.
          Flexible(
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.sm),
                child: Text(
                  DovoColorFieldStrings.value(color, alpha: showOpacity),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _valueStyle,
                ),
              ),
            ),
          ),
          DovoColorField(
            color: color,
            label: label,
            showOpacity: showOpacity,
            enabled: enabled,
            onChangeStart: onChangeStart,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ],
      ),
    );
  }
}
