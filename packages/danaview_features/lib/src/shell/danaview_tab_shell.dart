// The phone's tab roots (owner request 2026-11-22): the bottom tab bar's Library, Edit and More
// are real tabs. [DanaviewPhoneTabShell] owns the bar and shows the current tab's page in place
// (the router keeps each tab's state, e.g. a StatefulShellRoute's indexed stack); the pages under
// it are roots with a large title and no back button ([DanaviewRootTitleBar]). Screens opened from
// a tab are pushed above the shell with their own back button. Tablets and desktops (no tab bar)
// get no bar: their Home keeps the top bar's editor and settings buttons.

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../library/home/home_chrome.dart';

/// The phone tab bar's tabs, in bar order.
enum DanaviewRootTab {
  /// The Home (the library).
  library('Library'),

  /// The video editor's projects (the Edit hub later).
  edit(HomeChromeLabels.editTab),

  /// The More page.
  more('More');

  const DanaviewRootTab(this.label);

  /// The bar item's label.
  final String label;

  /// The bar item's key.
  ValueKey<String> get key => ValueKey('home-tabbar-${this == edit ? 'editor' : name}');
}

/// Tells the pages under a [DanaviewPhoneTabShell] that the shell owns the tab bar (the Home then
/// draws none of its own) and when the current tab's item is tapped again.
class DanaviewTabShellScope extends InheritedWidget {
  const DanaviewTabShellScope({super.key, required this.reselected, this.routeSecondaryAnimation, required super.child});

  /// Fires with the tab whose item was tapped while it was already shown (the Library page goes
  /// back to its `Home` tab).
  final ValueListenable<({DanaviewRootTab tab, int count})?> reselected;

  /// The secondary animation of the route that holds the shell: screens pushed from a tab cover
  /// the whole shell, so a tab page's own route never sees them (DanaviewRefreshOnReturn listens
  /// here too).
  final Animation<double>? routeSecondaryAnimation;

  /// The scope above [context], or null outside a shell.
  static DanaviewTabShellScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DanaviewTabShellScope>();

  /// Whether a shell above [context] owns the tab bar.
  static bool hostsTabBar(BuildContext context) => maybeOf(context) != null;

  @override
  bool updateShouldNotify(DanaviewTabShellScope oldWidget) =>
      reselected != oldWidget.reselected || routeSecondaryAnimation != oldWidget.routeSecondaryAnimation;
}

/// The phone tab shell: [child] (the [current] tab's page) above the tab bar of [tabs]. On wide
/// layouts (no tab bar, [homeIsCompact] false) only [child] shows.
class DanaviewPhoneTabShell extends StatefulWidget {
  const DanaviewPhoneTabShell({
    super.key,
    required this.tabs,
    required this.current,
    required this.onSelect,
    required this.child,
  });

  /// The tabs the bar shows, in bar order ([DanaviewRootTab.library] first).
  final List<DanaviewRootTab> tabs;

  /// The tab shown.
  final DanaviewRootTab current;

  /// Shows [DanaviewRootTab] (also called when the current tab's item is tapped again).
  final ValueChanged<DanaviewRootTab> onSelect;

  /// The current tab's page.
  final Widget child;

  @override
  State<DanaviewPhoneTabShell> createState() => _DanaviewPhoneTabShellState();
}

class _DanaviewPhoneTabShellState extends State<DanaviewPhoneTabShell> {
  final ValueNotifier<({DanaviewRootTab tab, int count})?> _reselected = ValueNotifier(null);
  int _count = 0;

  @override
  void dispose() {
    _reselected.dispose();
    super.dispose();
  }

  void _tap(DanaviewRootTab tab) {
    if (tab == widget.current) _reselected.value = (tab: tab, count: ++_count);
    widget.onSelect(tab);
  }

  HomeTabBarItem _item(DanaviewRootTab tab) => HomeTabBarItem(
        key: tab.key,
        label: tab.label,
        glyph: switch (tab) {
          DanaviewRootTab.library => DanaviewTabGlyphKind.library,
          DanaviewRootTab.edit => DanaviewTabGlyphKind.edit,
          DanaviewRootTab.more => null,
        },
        icon: tab == DanaviewRootTab.more ? Icons.more_horiz_rounded : null,
        tooltip: tab == DanaviewRootTab.edit ? HomeChromeLabels.editor : null,
        selected: tab == widget.current,
        onTap: () => _tap(tab),
      );

  @override
  Widget build(BuildContext context) {
    final compact = homeIsCompact(MediaQuery.sizeOf(context).width);
    final bar = compact && widget.tabs.length > 1
        ? HomePhoneTabBar(key: const ValueKey('home-phone-tab-bar'), items: [for (final tab in widget.tabs) _item(tab)])
        : null;
    return DanaviewTabShellScope(
      reselected: _reselected,
      routeSecondaryAnimation: ModalRoute.of(context)?.secondaryAnimation,
      child: Scaffold(
        backgroundColor: DanaviewColors.background,
        bottomNavigationBar: bar,
        body: widget.child,
      ),
    );
  }
}

/// A tab root's top area, styled like the Home's top bar: the page inset, a [title] in the large
/// title style on the Home's row height, and the trailing [actions]. [onBack] adds a back button
/// before the title (a root shown where there is no tab bar); tab roots on phones have none.
class DanaviewRootTitleBar extends StatelessWidget {
  const DanaviewRootTitleBar({super.key, required this.title, this.actions = const [], this.onBack});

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
        final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
        final back = onBack;
        return Padding(
          padding: insets.copyWith(top: DanaviewSpacing.md, bottom: DanaviewSpacing.xs),
          child: SizedBox(
            height: homeTopBarRowHeight(context),
            child: Row(
              children: [
                if (back != null) ...[
                  DanaviewIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    iconSize: 18,
                    tooltip: 'Back',
                    onPressed: back,
                  ),
                  const SizedBox(width: DanaviewSpacing.xs),
                ] else ...[
                  // Tab roots carry the Danaview logo tile like the Library header (owner 2026-11-22).
                  DanaviewLogo(key: const ValueKey('root-title-logo'), size: constraints.maxWidth < 600 ? 28 : 32),
                  const SizedBox(width: DanaviewSpacing.sm),
                ],
                Expanded(
                  child: Semantics(
                    header: true,
                    // Tab roots read "Danaview" with the logo, like the Library header (owner
                    // 2026-11-22); the page's own [title] names it for screen readers.
                    label: back == null ? title : null,
                    excludeSemantics: back == null,
                    child: Text(back == null ? 'Danaview' : title,
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.largeTitle),
                  ),
                ),
                for (final action in actions) ...[
                  const SizedBox(width: DanaviewSpacing.sm),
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
