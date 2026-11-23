// The phone's tab roots (owner request 2026-11-22): the bottom tab bar's Library, Edit and More
// are real tabs. [DovoPhoneTabShell] owns the bar and shows the current tab's page in place
// (the router keeps each tab's state, e.g. a StatefulShellRoute's indexed stack); the pages under
// it are roots with a large title and no back button ([DovoRootTitleBar]). Screens opened from
// a tab are pushed above the shell with their own back button. Tablets and desktops (no tab bar)
// get no bar: their Home keeps the top bar's editor and settings buttons.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../library/home/home_chrome.dart';

/// The phone tab bar's tabs, in bar order.
enum DovoRootTab {
  /// The Home (the library).
  library('Library'),

  /// The video editor's projects (the Edit hub later).
  edit(HomeChromeLabels.editTab),

  /// The More page.
  more('More');

  const DovoRootTab(this.label);

  /// The bar item's label.
  final String label;

  /// The bar item's key.
  ValueKey<String> get key => ValueKey('home-tabbar-${this == edit ? 'editor' : name}');
}

/// Tells the pages under a [DovoPhoneTabShell] that the shell owns the tab bar (the Home then
/// draws none of its own) and when the current tab's item is tapped again.
class DovoTabShellScope extends InheritedWidget {
  const DovoTabShellScope({super.key, required this.reselected, this.routeSecondaryAnimation, required super.child});

  /// Fires with the tab whose item was tapped while it was already shown (the Library page goes
  /// back to its `Home` tab).
  final ValueListenable<({DovoRootTab tab, int count})?> reselected;

  /// The secondary animation of the route that holds the shell: screens pushed from a tab cover
  /// the whole shell, so a tab page's own route never sees them (DovoRefreshOnReturn listens
  /// here too).
  final Animation<double>? routeSecondaryAnimation;

  /// The scope above [context], or null outside a shell.
  static DovoTabShellScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DovoTabShellScope>();

  /// Whether a shell above [context] owns the tab bar.
  static bool hostsTabBar(BuildContext context) => maybeOf(context) != null;

  @override
  bool updateShouldNotify(DovoTabShellScope oldWidget) =>
      reselected != oldWidget.reselected || routeSecondaryAnimation != oldWidget.routeSecondaryAnimation;
}

/// The phone tab shell: [child] (the [current] tab's page) above the tab bar of [tabs]. On wide
/// layouts (no tab bar, [homeIsCompact] false) only [child] shows.
class DovoPhoneTabShell extends StatefulWidget {
  const DovoPhoneTabShell({
    super.key,
    required this.tabs,
    required this.current,
    required this.onSelect,
    required this.child,
  });

  /// The tabs the bar shows, in bar order ([DovoRootTab.library] first).
  final List<DovoRootTab> tabs;

  /// The tab shown.
  final DovoRootTab current;

  /// Shows [DovoRootTab] (also called when the current tab's item is tapped again).
  final ValueChanged<DovoRootTab> onSelect;

  /// The current tab's page.
  final Widget child;

  @override
  State<DovoPhoneTabShell> createState() => _DovoPhoneTabShellState();
}

class _DovoPhoneTabShellState extends State<DovoPhoneTabShell> {
  final ValueNotifier<({DovoRootTab tab, int count})?> _reselected = ValueNotifier(null);
  int _count = 0;

  @override
  void dispose() {
    _reselected.dispose();
    super.dispose();
  }

  void _tap(DovoRootTab tab) {
    if (tab == widget.current) _reselected.value = (tab: tab, count: ++_count);
    widget.onSelect(tab);
  }

  HomeTabBarItem _item(DovoRootTab tab) => HomeTabBarItem(
        key: tab.key,
        label: tab.label,
        glyph: switch (tab) {
          DovoRootTab.library => DovoTabGlyphKind.library,
          DovoRootTab.edit => DovoTabGlyphKind.edit,
          DovoRootTab.more => null,
        },
        icon: tab == DovoRootTab.more ? DovoIcons.more : null,
        tooltip: tab == DovoRootTab.edit ? HomeChromeLabels.editor : null,
        selected: tab == widget.current,
        onTap: () => _tap(tab),
      );

  @override
  Widget build(BuildContext context) {
    final compact = homeIsCompact(MediaQuery.sizeOf(context).width);
    final bar = compact && widget.tabs.length > 1
        ? HomePhoneTabBar(key: const ValueKey('home-phone-tab-bar'), items: [for (final tab in widget.tabs) _item(tab)])
        : null;
    return DovoTabShellScope(
      reselected: _reselected,
      routeSecondaryAnimation: ModalRoute.of(context)?.secondaryAnimation,
      child: Scaffold(
        backgroundColor: DovoColors.background,
        bottomNavigationBar: bar,
        body: widget.child,
      ),
    );
  }
}

/// A tab root's top area, styled like the Home's top bar: the page inset, a [title] in the large
/// title style on the Home's row height, and the trailing [actions]. [onBack] adds a back button
/// before the title (a root shown where there is no tab bar); tab roots on phones have none.
class DovoRootTitleBar extends StatelessWidget {
  const DovoRootTitleBar({super.key, required this.title, this.actions = const [], this.onBack});

  /// The large title (one header for screen readers).
  final String title;

  /// Trailing buttons, in order.
  final List<Widget> actions;

  /// Shows a back button when set.
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = DovoSpacing.pageInsets(constraints.maxWidth);
        final back = onBack;
        return Padding(
          padding: insets.copyWith(top: DovoSpacing.md, bottom: DovoSpacing.xs),
          child: SizedBox(
            height: homeTopBarRowHeight(context),
            child: Row(
              children: [
                if (back != null) ...[
                  DovoIconButton(
                    icon: DovoIcons.back,
                    iconSize: 18,
                    tooltip: 'Back',
                    onPressed: back,
                  ),
                  const SizedBox(width: DovoSpacing.xs),
                ] else ...[
                  // Tab roots carry the Dovo logo tile like the Library header (owner 2026-11-22).
                  DovoLogo(key: const ValueKey('root-title-logo'), size: constraints.maxWidth < 600 ? 28 : 32),
                  const SizedBox(width: DovoSpacing.sm),
                ],
                Expanded(
                  child: Semantics(
                    header: true,
                    // Tab roots read "Dovo" with the logo, like the Library header (owner
                    // 2026-11-22); the page's own [title] names it for screen readers.
                    label: back == null ? title : null,
                    excludeSemantics: back == null,
                    child: Text(back == null ? 'Dovo' : title,
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: DovoTextStyles.largeTitle),
                  ),
                ),
                for (final action in actions) ...[
                  const SizedBox(width: DovoSpacing.sm),
                  action,
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
