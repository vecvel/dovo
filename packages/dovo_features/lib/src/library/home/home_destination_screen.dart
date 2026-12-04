// The full screens of the Files & Media Home (DESIGN_SYSTEM §10.4): Projects, Video playlists and
// Folders, pushed on the navigator by a section's "See all". Each is the library's pushed-screen
// chrome (the opaque top bar with Back, the title and the screen's actions) around the body the
// Home shell builds, with the selection bar slot under it, so the bodies keep every behaviour they
// had as tabs (menus, keyboard, semantics, keys).

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:dovo_platform/dovo_platform.dart';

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

/// Exposes a [ValueNotifier] inside [HomeDestinationScreen] so the active body can override the
/// single overlaid bottom selection bar without stacking a second bar.
class HomeDestinationBottomBarScope extends InheritedWidget {
  const HomeDestinationBottomBarScope({super.key, required this.notifier, required super.child});

  /// Current bottom-bar override published by the body; null falls back to `selectionBar`.
  final ValueNotifier<WidgetBuilder?> notifier;

  /// Returns the enclosing [HomeDestinationScreen] bottom-bar notifier, or null when mounted
  /// standalone.
  static ValueNotifier<WidgetBuilder?>? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<HomeDestinationBottomBarScope>()?.notifier;

  @override
  bool updateShouldNotify(HomeDestinationBottomBarScope oldWidget) => oldWidget.notifier != notifier;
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

  /// The multi-select bar overlaid at the bottom of the screen (HOM-12), or null.
  final WidgetBuilder? selectionBar;

  @override
  State<HomeDestinationScreen> createState() => _HomeDestinationScreenState();
}

class _HomeDestinationScreenState extends State<HomeDestinationScreen> {
  final ValueNotifier<HomeDestinationTopBarData?> _topBarOverride = ValueNotifier<HomeDestinationTopBarData?>(null);
  final ValueNotifier<WidgetBuilder?> _bottomBarOverride = ValueNotifier<WidgetBuilder?>(null);
  double _bottomBarHeight = 0;

  @override
  void dispose() {
    _topBarOverride.dispose();
    _bottomBarOverride.dispose();
    super.dispose();
  }

  void _onBottomBarSize(Size size) {
    if ((size.height - _bottomBarHeight).abs() < 0.5) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _bottomBarHeight = size.height);
    });
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final bodyBottom = math.max(_bottomBarHeight, media.padding.bottom);
    return Scaffold(
      backgroundColor: DovoColors.background,
      // Keep Scaffold.bottomNavigationBar null so Flutter does not strip MediaQuery.padding.bottom
      // from the body (which would crush bottom selection bars into the home indicator). Instead
      // overlay the single bottom bar in a Stack and inject its measured height into the body's
      // bottom padding, matching DovoHomeScreen.
      body: Stack(
        children: [
          Positioned.fill(
            child: MediaQuery(
              data: media.copyWith(padding: media.padding.copyWith(bottom: bodyBottom)),
              child: DovoLibraryFrame(
                // Whole logical pixels tall, so the body starts on a pixel row and its rows
                // rasterise exactly as they do on the Home (no half-pixel antialiasing shift).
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
                body: HomeDestinationTopBarScope(
                  notifier: _topBarOverride,
                  child: HomeDestinationBottomBarScope(
                    notifier: _bottomBarOverride,
                    child: widget.body,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: _DestinationBarSizeReporter(
              onSize: _onBottomBarSize,
              child: ValueListenableBuilder<WidgetBuilder?>(
                valueListenable: _bottomBarOverride,
                builder: (context, custom, _) {
                  final active = custom ?? widget.selectionBar;
                  if (active == null) return const SizedBox.shrink();
                  return KeyedSubtree(
                    key: const ValueKey('home-screen-selection-bar'),
                    child: Builder(builder: active),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DestinationBarSizeReporter extends SingleChildRenderObjectWidget {
  const _DestinationBarSizeReporter({required this.onSize, super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderDestinationBarSizeReporter(onSize);

  @override
  void updateRenderObject(BuildContext context, _RenderDestinationBarSizeReporter renderObject) =>
      renderObject.onSize = onSize;
}

class _RenderDestinationBarSizeReporter extends RenderProxyBox {
  _RenderDestinationBarSizeReporter(this.onSize);

  ValueChanged<Size> onSize;
  Size? _last;

  @override
  void performLayout() {
    super.performLayout();
    if (_last != size) {
      _last = size;
      onSize(size);
    }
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
