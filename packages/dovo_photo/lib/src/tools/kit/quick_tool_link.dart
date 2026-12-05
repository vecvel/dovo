// What a tool's controls reach of the shared screen without the tool passing it along: the live
// layer and the colours.
//
// * A control that a finger moves (a slider, a photo in its slot, the colour picker) brackets the
//   gesture with [QuickToolLink.beginLive] and [QuickToolLink.endLive]. In between, its edits
//   change the settings shown but call no engine: the preview draws them live
//   (quick_tool_live.dart). When the last gesture ends the engine renders once, if anything changed.
// * A colour row opens the kit's picker with an eyedropper that picks from the photo on the preview
//   ([QuickToolLink.pickColour]), the photo's main colours ([QuickToolLink.photoColours], found by
//   Colours in photo's palette routine) and the colours picked last in any tool.
//
// The maths of picking (a point of the preview band to a pixel of the picture) is here too.

import 'dart:math' as math;

import 'package:dovo_render/image.dart' show ImagePixels;
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoSwatchGroup;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The screen, as the controls under it see it.
abstract interface class QuickToolLink {
  /// A finger starts moving something: edits until [endLive] are drawn live, not rendered.
  void beginLive();

  /// That finger lifted: once no gesture is left, the engine renders the settings shown.
  void endLive();

  /// Whether a gesture is moving something now.
  ValueListenable<bool> get live;

  /// Picks a colour from the photo on the preview (null: cancelled or nothing to pick from).
  Future<Color?> pickColour();

  /// The main colours of the photo on screen, found once they are first asked for.
  ValueListenable<List<DovoSwatchGroup>> get photoColours;
}

/// Puts [link] in reach of the tool's controls.
class QuickToolScope extends InheritedWidget {
  /// The scope.
  const QuickToolScope({super.key, required this.link, required super.child});

  /// The screen.
  final QuickToolLink link;

  /// The screen above [context], if any (a control built outside a tool's screen has none).
  static QuickToolLink? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<QuickToolScope>()?.link;

  @override
  bool updateShouldNotify(QuickToolScope oldWidget) => !identical(oldWidget.link, link);
}

/// The label of the photo's own colours in the picker.
const String quickPhotoColoursLabel = 'Colours in this photo';

/// The most of the photo's colours offered.
const int quickPhotoColourCount = 6;

/// Where a picture [aspect] wide over high is drawn in a band of [band]: fitted, in the middle.
Rect quickPictureRect(Size band, double aspect) {
  final w = math.min(band.width, band.height * aspect);
  return Rect.fromCenter(center: band.center(Offset.zero), width: w, height: w / aspect);
}

/// The pixel of a [width] x [height] picture drawn in [picture] under [point] (band points), or
/// null off the picture.
({int x, int y})? quickPixelAt(Offset point, Rect picture, int width, int height) {
  if (picture.isEmpty || width <= 0 || height <= 0) return null;
  final fx = (point.dx - picture.left) / picture.width, fy = (point.dy - picture.top) / picture.height;
  if (fx < 0 || fx >= 1 || fy < 0 || fy >= 1) return null;
  return (x: (fx * width).floor().clamp(0, width - 1), y: (fy * height).floor().clamp(0, height - 1));
}

/// The colour of [pixels] at ([x], [y]), opaque; null where it is see-through.
Color? quickColourAt(ImagePixels pixels, int x, int y) {
  if (x < 0 || y < 0 || x >= pixels.width || y >= pixels.height) return null;
  final b = pixels.bytes;
  if (pixels.channels == 1) {
    final v = b[y * pixels.width + x];
    return Color.fromARGB(255, v, v, v);
  }
  final i = (y * pixels.width + x) * pixels.channels;
  if (pixels.channels == 4 && b[i + 3] < 128) return null;
  return Color.fromARGB(255, b[i], b[i + 1], b[i + 2]);
}
