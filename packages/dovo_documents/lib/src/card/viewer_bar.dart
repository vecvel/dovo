// OWNER: HOM-23
//
// The top bar of the in-app document viewers and the file card (ARCH §1.4: kit components only,
// Figtree, dark solid surface with a hairline, targets ≥ 44 px, no overflow at 280 px and text
// scale 1.35): a round back button, the name and a one-line detail that ellipsize, then the
// viewer's actions, then the host's (DocumentHostActions: the app's file menu, FIX-S3Q-1).

import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../text/viewer_parts.dart' show ViewerOptionsButton;
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

/// Actions the host adds to every viewer's top bar below it (after the viewer's own), e.g. the
/// app's single-file menu (Share, Save out, File info) for a Dovo folder file.
class DocumentHostActions extends InheritedWidget {
  /// Adds [actions] to the top bars in [child].
  const DocumentHostActions({super.key, required this.actions, this.onFileActions, required super.child});

  /// The trailing widgets (round icon buttons).
  final List<Widget> actions;

  /// Opens the app's file menu. When set, a viewer with its own options menu offers it there as
  /// "File actions…" and the bar leaves out [actions], so there is one "⋯", not two
  /// (owner 2026-11-23).
  final void Function(BuildContext context)? onFileActions;

  /// The actions above [context]; empty when there are none.
  static List<Widget> of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DocumentHostActions>()?.actions ?? const [];

  /// The file menu callback above [context], or null.
  static void Function(BuildContext context)? fileActionsOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DocumentHostActions>()?.onFileActions;

  /// The host widgets a bar shows next to its own [barActions]: none when the file menu goes into
  /// the bar's options menu instead.
  static List<Widget> forBar(BuildContext context, List<Widget> barActions) =>
      fileActionsOf(context) != null && barActions.any((a) => a is ViewerOptionsButton) ? const [] : of(context);

  @override
  bool updateShouldNotify(DocumentHostActions oldWidget) =>
      !identical(actions, oldWidget.actions) || !identical(onFileActions, oldWidget.onFileActions);
}

/// A document viewer's top bar.
class DocumentTopBar extends StatelessWidget {
  /// A bar titled [title]; [onClose] shows the back button.
  const DocumentTopBar({super.key, required this.title, this.subtitle, this.onClose, this.actions = const []});

  /// The file name.
  final String title;

  /// One line under the name (type, size, encoding, …).
  final String? subtitle;

  /// Closes the viewer; null hides the back button.
  final VoidCallback? onClose;

  /// Trailing actions (round icon buttons or a menu anchor).
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: DovoColors.surface,
        border: Border(bottom: DovoBorders.hairline),
      ),
      child: SafeArea(
        bottom: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.xs, vertical: DovoSpacing.xs),
            child: Row(
              children: [
                if (onClose != null)
                  DovoIconButton(
                    icon: DovoIcons.back,
                    iconSize: 18,
                    size: 44,
                    onPressed: onClose,
                    semanticLabel: 'Back',
                    tooltip: 'Back',
                  )
                else
                  const SizedBox(width: DovoSpacing.sm),
                const SizedBox(width: DovoSpacing.xs),
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.label.copyWith(fontSize: 15)),
                        if (subtitle != null)
                          Text(subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.caption),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: DovoSpacing.xs),
                ...actions,
                ...DocumentHostActions.forBar(context, actions),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
