// OWNER: UX-24
//
// The adjustment panel of an editor: section tabs pinned above a scrolling list of rows (usually
// DovoSliderRows) and whatever footer the editor adds. The tabs may carry a trailing control (the
// before/after DovoCompareButton). In a very short pane (a 240 px dock at large text, a phone in
// landscape) the tab row takes at most half of the height and scrolls itself.
//
// DovoPanelScrollEnd is the last sliver of a panel's scroll view: in a bottom dock the panel runs to
// the screen edge, so it adds the room the home indicator needs inside the scrolling content; the
// last row clears it exactly once and the space scrolls away with the rows.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../components/dovo_menu.dart';
import '../components/dovo_tabs.dart';
import '../theme/dovo_tokens.dart';

/// Section tabs over a scrolling list of adjustment rows.
class DovoAdjustmentPanel<T> extends StatelessWidget {
  /// Creates the panel showing [section] of [sections]; [children] are the open section's rows.
  const DovoAdjustmentPanel({
    super.key,
    required this.sections,
    required this.section,
    required this.onSection,
    required this.sectionsLabel,
    required this.children,
    this.trailing,
  });

  /// The tab row (44 pt tabs, their line and the 4 pt under it).
  static const double topRowHeight = 49;

  /// The sections.
  final List<DovoOption<T>> sections;

  /// The open section.
  final T section;

  /// Opens a section.
  final ValueChanged<T> onSection;

  /// Semantics label of the tabs.
  final String sectionsLabel;

  /// A control at the end of the tab row, or null.
  final Widget? trailing;

  /// The rows, notices and footer of the open section.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final topMax = constraints.hasBoundedHeight ? (constraints.maxHeight * 0.5).clamp(topRowHeight, double.infinity) : double.infinity;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: topMax),
            child: SingleChildScrollView(
              child: Padding(
                // No top padding: the panel's 12 pt under the header line is measured to the tab labels.
                padding: const EdgeInsets.fromLTRB(DovoSpacing.lg, 0, DovoSpacing.lg, DovoSpacing.xs),
                child: DovoTabs<T>(
                  semanticLabel: sectionsLabel,
                  value: section,
                  onChanged: onSection,
                  options: sections,
                  trailing: trailing,
                ),
              ),
            ),
          ),
          Expanded(
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.lg),
                  sliver: SliverToBoxAdapter(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
                  ),
                ),
                const DovoPanelScrollEnd(),
              ],
            ),
          ),
        ],
      );
    });
  }
}

/// The last sliver of a panel's scroll view: the home indicator's space beyond the panel's own
/// [trailing] bottom padding (the gap under the last row is the larger of the two, never both).
class DovoPanelScrollEnd extends StatelessWidget {
  /// Creates the sliver; [trailing] is the bottom padding the panel already ends with.
  const DovoPanelScrollEnd({super.key, this.trailing = DovoSpacing.lg});

  /// The panel's own bottom padding.
  final double trailing;

  /// The extra height under a panel whose content ends with [trailing] in [context].
  static double extraOf(BuildContext context, {double trailing = DovoSpacing.lg}) =>
      math.max(0.0, MediaQuery.paddingOf(context).bottom - trailing);

  @override
  Widget build(BuildContext context) {
    final extra = extraOf(context, trailing: trailing);
    return SliverToBoxAdapter(child: SizedBox(height: extra));
  }
}
