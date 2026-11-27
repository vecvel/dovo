import 'package:material_ui/material_ui.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../controllers/providers.dart';
import '../player/dovo_player_actions.dart';

/// The player's Queue, the body of a bottom sheet opened with `isScrollControlled: false` and no
/// padding (the player's `PlayerSheet.queue`): its own [DovoSheetHeader] (count, shuffle, repeat,
/// close) over the reorderable list, which is the sheet's only scroll view. The sheet sizes to the
/// list up to its height limit; reordering and removing work while it is open, and changes to the
/// queue show at once.
class DovoQueueSheet extends ConsumerWidget {
  const DovoQueueSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(queueControllerProvider);
    final queueCtrl = ref.read(queueControllerProvider.notifier);
    final count = queue.items.length;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoSheetHeader(
          title: 'Queue',
          subtitle: count == 1 ? '1 video' : '$count videos',
          closeSemanticLabel: 'Close queue',
          actions: [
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
            const SizedBox(width: 4),
          ],
        ),
        Flexible(
          // 12 pt under the header line, measured to what the first row draws.
          child: DovoSheetTopGap(child: queue.items.isEmpty
              ? SingleChildScrollView(
                  // The home indicator's space scrolls with the content (no fixed band under it).
                  padding: EdgeInsets.only(bottom: dovoSheetBottomInset(context)),
                  child: DovoEmptyState(
                    icon: DovoIcons.videoPlaylist,
                    title: 'Queue is empty',
                    message: 'Add videos to watch them one after another.',
                    actions: [
                      DovoButton.primary(
                        label: 'Add videos',
                        icon: DovoIcons.add,
                        onPressed: () => openVideoFiles(context, ref, append: true),
                      ),
                    ],
                  ),
                )
              : ReorderableListView.builder(
                  key: const ValueKey('player-queue-list'),
                  // As tall as the rows, up to the sheet's limit; it scrolls beyond that.
                  shrinkWrap: true,
                  padding: EdgeInsets.fromLTRB(8, 0, 8, DovoSpacing.page + dovoSheetBottomInset(context)),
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
                )),
        ),
      ],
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
