import 'package:flutter/widgets.dart';

import 'dovo_icons.dart';

/// The font family a [DovoIconData] carries. No font of this name exists: [DovoIcon]
/// recognises the family and paints the icon's [DovoIconDrawing] instead of a glyph.
const String dovoIconFontFamily = 'DovoIcons';

/// How a [DovoIconPath] is painted.
enum DovoIconPathKind {
  /// Stroked with round caps and joins, [DovoIconPath.width] wide ([DovoIconPath.strokeWidth] by default).
  stroke,

  /// Filled, even-odd, so inner subpaths are holes.
  fill,

  /// Erases what was painted before it, stroked [DovoIconPath.width] wide with round caps:
  /// the gap around a slash or a badge, cut through to whatever is behind the icon.
  erase,
}

/// One path of a [DovoIconDrawing]: SVG path data on the 24-unit grid, and how to paint it.
@immutable
class DovoIconPath {
  /// [width] other than [strokeWidth] only for fine detail inside an icon, such as small letters.
  const DovoIconPath.stroke(this.data, {this.width = strokeWidth}) : kind = DovoIconPathKind.stroke;

  const DovoIconPath.fill(this.data)
      : kind = DovoIconPathKind.fill,
        width = 0;

  const DovoIconPath.erase(this.data, {this.width = eraseWidth}) : kind = DovoIconPathKind.erase;

  /// The outline stroke of every Dovo icon, on the 24-unit grid.
  static const double strokeWidth = 1.8;

  /// The default width of an erase: a stroke plus a 1.2-unit gap on each side.
  static const double eraseWidth = 4.2;

  /// SVG path data (the `d` attribute).
  final String data;
  final DovoIconPathKind kind;

  /// The stroke width of a stroke or an erase on the 24-unit grid; 0 for a fill.
  final double width;
}

/// The paths of one Dovo icon, painted in order on a 24 × 24 grid.
@immutable
class DovoIconDrawing {
  const DovoIconDrawing(this.name, this.paths);

  /// The icon's name, as in [DovoIcons] (and its exported `<name>.svg`).
  final String name;
  final List<DovoIconPath> paths;

  /// The data of the stroked paths.
  List<String> get strokes => [for (final p in paths) if (p.kind == DovoIconPathKind.stroke) p.data];

  /// The data of the filled paths.
  List<String> get fills => [for (final p in paths) if (p.kind == DovoIconPathKind.fill) p.data];
}

/// A Dovo icon: one of the [DovoIcons] constants.
///
/// It is an [IconData] (its private-use code point in the [dovoIconFontFamily] family), so
/// every API that takes an [IconData] (DovoIconButton, DovoListTile, menus, chips and
/// toasts) takes a Dovo icon unchanged. [DovoIcon] draws it from [drawing], the path data
/// on the 24-unit grid; a plain [Icon] can't, as there is no font behind the code point.
extension type const DovoIconData(IconData _icon) implements IconData {
  /// The paths this icon draws. Throws for an [IconData] that isn't a [DovoIcons] constant.
  DovoIconDrawing get drawing => drawingOf(this)!;

  /// The icon's name, as in [DovoIcons].
  String get name => drawing.name;

  /// The data of the icon's stroked paths.
  List<String> get strokes => drawing.strokes;

  /// The data of the icon's filled paths.
  List<String> get fills => drawing.fills;

  /// The drawing of [icon] when it is a [DovoIcons] constant, else null.
  static DovoIconDrawing? drawingOf(IconData? icon) {
    if (icon == null || icon.fontFamily != dovoIconFontFamily) return null;
    return DovoIcons.drawings[icon.codePoint];
  }
}
