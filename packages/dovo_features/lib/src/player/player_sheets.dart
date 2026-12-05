import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// The bottom sheets the player opens over the video.
enum PlayerSheet {
  /// The ⋯ Playback sheet.
  more,
  settings,
  queue,

  /// Stats for nerds.
  stats,
}

/// Keeps the player to one bottom sheet at a time and knows which one is up.
///
/// Every player sheet opens through [show], so a second copy is never pushed: showing a sheet
/// closes the open one first, and [toggle] closes the sheet when it is already the one showing.
/// The open sheet is tracked by its route, which is cleared the moment that route pops (close
/// button, drag, barrier, Escape) or is closed here.
class PlayerSheetHost {
  PlayerSheetHost({this.wrapContent});

  /// Wraps every sheet's content, e.g. with the player's sheet shortcuts.
  final Widget Function(BuildContext context, Widget child)? wrapContent;

  PlayerSheet? _open;
  ModalRoute<void>? _route;

  /// The sheet showing (or opening) right now; null when none is.
  PlayerSheet? get open => (_route?.isActive ?? false) ? _open : null;

  /// Whether [sheet] is the one showing.
  bool isOpen(PlayerSheet sheet) => open == sheet;

  /// Closes the open sheet, if any, then opens [sheet] on the root navigator (where every sheet goes).
  void show(
    BuildContext context,
    PlayerSheet sheet, {
    required WidgetBuilder builder,
    String? title,
    bool isScrollControlled = true,
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(16, 4, 16, 16),
    Color? barrierColor,
  }) {
    close();
    final navigator = Navigator.of(context, rootNavigator: true);
    final wrap = wrapContent;
    final route = createDovoSheetRoute<void>(
      context,
      title: title,
      isScrollControlled: isScrollControlled,
      padding: padding,
      barrierColor: barrierColor,
      builder: wrap == null ? builder : (sheetContext) => wrap(sheetContext, builder(sheetContext)),
    );
    _open = sheet;
    _route = route;
    navigator.push<void>(route).whenComplete(() {
      if (identical(_route, route)) _clear();
    });
  }

  /// Closes [sheet] when it is the one showing, otherwise shows it (closing any other first).
  void toggle(
    BuildContext context,
    PlayerSheet sheet, {
    required WidgetBuilder builder,
    String? title,
    bool isScrollControlled = true,
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(16, 4, 16, 16),
    Color? barrierColor,
  }) {
    if (isOpen(sheet)) {
      close();
      return;
    }
    show(
      context,
      sheet,
      builder: builder,
      title: title,
      isScrollControlled: isScrollControlled,
      padding: padding,
      barrierColor: barrierColor,
    );
  }

  /// Closes the open sheet; false when none was showing.
  bool close() {
    final route = _route;
    _clear();
    if (route == null || !route.isActive) return false;
    final navigator = route.navigator;
    if (navigator == null) return false;
    // A menu opened from the sheet may sit on top: it goes first, then the sheet.
    if (!route.isCurrent) navigator.popUntil((top) => identical(top, route));
    navigator.pop();
    return true;
  }

  /// Forgets the open sheet without touching the navigator (the player is going away).
  void dispose() => _clear();

  void _clear() {
    _open = null;
    _route = null;
  }
}
