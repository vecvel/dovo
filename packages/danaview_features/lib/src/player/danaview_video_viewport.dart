import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import '../controllers/providers.dart';
import 'danaview_player_actions.dart';
import 'player_view_transform.dart';

class DanaviewVideoViewport extends ConsumerWidget {
  const DanaviewVideoViewport({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(playerControllerProvider);
    final videoCtrl = ref.watch(playbackEngineProvider).videoController;

    if (!playerHasMedia(state)) {
      return ColoredBox(
        color: DanaviewColors.background,
        child: SafeArea(
          child: DanaviewEmptyState(
            icon: Icons.movie_creation_outlined,
            title: 'No Media Loaded',
            message: context.isTouchPlatform
                ? 'Open a video from your device to start watching.'
                : 'Drop videos or folders here, or press O to open files.',
            actions: [
              DanaviewButton.primary(
                label: 'Open file',
                icon: Icons.video_file_rounded,
                onPressed: () => openVideoFiles(context, ref),
              ),
            ],
          ),
        ),
      );
    }

    final view = ref.watch(playerViewProvider);
    Widget video = videoCtrl is mkv.VideoController
        ? mkv.Video(
            controller: videoCtrl,
            controls: mkv.NoVideoControls,
            fit: _boxFit(state.transform.aspectOverride),
          )
        : const SizedBox.shrink();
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
      child: ClipRect(child: Center(child: video)),
    );
  }

  BoxFit _boxFit(String? aspect) {
    if (aspect == 'fill') return BoxFit.fill;
    if (aspect == 'cover') return BoxFit.cover;
    return BoxFit.contain;
  }
}
