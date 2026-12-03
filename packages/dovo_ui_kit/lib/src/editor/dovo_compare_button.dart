// OWNER: UX-24
//
// The before/after button of an editor's adjustment panel: shows the original while a pointer is
// down on it. Assistive technology activates it as a toggle, since it cannot hold a press. What
// "the original" is stays with the editor; the button only reports the hold.

import 'package:flutter/widgets.dart';

import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';

/// The before/after hold button.
class DovoCompareButton extends StatelessWidget {
  /// Creates the button named [label], with the screen-reader [hint].
  const DovoCompareButton({
    super.key,
    required this.active,
    required this.onHold,
    required this.label,
    required this.hint,
    this.enabled = true,
  });

  /// Whether the original is showing.
  final bool active;

  /// Whether pressing does anything.
  final bool enabled;

  /// Called with true when the press starts and false when it ends or is cancelled.
  final ValueChanged<bool> onHold;

  /// Spoken name.
  final String label;

  /// Spoken hint (what a double tap does).
  final String hint;

  /// Diameter.
  static const double size = 44;

  @override
  Widget build(BuildContext context) {
    final color = active ? DovoColors.primaryTonal : DovoColors.surfaceElevated;
    return Semantics(
      button: true,
      toggled: active,
      enabled: enabled,
      label: label,
      hint: hint,
      excludeSemantics: true,
      onTap: enabled ? () => onHold(!active) : null,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: enabled ? (_) => onHold(true) : null,
        onPointerUp: (_) => onHold(false),
        onPointerCancel: (_) => onHold(false),
        child: Opacity(
          opacity: enabled ? 1 : DovoColors.disabledOpacity,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: const Border.fromBorderSide(DovoBorders.hairline),
              boxShadow: active ? DovoShadows.none : DovoShadows.subtle,
            ),
            child: DovoIcon(DovoIcons.compare, size: 22, color: active ? DovoColors.primaryLight : DovoColors.textPrimary),
          ),
        ),
      ),
    );
  }
}
