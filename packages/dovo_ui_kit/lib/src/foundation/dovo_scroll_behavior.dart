import 'package:material_ui/material_ui.dart';

/// The app's one scroll feel (owner 2026-11-23): lists stop at their ends with no rubber-band
/// bounce and no glow or stretch, so sheets and pages never jump or flicker at the top or bottom.
/// Set once on the app (`MaterialApp.scrollBehavior`); every scroll view and sheet inherits it.
class DovoScrollBehavior extends MaterialScrollBehavior {
  const DovoScrollBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) => const ClampingScrollPhysics();

  @override
  Widget buildOverscrollIndicator(BuildContext context, Widget child, ScrollableDetails details) => child;
}
