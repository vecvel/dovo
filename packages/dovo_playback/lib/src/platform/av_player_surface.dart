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
/// [gravity] is applied to the existing one. While the controls cover [controlsInset] points of the
/// screen's bottom, the native engine's subtitles sit above them.
class AvPlayerSurface extends StatefulWidget {
  /// The surface of [playerId] (from `AvPlayerHostApi.create`).
  const AvPlayerSurface({
    super.key,
    required this.playerId,
    this.gravity = 'aspect',
    this.controlsInset = 0,
    this.controlsInsetAnimation = Duration.zero,
    this.api,
    this.platform,
  });

  /// The native player shown.
  final int playerId;

  /// `aspect` (fit), `fill` (stretch) or `cover` (crop); anything else is `aspect`.
  final String gravity;

  /// How many points of the screen's bottom the player's controls cover (0 while hidden).
  final double controlsInset;

  /// How long the subtitles take to move when [controlsInset] changes (the controls' fade).
  final Duration controlsInsetAnimation;

  /// The host API gravity and inset changes go through (tests inject one; default the real one).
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

  bool get _onIos => (widget.platform ?? defaultTargetPlatform) == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    // Also a 0: the player may still hold the inset of a player screen that closed under the
    // controls (Picture in Picture kept it playing).
    _sendInset(animate: false);
  }

  @override
  void didUpdateWidget(AvPlayerSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final gravity = _gravity(widget.gravity);
    final samePlayer = oldWidget.playerId == widget.playerId;
    if (samePlayer && _gravity(oldWidget.gravity) != gravity) {
      // The creation params only apply once: later changes go to the live layer.
      unawaited(_host.setGravity(widget.playerId, gravity).catchError((Object _) {}));
    }
    if (!samePlayer || oldWidget.controlsInset != widget.controlsInset) _sendInset(animate: samePlayer);
  }

  /// Tells the native player how much of the screen's bottom the controls cover (the player keeps
  /// it for a view created later).
  void _sendInset({required bool animate}) {
    if (!_onIos) return;
    final ms = animate ? widget.controlsInsetAnimation.inMilliseconds : 0;
    unawaited(_host.setControlsInset(widget.playerId, widget.controlsInset, ms).catchError((Object _) {}));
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
