import 'package:material_ui/material_ui.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import '../player/dovo_player_actions.dart';

/// Queue panel; fills the size its parent allows (the player positions and bounds it).
class DovoQueueSheet extends ConsumerWidget {
  final VoidCallback onClose;

  const DovoQueueSheet({super.key, required this.onClose});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(queueControllerProvider);
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    final count = queue.items.length;

    return DovoSurface(
      shadow: DovoShadow.subtle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Queue', maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.headline),
                      Text(
                        count == 1 ? '1 video' : '$count videos',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DovoTextStyles.caption,
                      ),
                    ],
                  ),
                ),
                DovoIconButton(
                  icon: DovoIcons.shuffle,
                  size: 36,
                  iconSize: 18,
                  selected: queue.isShuffled,
                  tooltip: queue.isShuffled ? 'Shuffle on' : 'Shuffle off',
                  onPressed: () => queueCtrl.setShuffle(!queue.isShuffled),
                ),
                DovoIconButton(
                  icon: queue.repeatMode == RepeatMode.one ? DovoIcons.repeatOne : DovoIcons.repeat,
                  size: 36,
                  iconSize: 18,
                  selected: queue.repeatMode != RepeatMode.off,
                  tooltip: switch (queue.repeatMode) {
                    RepeatMode.off => 'Repeat off',
                    RepeatMode.all => 'Repeat all',
                    RepeatMode.one => 'Repeat one',
                  },
                  onPressed: queueCtrl.cycleRepeatMode,
                ),
                DovoIconButton(
                  icon: DovoIcons.close,
                  size: 36,
                  iconSize: 18,
                  tooltip: 'Close',
                  semanticLabel: 'Close queue',
                  onPressed: onClose,
                ),
              ],
            ),
          ),
          Container(height: DovoBorders.width, color: DovoColors.hairline),
          Expanded(
            child: queue.items.isEmpty
                ? DovoEmptyState(
                    icon: DovoIcons.playlist,
                    title: 'Queue is empty',
                    message: 'Add videos to watch them one after another.',
                    actions: [
                      DovoButton.primary(
                        label: 'Add videos',
                        icon: DovoIcons.add,
                        onPressed: () => openVideoFiles(context, ref, append: true),
                      ),
                    ],
                  )
                : ReorderableListView.builder(
                    padding: const EdgeInsets.all(6),
                    buildDefaultDragHandles: false,
                    itemCount: count,
                    proxyDecorator: (child, index, animation) => Material(
                      type: MaterialType.transparency,
                      child: DovoSurface(
                        color: DovoColors.surfaceElevatedHigher,
                        borderRadius: DovoRadius.controlAll,
                        shadow: DovoShadow.soft,
                        child: child,
                      ),
                    ),
                    onReorderItem: queueCtrl.move,
                    itemBuilder: (context, index) {
                      final item = queue.items[index];
                      final isCurrent = index == queue.currentIndex;
                      return _QueueRow(
                        key: ValueKey('${item.id}#$index'),
                        index: index,
                        item: item,
                        isCurrent: isCurrent,
                        onTap: () => queueCtrl.jumpTo(index),
                        onRemove: () => queueCtrl.remove(index),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({
    super.key,
    required this.index,
    required this.item,
    required this.isCurrent,
    required this.onTap,
    required this.onRemove,
  });

  final int index;
  final MediaRef item;
  final bool isCurrent;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final duration = item.duration > Duration.zero ? formatPlaybackDuration(item.duration) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: DovoListTile(
        dense: true,
        selected: isCurrent,
        title: item.title,
        titleMaxLines: 2,
        subtitle: isCurrent ? (duration == null ? 'Now playing' : 'Now playing · $duration') : duration,
        padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
        leading: isCurrent
            ? const DovoIconTile(DovoIcons.play, size: 28)
            : SizedBox(
                width: 28,
                child: Text(
                  '${index + 1}',
                  maxLines: 1,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.fade,
                  softWrap: false,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: DovoColors.textMuted,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            DovoIconButton(
              icon: DovoIcons.close,
              size: 32,
              iconSize: 16,
              color: DovoColors.textMuted,
              tooltip: 'Remove',
              semanticLabel: 'Remove ${item.title} from queue',
              onPressed: onRemove,
            ),
            ReorderableDragStartListener(
              index: index,
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                child: DovoIcon(DovoIcons.dragHandle, size: 20, color: DovoColors.textMuted),
              ),
            ),
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}
