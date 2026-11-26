import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Paints [color] from [child]'s bottom edge down behind the on-screen keyboard, so the
/// keyboard's rounded top corners show the surface they sit on (a sheet, a bar, a panel) instead of
/// whatever happens to be under it (owner 2026-11-27: no empty wedges at the keyboard's corners).
/// Use it on a surface whose bottom edge rests on the keyboard. It is never hit, and it draws
/// nothing while no keyboard is up.
class DovoKeyboardSkirt extends StatelessWidget {
  const DovoKeyboardSkirt({super.key, required this.color, required this.child});

  /// The surface's colour.
  final Color color;

  /// The surface.
  final Widget child;

  /// The keyboard's height now: the window's own inset, so a scaffold that already moved its body
  /// up (and removed the inset for it) still reports it.
  static double keyboardHeight(BuildContext context) {
    final view = View.maybeOf(context);
    final fromView = view == null ? 0.0 : view.viewInsets.bottom / view.devicePixelRatio;
    return math.max(fromView, MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0);
  }

  @override
  Widget build(BuildContext context) {
    final height = keyboardHeight(context);
    if (height <= 0) return child;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        child,
        Positioned(
          left: 0,
          right: 0,
          bottom: -height,
          height: height,
          child: IgnorePointer(child: ExcludeSemantics(child: ColoredBox(color: color))),
        ),
      ],
    );
  }
}
