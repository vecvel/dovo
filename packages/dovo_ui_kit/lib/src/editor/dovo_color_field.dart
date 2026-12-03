// OWNER: UX-16
//
// DovoColorField: a colour swatch that opens DovoColorPicker in a sheet. Edits stream
// through [onChanged] bracketed by [onChangeStart]/[onChangeEnd] (every picker gesture, swatch or
// hex entry), so the caller can turn one gesture into one history entry (EditTransaction). The
// sheet keeps its own copy of the colour, so it follows the edits even though the route does not
// rebuild with the inspector.

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../components/dovo_color_picker.dart';
import '../components/dovo_pressable.dart';
import '../components/dovo_sheet.dart';
import '../theme/dovo_tokens.dart';

/// Copy of the colour field.
abstract final class DovoColorFieldStrings {
  /// Default sheet title and semantics label.
  static const String color = 'Colour';

  /// Semantics hint of the swatch.
  static const String hint = 'Opens the colour picker';

  /// Semantics value ("#FF8800").
  static String value(Color color, {bool alpha = false}) => '#${DovoColorPicker.formatHex(color, includeAlpha: alpha)}';
}

/// A swatch that opens DovoColorPicker.
class DovoColorField extends StatelessWidget {
  /// Creates the field.
  const DovoColorField({
    super.key,
    required this.color,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    this.label = DovoColorFieldStrings.color,
    this.showOpacity = false,
    this.onEyedropper,
    this.enabled = true,
    this.size = 32,
  });

  /// The colour.
  final Color color;

  /// Every edit.
  final ValueChanged<Color> onChanged;

  /// An edit gesture starts.
  final ValueChanged<Color>? onChangeStart;

  /// An edit gesture ends.
  final ValueChanged<Color>? onChangeEnd;

  /// Sheet title and semantics label.
  final String label;

  /// Shows the opacity strip.
  final bool showOpacity;

  /// Picks a colour from the preview, or null.
  final FutureOr<Color?> Function()? onEyedropper;

  /// Whether the swatch opens the picker.
  final bool enabled;

  /// Swatch size.
  final double size;

  /// Opens the picker sheet.
  Future<void> open(BuildContext context) {
    final current = ValueNotifier<Color>(color);
    return showDovoSheet<void>(
      context,
      title: label,
      builder: (context) => ValueListenableBuilder<Color>(
        valueListenable: current,
        builder: (context, value, _) => DovoColorPicker(
          color: value,
          showOpacity: showOpacity,
          onEyedropper: onEyedropper,
          semanticLabel: label,
          onChangeStart: onChangeStart,
          onChangeEnd: onChangeEnd,
          onChanged: (c) {
            current.value = c;
            onChanged(c);
          },
        ),
      ),
    ).whenComplete(current.dispose);
  }

  @override
  Widget build(BuildContext context) {
    final target = context.isTouchPlatform ? DovoSpacing.minTapTarget : 0.0;
    return DovoPressable(
      onTap: enabled ? () => open(context) : null,
      enabled: enabled,
      semanticLabel: '$label, ${DovoColorFieldStrings.value(color, alpha: showOpacity)}',
      tooltip: label,
      borderRadius: DovoRadius.tileAll,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: target, minHeight: target),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: SizedBox(
            width: size,
            height: size,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: color,
                borderRadius: DovoRadius.tileAll,
                border: const Border.fromBorderSide(DovoBorders.hairline),
                boxShadow: DovoShadows.subtle,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
