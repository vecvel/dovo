// The full screens of the Files & Media Home (DESIGN_SYSTEM §10.4): Projects, Video playlists and
// Folders, pushed on the navigator by a section's "See all". Each is the library's pushed-screen
// chrome (the opaque top bar with Back, the title and the screen's actions) around the body the
// Home shell builds, with the selection bar slot under it, so the bodies keep every behaviour they
// had as tabs (menus, keyboard, semantics, keys).

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

import '../library_widgets.dart';
import '../media_picker.dart' show canPickFolders;
import 'home_tabs.dart';

/// The key of the screen of [destination].
ValueKey<String> homeDestinationScreenKey(HomeDestination destination) => ValueKey('home-screen-${destination.name}');

/// The top bar's subtitle of the screen [destination]: what it is for.
String homeDestinationSubtitle(HomeDestination destination) => switch (destination) {
      HomeDestination.continueWatching => 'Your watch history',
      HomeDestination.projects => 'Your video projects',
      HomeDestination.folders => canPickFolders ? 'Your folders and linked folders' : 'Your folders',
    };

/// Top-bar configuration pushed by a child inside [HomeDestinationScreen] (e.g. an open Dovo
/// folder or Recently deleted) so every view gets its own single titlebar instead of nesting a
/// second inline header below "Folders".
@immutable
final class HomeDestinationTopBarData {
  /// Configures the destination top bar.
  const HomeDestinationTopBarData({
    required this.title,
    this.subtitle,
    this.onBack,
    this.backKey,
    this.actions = const [],
  });

  /// Screen title in the top bar.
  final String title;

  /// Optional one-line subtitle under [title].
  final String? subtitle;

  /// Back button action; null falls back to popping the route.
  final VoidCallback? onBack;

  /// Optional key on the Back button (used by Folders sub-views).
  final Key? backKey;

  /// Trailing actions on the top bar.
  final List<Widget> actions;
}

/// Exposes a [ValueNotifier] inside [HomeDestinationScreen] so the active body can drive its
/// single [DovoLibraryTopBar].
class HomeDestinationTopBarScope extends InheritedWidget {
  const HomeDestinationTopBarScope({super.key, required this.notifier, required super.child});

  /// Current override published by the body; null keeps the default destination top bar.
  final ValueNotifier<HomeDestinationTopBarData?> notifier;

  /// Returns the enclosing [HomeDestinationScreen] top-bar notifier, or null when mounted
  /// standalone (e.g. a widget test pumping a tab body directly).
  static ValueNotifier<HomeDestinationTopBarData?>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<HomeDestinationTopBarScope>()?.notifier;

  @override
  bool updateShouldNotify(HomeDestinationTopBarScope oldWidget) => oldWidget.notifier != notifier;
}

/// One full screen of the Home.
class HomeDestinationScreen extends StatefulWidget {
  /// The screen of [destination] around [body]; [actions] sit at the end of the top bar.
  const HomeDestinationScreen({
    super.key,
    required this.destination,
    required this.body,
    this.actions = const [],
    this.selectionBar,
  });

  /// Which screen.
  final HomeDestination destination;

  /// The screen's scrolling body.
  final Widget body;

  /// The top bar's actions (New, Manage).
  final List<Widget> actions;

  /// The multi-select bar under the body (HOM-12), or null.
  final WidgetBuilder? selectionBar;

  @override
  State<HomeDestinationScreen> createState() => _HomeDestinationScreenState();
}

class _HomeDestinationScreenState extends State<HomeDestinationScreen> {
  final ValueNotifier<HomeDestinationTopBarData?> _topBarOverride = ValueNotifier<HomeDestinationTopBarData?>(null);

  @override
  void dispose() {
    _topBarOverride.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bar = widget.selectionBar;
    return Scaffold(
      backgroundColor: DovoColors.background,
      bottomNavigationBar: bar == null
          ? null
          : KeyedSubtree(key: const ValueKey('home-screen-selection-bar'), child: Builder(builder: bar)),
      body: DovoLibraryFrame(
        // Whole logical pixels tall, so the body starts on a pixel row and its rows rasterise
        // exactly as they do on the Home (no half-pixel antialiasing shift).
        topBar: _WholePixelHeight(
          child: ValueListenableBuilder<HomeDestinationTopBarData?>(
            valueListenable: _topBarOverride,
            builder: (context, custom, _) => DovoLibraryTopBar(
              key: ValueKey('home-screen-top-bar-${widget.destination.name}'),
              title: custom?.title ?? widget.destination.label,
              subtitle: custom != null ? custom.subtitle : homeDestinationSubtitle(widget.destination),
              backKey: custom?.backKey,
              onBack: custom?.onBack ?? () => Navigator.of(context).maybePop(),
              actions: custom?.actions ?? widget.actions,
            ),
          ),
        ),
        body: HomeDestinationTopBarScope(notifier: _topBarOverride, child: widget.body),
      ),
    );
  }
}

/// Lays [child] out and rounds its height up to a whole logical pixel (the child sits at the top).
class _WholePixelHeight extends SingleChildRenderObjectWidget {
  const _WholePixelHeight({super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderWholePixelHeight();
}

class _RenderWholePixelHeight extends RenderProxyBox {
  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.loosen().copyWith(minWidth: constraints.minWidth), parentUsesSize: true);
    size = constraints.constrain(Size(child.size.width, child.size.height.ceilToDouble()));
  }

  @override
  double computeMinIntrinsicHeight(double width) => super.computeMinIntrinsicHeight(width).ceilToDouble();

  @override
  double computeMaxIntrinsicHeight(double width) => super.computeMaxIntrinsicHeight(width).ceilToDouble();
}
