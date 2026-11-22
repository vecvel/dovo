import 'package:flutter/widgets.dart';

import 'danaview_icons.dart';

/// The font family a [DanaviewIconData] carries. No font of this name exists: [DanaviewIcon]
/// recognises the family and paints the icon's [DanaviewIconDrawing] instead of a glyph.
const String danaviewIconFontFamily = 'DanaviewIcons';

/// How a [DanaviewIconPath] is painted.
enum DanaviewIconPathKind {
  /// Stroked with round caps and joins, [DanaviewIconPath.strokeWidth] wide.
  stroke,

  /// Filled, even-odd, so inner subpaths are holes.
  fill,

  /// Erases what was painted before it, stroked [DanaviewIconPath.width] wide with round caps:
  /// the gap around a slash or a badge, cut through to whatever is behind the icon.
  erase,
}

/// One path of a [DanaviewIconDrawing]: SVG path data on the 24-unit grid, and how to paint it.
@immutable
class DanaviewIconPath {
  const DanaviewIconPath.stroke(this.data)
      : kind = DanaviewIconPathKind.stroke,
        width = strokeWidth;

  const DanaviewIconPath.fill(this.data)
      : kind = DanaviewIconPathKind.fill,
        width = 0;

  const DanaviewIconPath.erase(this.data, {this.width = eraseWidth}) : kind = DanaviewIconPathKind.erase;

  /// The outline stroke of every Danaview icon, on the 24-unit grid.
  static const double strokeWidth = 1.8;

  /// The default width of an erase: a stroke plus a 1.2-unit gap on each side.
  static const double eraseWidth = 4.2;

  /// SVG path data (the `d` attribute).
  final String data;
  final DanaviewIconPathKind kind;

  /// The stroke width of a stroke or an erase on the 24-unit grid; 0 for a fill.
  final double width;
}

/// The paths of one Danaview icon, painted in order on a 24 × 24 grid.
@immutable
class DanaviewIconDrawing {
  const DanaviewIconDrawing(this.name, this.paths);

  /// The icon's name, as in [DanaviewIcons] (and its exported `<name>.svg`).
  final String name;
  final List<DanaviewIconPath> paths;

  /// The data of the stroked paths.
  List<String> get strokes => [for (final p in paths) if (p.kind == DanaviewIconPathKind.stroke) p.data];

  /// The data of the filled paths.
  List<String> get fills => [for (final p in paths) if (p.kind == DanaviewIconPathKind.fill) p.data];
}

/// A Danaview icon: one of the [DanaviewIcons] constants.
///
/// It is an [IconData] (its private-use code point in the [danaviewIconFontFamily] family), so
/// every API that takes an [IconData] (DanaviewIconButton, DanaviewListTile, menus, chips and
/// toasts) takes a Danaview icon unchanged. [DanaviewIcon] draws it from [drawing], the path data
/// on the 24-unit grid; a plain [Icon] can't, as there is no font behind the code point.
extension type const DanaviewIconData(IconData _icon) implements IconData {
  /// The paths this icon draws. Throws for an [IconData] that isn't a [DanaviewIcons] constant.
  DanaviewIconDrawing get drawing => drawingOf(this)!;

  /// The icon's name, as in [DanaviewIcons].
  String get name => drawing.name;

  /// The data of the icon's stroked paths.
  List<String> get strokes => drawing.strokes;

  /// The data of the icon's filled paths.
  List<String> get fills => drawing.fills;

  /// The drawing of [icon] when it is a [DanaviewIcons] constant, else null.
  static DanaviewIconDrawing? drawingOf(IconData? icon) {
    if (icon == null || icon.fontFamily != danaviewIconFontFamily) return null;
    return DanaviewIcons.drawings[icon.codePoint];
  }
}
