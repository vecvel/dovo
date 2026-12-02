// OWNER: HOM-12
//
// The multi-select bar of the Files & Media Home (ARCH v1.2 V2-107, D-92, Q-H2; BUILD_PLAN HOM-12).
// The Home shell (HOM-05) draws it over the bottom of every tab through `HomeTabSlots.selectionBar`;
// the app root (INT-103) fills that slot with `(context) => HomeSelectionBar(onOpenPlayer: …)`.
// It shows nothing until something is selected; then a count, a clear button and one horizontally
// scrolling row of the action groups the registered builders give for the selection
// (selection_actions.dart). Back (Android, the iOS edge swipe is not captured) and Escape leave
// selection mode before they leave the Home.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../home/home_callbacks.dart';
import 'selection_actions.dart';
import 'selection_model.dart';

export 'selection_actions.dart';
export 'selection_gestures.dart';
export 'selection_model.dart';
export 'media_actions.dart'
    show mediaSelectionGroup, mediaSelectionGroupId, playQueueFor, playerDecodesPhoto, skippedPhotosNotice;

/// The text of the bar's count.
String selectionCountLabel(int count) => count == 1 ? '1 selected' : '$count selected';

/// The multi-select bar.
class HomeSelectionBar extends ConsumerWidget {
  /// The bar; [onOpenPlayer] shows the player after "Play all"; [extraGroups] adds groups to the
  /// registered ones (see [selectionActionGroupsProvider]).
  const HomeSelectionBar({super.key, this.onOpenPlayer, this.extraGroups = const []});

  /// Shows the player screen.
  final VoidCallback? onOpenPlayer;

  /// Group builders added after the registered ones.
  final List<SelectionGroupBuilder> extraGroups;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selection = ref.watch(homeSelectionProvider);
    if (selection.isEmpty) return const SizedBox.shrink();
    final actionContext = SelectionActionContext(
      selection: selection,
      callbacks: HomeCallbacksScope.of(context),
      platform: Theme.of(context).platform,
      playerShowsPhotos: ref.watch(playerShowsPhotosProvider),
      onOpenPlayer: onOpenPlayer,
    );
    final groups = selectionGroupsFor(actionContext, [...ref.watch(selectionActionGroupsProvider), ...extraGroups]);
    void clear() => ref.read(homeSelectionProvider.notifier).clear();
    void invoke(SelectionAction action) => action.onInvoke(
          SelectionInvocation(context: context, ref: ref, action: actionContext, clearSelection: clear),
        );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) clear();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): clear},
        child: Focus(
          autofocus: true,
          // Full width (owner 2026-11-23): the card spans the screen with rounded top corners, and
          // the actions scroll from edge to edge, fading out at both sides.
          // Toasts ("Saving… 42 %", "Imported") sit above the bar, never over it.
          child: DovoBottomChrome(
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              label: 'Selection',
              // A solid `surface` bar (owner 2026-11-27: nothing shows through it), square corners
              // and the tab bar's 0.5 pt top hairline, full width; extends behind the home
              // indicator cleanly and behind the keyboard via DovoKeyboardSkirt.
              child: DovoKeyboardSkirt(
                color: DovoColors.surface,
                child: DecoratedBox(
                  key: const ValueKey('home-selection-bar'),
                  decoration: const BoxDecoration(
                    color: DovoColors.surface,
                    border: Border(top: BorderSide(color: DovoColors.hairline, width: DovoBorders.width)),
                  ),
                  child: SafeArea(
                    top: false,
                    left: false,
                    right: false,
                    child: Padding(
                      // 12 pt under the action row so the buttons don't sit on the tab bar's line
                      // (owner 2026-11-23); 4 pt on top, where the 44 pt clear button already breathes.
                      padding: const EdgeInsets.only(top: DovoSpacing.xs, bottom: DovoSpacing.md),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                              padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                              child: Row(children: [
                                DovoIconButton(
                                  key: const ValueKey('selection-clear'),
                                  icon: DovoIcons.close,
                                  semanticLabel: 'Clear selection',
                                  tooltip: 'Clear selection',
                                  onPressed: clear,
                                ),
                                const SizedBox(width: DovoSpacing.xs),
                                Expanded(
                                  child: Semantics(
                                    liveRegion: true,
                                    child: Text(
                                      selectionCountLabel(selection.length),
                                      key: const ValueKey('selection-count'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: DovoTextStyles.label.copyWith(
                                        color: DovoColors.foregroundOn(DovoColors.surface),
                                      ),
                                    ),
                                  ),
                                ),
                              ])),
                          if (groups.isNotEmpty)
                            // Edge to edge, no fading at the sides (owner 2026-11-23).
                            SingleChildScrollView(
                              key: const ValueKey('selection-actions'),
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md),
                              child: Row(children: [
                                for (final (i, group) in groups.indexed) ...[
                                  if (i > 0)
                                    Container(
                                      width: 1,
                                      height: 24,
                                      margin: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs),
                                      color: DovoColors.border,
                                    ),
                                  Semantics(
                                    key: ValueKey('selection-group-${group.id}'),
                                    container: true,
                                    explicitChildNodes: true,
                                    label: group.title,
                                    child: Row(children: [
                                      for (final action in group.actions)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xxs),
                                          // The app's own solid button (owner 2026-11-27), not a see-through tint.
                                          child: DovoButton.secondary(
                                            key: ValueKey('selection-action-${action.id}'),
                                            label: action.label,
                                            icon: action.icon,
                                            semanticLabel: action.semanticLabel,
                                            onPressed: () => invoke(action),
                                          ),
                                        ),
                                    ]),
                                  ),
                                ],
                              ]),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
