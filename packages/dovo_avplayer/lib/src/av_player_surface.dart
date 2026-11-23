// OWNER: HYB-01
//
// The video of one native player: a `UiKitView` of type `dovo/avplayer_surface` whose layer is the
// player's AVPlayerLayer (also Picture in Picture's source). The video is composed by iOS itself,
// with no copy through Flutter, which keeps decoding and drawing on the hardware path. Other
// platforms never route to AVPlayer, so they show black.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'pigeon/avplayer_api.g.dart';
import 'view_types.dart';

/// The video of the native player [playerId], scaled by [gravity] (`aspect`, `fill` or `cover`).
///
/// The surface takes no touches: the player's controls lie above it. Removing it keeps the player
/// alive (Picture in Picture goes on playing). A new [playerId] creates a new native view; a new
/// [gravity] is applied to the existing one.
class AvPlayerSurface extends StatefulWidget {
  /// The surface of [playerId] (from `AvPlayerHostApi.create`).
  const AvPlayerSurface({
    super.key,
    required this.playerId,
    this.gravity = 'aspect',
    this.api,
    this.platform,
  });

  /// The native player shown.
  final int playerId;

  /// `aspect` (fit), `fill` (stretch) or `cover` (crop); anything else is `aspect`.
  final String gravity;

  /// The host API gravity changes go through (tests inject one; default the real one).
  final AvPlayerHostApi? api;

  /// The platform to build for (tests); default [defaultTargetPlatform].
  final TargetPlatform? platform;

  @override
  State<AvPlayerSurface> createState() => _AvPlayerSurfaceState();
}

/// A known gravity, else `aspect`.
String _gravity(String value) => avPlayerGravities.contains(value) ? value : 'aspect';

class _AvPlayerSurfaceState extends State<AvPlayerSurface> {
  AvPlayerHostApi? _api;

  AvPlayerHostApi get _host => widget.api ?? (_api ??= AvPlayerHostApi());

  @override
  void didUpdateWidget(AvPlayerSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final gravity = _gravity(widget.gravity);
    if (oldWidget.playerId == widget.playerId && _gravity(oldWidget.gravity) != gravity) {
      // The creation params only apply once: later changes go to the live layer.
      unawaited(_host.setGravity(widget.playerId, gravity).catchError((Object _) {}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final platform = widget.platform ?? defaultTargetPlatform;
    if (platform != TargetPlatform.iOS) {
      return const ColoredBox(color: Color(0xFF000000), child: SizedBox.expand());
    }
    return ColoredBox(
      color: const Color(0xFF000000),
      child: UiKitView(
        // One native view per player: a new id must not reuse the old layer.
        key: ValueKey<int>(widget.playerId),
        viewType: avPlayerSurfaceViewType,
        creationParams: <String, Object>{
          'playerId': widget.playerId,
          'gravity': _gravity(widget.gravity),
        },
        creationParamsCodec: const StandardMessageCodec(),
        // Pointers go on to the controls and gestures around the video.
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      ),
    );
  }
}
