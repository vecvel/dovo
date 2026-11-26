// The end of an inspector panel's scroll view. In compactPortrait the panel sits in the dock at the
// bottom of the screen, and the dock no longer reserves a fixed band for the home indicator: the
// panel's content runs to the screen edge and this sliver adds the room the indicator needs inside
// the scrolling content, so the last row clears it exactly once and the space scrolls away with
// the rows. In the side panes the scaffold removes the safe area, so it adds nothing.

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// The last sliver of a panel's scroll view: the home indicator's space beyond the panel's own
/// [trailing] bottom padding (the gap under the last row is the larger of the two, never both).
class InspectorScrollEnd extends StatelessWidget {
  /// Creates the sliver; [trailing] is the bottom padding the panel already ends with.
  const InspectorScrollEnd({super.key, this.trailing = DovoSpacing.lg});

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
