import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import 'dovo_player_actions.dart';
import 'player_controls_inset.dart';
import 'player_native_state.dart';
import 'player_picture.dart';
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
                icon: DovoIcons.file,
                onPressed: () => openVideoFiles(context, ref),
              ),
            ],
          ),
        ),
      );
    }

    final view = ref.watch(playerViewProvider);
    final transform = state.transform;
    // Settings > Video's aspect ratio and zoom are drawn here, the same for both engines: a ratio
    // boxes the picture (stretched to fill the box), the zoom scales it with the pinch zoom.
    final ratio = parseAspectRatio(transform.aspectOverride);
    final drawsColors = ref.watch(playerViewportDrawsColorsProvider);
    final engineDrawsSubtitles = ref.watch(playerEngineDrawsSubtitlesProvider);
    final fit = ratio != null ? BoxFit.fill : _boxFit(transform.aspectOverride);
    Widget video = switch (videoCtrl) {
      // AVPlayer (iOS): iOS composes the player's own layer; the aspect override is its gravity.
      // The native engine's subtitles move above the controls while they show (only the surface
      // rebuilds for that).
      final AvVideoHandle handle => Builder(
          builder: (context) => AvPlayerSurface(
            key: const ValueKey('player-av-surface'),
            playerId: handle.playerId,
            gravity: avGravityFor(transform),
            controlsInset: PlayerControlsInset.of(context),
            controlsInsetAnimation: DovoMotion.slow,
          ),
        ),
      final Object controller => ref.watch(playerMpvVideoRendererProvider)?.call(
            context,
            controller,
            fit: fit,
            drawsColors: drawsColors,
            engineDrawsSubtitles: engineDrawsSubtitles,
            state: state,
          ) ??
          const SizedBox.shrink(),
      _ => const SizedBox.shrink(),
    };
    // The wrappers are always there so a ratio, turning or zooming never remounts the video surface.
    video = PlayerRatioBox(key: const ValueKey('player-aspect-box'), ratio: ratio, child: video);
    final scale = view.scale * transform.zoom.clamp(0.25, 8.0);
    // View-only: the frame is turned and zoomed on screen, the file and the engine stay as they are.
    video = Transform(
      key: const ValueKey('player-view-zoom'),
      alignment: Alignment.center,
      transform: Matrix4.identity()
        ..translateByDouble(view.offset.dx, view.offset.dy, 0, 1)
        ..scaleByDouble(scale, scale, 1, 1),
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

/// Renders a non-AVPlayer fallback video controller (injected from app wiring on platforms that
/// bundle libmpv; left null on iOS).
typedef MpvVideoRenderer = Widget Function(
  BuildContext context,
  Object controller, {
  required BoxFit fit,
  required bool drawsColors,
  required bool engineDrawsSubtitles,
  required PlayerState state,
});

/// Optional builder for the libmpv video widget; non-iOS app wiring overrides this with
/// `dovo_player_mpv`.
final playerMpvVideoRendererProvider = Provider<MpvVideoRenderer?>((ref) => null);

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
