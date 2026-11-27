// The Home's chrome (DESIGN_SYSTEM §10.1, §10.5): the top bar (logo tile, the "Dovo" large
// title and the round toolbar buttons), the search row (the search field and its square icon
// buttons, equal heights: Sort and filter, and Close while a search is open) and, on compact
// widths, the phone tab bar (Library · Editor · AI Studio · More). Kit tokens only; every icon-only control has a tooltip and a semantics label,
// and every target is at least 44 pt.

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

/// Whether the Home at [width] is a phone layout: the top bar keeps only Import, and the editor
/// and settings move to the bottom tab bar (§10.5).
bool homeIsCompact(double width) => DovoBreakpoints.isCompactWidth(width);

/// The labels and keys of the Home chrome (tests and the app read them).
abstract final class HomeChromeLabels {
  /// The Import (+) button's tooltip and semantics label.
  static const String import = 'Import';

  /// The Import menu item that opens the import sheet (Files Home only).
  static const String importToLibrary = 'Import to Dovo…';

  /// The Sort and filter button's tooltip.
  static const String filter = 'Sort and filter';

  /// The open search's close button: its tooltip and semantics label.
  static const String closeSearch = 'Close search';

  /// The video editor button's tooltip.
  static const String editor = 'Video editor';

  /// The video editor button's semantics label.
  static const String editorSemantics = 'Open video editor';

  /// The phone tab bar's editor item (its label and spoken name).
  static const String editTab = 'Editor';

  /// The settings button's tooltip.
  static const String settings = 'Settings';
}

/// The top bar's row height: the toolbar buttons (a 44 pt target on touch, the 34 pt circle with
/// a pointer), or the large title's line when the text scale makes it taller.
double homeTopBarRowHeight(BuildContext context) => math.max(
      context.isTouchPlatform ? DovoSpacing.minTapTarget : DovoIconButton.toolbarSize,
      MediaQuery.textScalerOf(context).scale(DovoTextStyles.largeTitle.fontSize!) * DovoTextStyles.largeTitle.height!,
    );

/// The Home's top bar row: the logo tile, "Dovo" and the trailing [actions].
///
/// The logo and the large title keep their size while the page scrolls (§10.1; owner 2026-11-22:
/// no shrinking header). The title is one "Dovo" header for screen readers.
class HomeTopBar extends StatelessWidget {
  /// A bar with [actions] (toolbar circles) at the end.
  const HomeTopBar({super.key, required this.actions, required this.compact});

  /// The round buttons, in order.
  final List<Widget> actions;

  /// Phone layout: a 28 pt logo tile (32 pt otherwise).
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: homeTopBarRowHeight(context),
      child: Row(
        children: [
          DovoLogo(key: const ValueKey('home-title-logo'), size: compact ? 28 : 32),
          const SizedBox(width: DovoSpacing.sm),
          Expanded(
            child: Semantics(
              key: const ValueKey('home-title'),
              header: true,
              child: Text(
                'Dovo',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DovoTextStyles.largeTitle,
              ),
            ),
          ),
          // Fixed-size buttons: the title ellipsizes first.
          for (final action in actions) ...[
            const SizedBox(width: DovoSpacing.sm),
            action,
          ],
        ],
      ),
    );
  }
}

/// The Import (+) toolbar circle: an accent glyph that opens [entries] (Open file, Open folder,
/// Open link, New video playlist, Add folder and, with the Files Home, Import to Dovo…).
class HomeImportButton extends StatelessWidget {
  /// The button; [entries] are the menu's rows.
  const HomeImportButton({super.key, required this.entries});

  /// The menu.
  final List<DovoMenuEntry> entries;

  @override
  Widget build(BuildContext context) {
    return DovoMenuAnchor(
      entries: entries,
      width: 240,
      alignment: DovoMenuAlignment.end,
      builder: (context, open, isOpen) => DovoIconButton.toolbar(
        key: const ValueKey('home-import'),
        icon: DovoIcons.add,
        accent: true,
        tooltip: HomeChromeLabels.import,
        semanticLabel: HomeChromeLabels.import,
        selected: isOpen,
        onPressed: open,
      ),
    );
  }
}

/// The search field's height at the current text scale (its line plus padding), at least
/// [DovoSpacing.controlHeight]: the filter button matches it.
double homeSearchFieldHeight(BuildContext context) => math.max(
      DovoSpacing.controlHeight,
      MediaQuery.textScalerOf(context).scale(15) * 1.3 + 2 * DovoSpacing.md,
    );

/// The search row under the title: [search] takes all the width its square [actions] leave (all
/// of it without any); every action is a [HomeSearchRowButton], as tall as the field. Search hits
/// open under the field.
class HomeSearchRow extends StatelessWidget {
  /// A row of [search] and [actions].
  const HomeSearchRow({super.key, required this.search, this.actions = const []});

  /// The search field (and its hits).
  final Widget search;

  /// The square buttons after the field, in order (Sort and filter on a library tab; Close on the
  /// Edit hub's open search); none on the Home tab.
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Row(
      // The hits open below the field; the buttons stay level with the field.
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: search),
        for (final action in actions) ...[
          const SizedBox(width: DovoSpacing.sm),
          action,
        ],
      ],
    );
  }
}

/// A square icon button of the search row (§8: radius 12, raised like the field and exactly as
/// tall, [homeSearchFieldHeight] square): Sort and filter, or Close on an open search. [dot] adds a
/// small neutral dot at the glyph's top end while a non-default choice is on (no outline, no
/// accent).
class HomeSearchRowButton extends StatelessWidget {
  /// A button showing [icon]; [tooltip] and [semanticLabel] name it.
  const HomeSearchRowButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.semanticLabel,
    required this.onPressed,
    this.dot = false,
    this.dotKey,
  });

  /// The glyph's size.
  static const double iconSize = 20;

  /// The dot's diameter.
  static const double dotSize = DovoSpacing.sm;

  /// The glyph.
  final IconData icon;

  /// The pointer tooltip.
  final String tooltip;

  /// The spoken label (it says when a choice is on).
  final String semanticLabel;

  /// Called on a tap.
  final VoidCallback onPressed;

  /// Whether the "a choice is on" dot shows.
  final bool dot;

  /// The dot's key (tests).
  final Key? dotKey;

  @override
  Widget build(BuildContext context) {
    final side = homeSearchFieldHeight(context);
    return SizedBox.square(
      dimension: side,
      child: DovoPressable.builder(
        onTap: onPressed,
        tooltip: tooltip,
        semanticLabel: semanticLabel,
        builder: (context, state) => Container(
          alignment: Alignment.center,
          decoration: DovoDepth.raised(),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              DovoIcon(icon, size: iconSize, color: DovoColors.textPrimary),
              if (dot)
                PositionedDirectional(
                  top: -(DovoSpacing.xs + DovoSpacing.xxs),
                  end: -(DovoSpacing.xs + DovoSpacing.xxs),
                  child: SizedBox.square(
                    key: dotKey,
                    dimension: dotSize,
                    child: const DecoratedBox(
                      decoration: BoxDecoration(color: DovoColors.textPrimary, shape: BoxShape.circle),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The open search's close button: ends the search ([onPressed] clears the query, drops the
/// keyboard and closes it).
class HomeSearchCloseButton extends StatelessWidget {
  /// The button.
  const HomeSearchCloseButton({super.key, required this.onPressed});

  /// Ends the search.
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => HomeSearchRowButton(
        icon: DovoIcons.close,
        tooltip: HomeChromeLabels.closeSearch,
        semanticLabel: HomeChromeLabels.closeSearch,
        onPressed: onPressed,
      );
}

/// One item of the phone tab bar.
@immutable
class HomeTabBarItem {
  /// An item labelled [label] with [icon] or the kit's tab [glyph]; [onTap] navigates.
  const HomeTabBarItem({
    required this.label,
    this.icon,
    this.glyph,
    required this.onTap,
    this.selected = false,
    this.tooltip,
    this.semanticLabel,
    this.key,
  });

  /// The visible label.
  final String label;

  /// The 20 pt icon (used when [glyph] is null).
  final IconData? icon;

  /// The kit's 22 pt tab glyph (Library, Edit), drawn in the item's state colour.
  final DovoTabGlyphKind? glyph;

  /// Opens the destination.
  final VoidCallback onTap;

  /// The current destination (Library on the Home).
  final bool selected;

  /// The pointer tooltip (defaults to none).
  final String? tooltip;

  /// The spoken label (defaults to [label]).
  final String? semanticLabel;

  /// The item's key.
  final Key? key;
}

/// The phone tab bar (§8, §10.5): `surface` at 92 % with a 7 % top hairline, 22 pt glyph slots and
/// 11 pt labels; the selected item is `primaryLight`, idle items `tabIdle`.
class HomePhoneTabBar extends StatelessWidget {
  /// A bar of [items].
  const HomePhoneTabBar({super.key, required this.items});

  /// The items, in order.
  final List<HomeTabBarItem> items;

  /// The bar's height above the bottom safe area.
  static const double height = 50;

  @override
  Widget build(BuildContext context) {
    // Toasts sit above the bar, never over it.
    return DovoBottomChrome(child: _bar(context));
  }

  Widget _bar(BuildContext context) {
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: 'Tab bar',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: DovoColors.surface.withValues(alpha: 0.92),
          border: const Border(top: BorderSide(color: DovoColors.hairline, width: DovoBorders.width)),
        ),
        child: SafeArea(
          top: false,
          // Sized to its items (at least [height]); the Scaffold slot's constraints are loose.
          child: IntrinsicHeight(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: height),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final item in items) Expanded(child: _TabBarButton(item: item))],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TabBarButton extends StatelessWidget {
  const _TabBarButton({required this.item});

  final HomeTabBarItem item;

  @override
  Widget build(BuildContext context) {
    final color = item.selected ? DovoColors.primaryLight : DovoColors.tabIdle;
    return DovoPressable.builder(
      key: item.key,
      onTap: item.onTap,
      tooltip: item.tooltip,
      selected: item.selected,
      semanticLabel: item.semanticLabel ?? item.label,
      builder: (context, state) => Container(
        constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
        padding: const EdgeInsets.only(top: 6, bottom: 4),
        foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
        child: ExcludeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (item.glyph case final glyph?)
                DovoTabGlyph(glyph, size: 22, color: color)
              else
                // The 20 pt icons sit in a 22 pt slot, so every item's label shares one baseline.
                SizedBox.square(dimension: 22, child: Center(child: DovoIcon(item.icon, size: 20, color: color))),
              const SizedBox(height: 2),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DovoTextStyles.tabLabel.copyWith(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
