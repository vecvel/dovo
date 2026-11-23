import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:dovo_engine/dovo_engine.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import 'dovo_player_actions.dart';
import 'player_native_state.dart';
import 'player_view_transform.dart';

class DovoVideoViewport extends ConsumerWidget {
  const DovoVideoViewport({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(playerControllerProvider);
    // The hybrid engine (iOS) switches between AVPlayer and libmpv; its snapshots say which one
    // plays, and this rebuilds the viewport when it changes.
    final native = ref.watch(playerNativeStateProvider);
    final videoCtrl = ref.watch(playbackEngineProvider).videoController;

    if (!playerHasMedia(state)) {
      return ColoredBox(
        color: DovoColors.background,
        child: SafeArea(
          child: DovoEmptyState(
            icon: DovoIcons.video,
            title: 'No Media Loaded',
            message: context.isTouchPlatform
                ? 'Open a video from your device to start watching.'
                : 'Drop videos or folders here, or press O to open files.',
            actions: [
              DovoButton.primary(
                label: 'Open file',
                icon: DovoIcons.video,
                onPressed: () => openVideoFiles(context, ref),
              ),
            ],
          ),
        ),
      );
    }

    final view = ref.watch(playerViewProvider);
    Widget video = switch (videoCtrl) {
      final mkv.VideoController controller => mkv.Video(
          controller: controller,
          controls: mkv.NoVideoControls,
          fit: _boxFit(state.transform.aspectOverride),
        ),
      // AVPlayer (iOS): iOS composes the player's own layer; the aspect override is its gravity.
      final AvVideoHandle handle => AvPlayerSurface(
          key: const ValueKey('player-av-surface'),
          playerId: handle.playerId,
          gravity: avGravityFor(state.transform),
        ),
      _ => const SizedBox.shrink(),
    };
    // View-only: the frame is turned and zoomed on screen, the file and the engine stay as they are.
    // The wrappers are always there so turning or zooming never remounts the video surface.
    video = Transform(
      key: const ValueKey('player-view-zoom'),
      alignment: Alignment.center,
      transform: Matrix4.identity()
        ..translateByDouble(view.offset.dx, view.offset.dy, 0, 1)
        ..scaleByDouble(view.scale, view.scale, 1, 1),
      child: RotatedBox(key: const ValueKey('player-view-rotation'), quarterTurns: view.quarterTurns, child: video),
    );

    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(child: Center(child: video)),
          if (native.playsElsewhere) PlayerElsewhereState(native: native),
        ],
      ),
    );
  }

  BoxFit _boxFit(String? aspect) {
    if (aspect == 'fill') return BoxFit.fill;
    if (aspect == 'cover') return BoxFit.cover;
    return BoxFit.contain;
  }
}

/// Over the viewport while the picture plays somewhere else: "Playing on {device}" with the
/// AirPlay icon while on AirPlay, "Playing in Picture in Picture" while the PiP window shows it.
class PlayerElsewhereState extends StatelessWidget {
  const PlayerElsewhereState({super.key, required this.native});

  final PlayerNativeState native;

  @override
  Widget build(BuildContext context) {
    final airPlay = native.airPlayActive;
    final route = native.airPlayRouteName?.trim();
    final title = airPlay
        ? (route == null || route.isEmpty ? 'Playing on AirPlay' : 'Playing on $route')
        : 'Playing in Picture in Picture';
    final message = airPlay ? 'Control it here or from the device.' : 'Tap Picture in Picture to bring it back.';
    return IgnorePointer(
      key: const ValueKey('player-elsewhere'),
      child: ColoredBox(
        color: Colors.black,
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
              child: Semantics(
                liveRegion: true,
                label: title,
                excludeSemantics: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DovoIcon(airPlay ? DovoIcons.airplay : DovoIcons.pip, size: 44, color: DovoColors.textSecondary),
                    const SizedBox(height: 12),
                    Text(
                      title,
                      key: const ValueKey('player-elsewhere-title'),
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.headline,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      message,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.body.copyWith(color: DovoColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
