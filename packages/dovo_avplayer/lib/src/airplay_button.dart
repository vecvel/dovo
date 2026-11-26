// OWNER: HYB-01
//
// The AirPlay route button: a 44 × 44 `UiKitView` of type `dovo/airplay_button` hosting an
// AVRoutePickerView (video devices first). iOS draws the icon and opens its own route picker; the
// icon is [AirPlayButton.tint] while idle and the theme red while a route is active. Other
// platforms have no AirPlay and show nothing.

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'view_types.dart';

/// The system AirPlay button (a 44 × 44 target).
class AirPlayButton extends StatelessWidget {
  /// An AirPlay button drawn in [tint].
  const AirPlayButton({
    super.key,
    this.tint = const Color(0xFFFFFFFF),
    this.semanticLabel = 'AirPlay',
    this.platform,
  });

  /// The icon colour while no AirPlay route is active.
  final Color tint;

  /// The accessibility label.
  final String semanticLabel;

  /// The platform to build for (tests); default [defaultTargetPlatform].
  final TargetPlatform? platform;

  /// The side of the button in logical pixels (the minimum touch target).
  static const double size = 44;

  static final Set<Factory<OneSequenceGestureRecognizer>> _gestures = {
    // The route picker handles its own taps.
    const Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
  };

  @override
  Widget build(BuildContext context) {
    final platform = this.platform ?? defaultTargetPlatform;
    if (platform != TargetPlatform.iOS) return const SizedBox(width: size, height: size);
    return Semantics(
      button: true,
      label: semanticLabel,
      child: SizedBox(
        width: size,
        height: size,
        child: UiKitView(
          // A new tint creates a new picker (the creation params apply once).
          key: ValueKey<int>(tint.toARGB32()),
          viewType: airPlayButtonViewType,
          creationParams: <String, Object>{'tint': tint.toARGB32()},
          creationParamsCodec: const StandardMessageCodec(),
          gestureRecognizers: _gestures,
        ),
      ),
    );
  }
}
