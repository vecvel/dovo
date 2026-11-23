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
          child: SafeArea(
            top: false,
            left: false,
            right: false,
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              label: 'Selection',
              child: DovoSurface(
                key: const ValueKey('home-selection-bar'),
                color: DovoColors.surfaceElevated,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(DovoRadius.lg)),
                shadow: DovoShadow.soft,
                padding: const EdgeInsets.symmetric(vertical: DovoSpacing.xs),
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
                                  color: DovoColors.foregroundOn(DovoColors.surfaceElevated),
                                ),
                              ),
                            ),
                          ),
                        ])),
                    if (groups.isNotEmpty)
                      _EdgeFade(
                        child: SingleChildScrollView(
                          key: const ValueKey('selection-actions'),
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(horizontal: _EdgeFade.width),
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
                                      child: DovoButton.tonal(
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

/// Fades a horizontal scroller out over [width] at both sides; its content is padded by the same
/// width, so at rest nothing sits under the fade.
class _EdgeFade extends StatelessWidget {
  const _EdgeFade({required this.child});

  static const double width = DovoSpacing.md;

  final Widget child;

  @override
  Widget build(BuildContext context) => ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) {
          final stop = rect.width <= 0 ? 0.0 : (width / rect.width).clamp(0.0, 0.5);
          return LinearGradient(
            colors: const [Color(0x00000000), Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
            stops: [0, stop, 1 - stop, 1],
          ).createShader(rect);
        },
        child: child,
      );
}
