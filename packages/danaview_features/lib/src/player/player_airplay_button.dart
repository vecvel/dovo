// The AirPlay route button of the player's top bar (iOS): the system's own AVRoutePickerView, as a
// platform view that ios/Runner/AppDelegate.swift registers. The engine (libmpv) draws into a
// Flutter texture rather than an AVPlayer layer, so a chosen AirPlay device receives the sound;
// the picture goes over AirPlay with Screen Mirroring.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:danaview_ui_kit/danaview_ui_kit.dart';

const String playerAirPlayViewType = 'danaview/airplay_route_picker';

class PlayerAirPlayButton extends StatelessWidget {
  const PlayerAirPlayButton({super.key});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'AirPlay',
      child: Tooltip(
        message: 'AirPlay',
        child: SizedBox.square(
          key: const ValueKey('player-airplay'),
          dimension: DanaviewSpacing.minTapTarget,
          child: defaultTargetPlatform == TargetPlatform.iOS
              ? const UiKitView(
                  viewType: playerAirPlayViewType,
                  creationParamsCodec: StandardMessageCodec(),
                  creationParams: <String, Object>{'tint': 0xFFFFFFFF, 'activeTint': 0xFFFF5A62},
                )
              : const DanaviewIcon(DanaviewIcons.airplay, size: 20, color: DanaviewColors.textPrimary),
        ),
      ),
    );
  }
}
