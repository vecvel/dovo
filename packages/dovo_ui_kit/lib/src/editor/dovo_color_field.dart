// OWNER: UX-16
//
// DovoColorField: a colour swatch that opens DovoColorPicker in a sheet. Edits stream
// through [onChanged] bracketed by [onChangeStart]/[onChangeEnd] (every picker gesture, swatch or
// hex entry), so the caller can turn one gesture into one history entry (EditTransaction). The
// sheet keeps its own copy of the colour, so it follows the edits even though the route does not
// rebuild with the inspector.
//
// Besides the picker's own swatches the sheet can offer rows of colours ([swatchGroups], such as
// the colours of the photo being edited) and the colours picked last ([recentColors], shared by
// every field given the same store). With [eyedropperHidesSheet] the eyedropper closes the sheet
// while the colour is picked on the picture under it, then opens it again with that colour.

import 'dart:async';

import 'package:flutter/foundation.dart';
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

  /// The row of colours picked last.
  static const String recent = 'Recent';

  /// The eyedropper button.
  static const String eyedropper = 'Pick a colour from the photo';

  /// Semantics value ("#FF8800").
  static String value(Color color, {bool alpha = false}) => '#${DovoColorPicker.formatHex(color, includeAlpha: alpha)}';
}

/// The colours picked last, newest first, shared by the colour fields given the same store.
class DovoRecentColors extends ValueNotifier<List<Color>> {
  /// An empty store keeping at most [limit] colours.
  DovoRecentColors({this.limit = 8}) : super(const []);

  /// The store the app's colour fields share (the app keeps it between runs).
  static final DovoRecentColors shared = DovoRecentColors();

  /// The most colours kept.
  final int limit;

  /// Puts [color] first (once: the same colour picked again moves up).
  void add(Color color) {
    final argb = color.toARGB32();
    value = List.unmodifiable([color, ...value.where((c) => c.toARGB32() != argb)].take(limit));
  }

  /// Puts colours kept from an earlier run ([kept], newest first) after any picked since, each
  /// once, up to [limit].
  void restore(Iterable<Color> kept) {
    final seen = <int>{};
    value = List.unmodifiable([...value, ...kept].where((c) => seen.add(c.toARGB32())).take(limit));
  }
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
    this.eyedropperHidesSheet = false,
    this.swatchGroups,
    this.recentColors,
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

  /// Whether the sheet closes while [onEyedropper] runs (the picture is under it) and opens again
  /// with the colour picked.
  final bool eyedropperHidesSheet;

  /// Rows of colours offered above the picker's own (they may change while the sheet is open).
  final ValueListenable<List<DovoSwatchGroup>>? swatchGroups;

  /// The colours picked last: offered as a row, and the colour chosen is added when the sheet
  /// closes.
  final DovoRecentColors? recentColors;

  /// Whether the swatch opens the picker.
  final bool enabled;

  /// Swatch size.
  final double size;

  /// Opens the picker sheet.
  Future<void> open(BuildContext context) async {
    final initial = color.toARGB32();
    var current = color;
    final recents = recentColors;
    final groups = swatchGroups;
    while (true) {
      final value = ValueNotifier<Color>(current);
      var eyedrop = false;
      final eyedropper = onEyedropper;
      await showDovoSheet<void>(
        context,
        title: label,
        builder: (sheet) => ListenableBuilder(
          listenable: Listenable.merge([value, if (groups != null) groups, if (recents != null) recents]),
          builder: (context, _) => DovoColorPicker(
            color: value.value,
            showOpacity: showOpacity,
            swatchGroups: [
              ...?groups?.value,
              if (recents != null) DovoSwatchGroup(DovoColorFieldStrings.recent, recents.value),
            ],
            onEyedropper: eyedropper == null
                ? null
                : eyedropperHidesSheet
                    ? () {
                        eyedrop = true;
                        Navigator.of(sheet).pop();
                        return null;
                      }
                    : eyedropper,
            eyedropperLabel: DovoColorFieldStrings.eyedropper,
            semanticLabel: label,
            onChangeStart: onChangeStart,
            onChangeEnd: onChangeEnd,
            onChanged: (c) {
              value.value = c;
              current = c;
              onChanged(c);
            },
          ),
        ),
      );
      value.dispose();
      if (!eyedrop || eyedropper == null || !context.mounted) break;
      final picked = await eyedropper();
      if (!context.mounted) break;
      if (picked != null) {
        current = showOpacity ? picked : picked.withValues(alpha: 1);
        onChangeStart?.call(current);
        onChanged(current);
        onChangeEnd?.call(current);
      }
    }
    if (recents != null && current.toARGB32() != initial) recents.add(current);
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
