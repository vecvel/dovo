// The phones and tablets Device frame draws, from their published sizes: each screen's pixels (its
// shape), the corner radius of the display, the border around it (black glass, then the metal
// band), the camera cut-out (the Dynamic Island, a punch hole, or a dot in the bezel) and the side
// buttons. Every length is a share of the screen's width as the device stands upright, so a frame
// is the same drawing at any size; the border is the body's width less the display's, halved,
// measured on the published body and display sizes.
//
// [handheldLayout] lays a device out around a screen of a given size, upright or on its side (the
// device turned anticlockwise: the camera on the left, the side buttons on top and bottom). It is
// pure geometry; device_frame.dart draws it with the engine's shapes.

import 'dart:math' as math;

import 'package:dovo_render/image.dart' show ImageColour;
import 'package:meta/meta.dart';

/// A long side of a device as it stands upright (top: the short edge at the top).
enum DeviceSide {
  /// The left edge.
  left,

  /// The right edge.
  right,

  /// The top edge.
  top,
}

/// A side button: on [side], starting [at] along the screen's length on that side (from the top,
/// or from the left on the top edge), [length] long; both shares of that length.
typedef DeviceButton = ({DeviceSide side, double at, double length});

/// A device's shape around its screen, upright.
@immutable
final class DeviceGeometry {
  /// The shape; every length is a share of the screen's width.
  const DeviceGeometry({
    required this.screenWidth,
    required this.screenHeight,
    required this.screenRadius,
    required this.edge,
    required this.band,
    this.island,
    this.punch,
    this.camera,
    this.buttons = const [],
  });

  /// The screen in pixels, upright.
  final int screenWidth, screenHeight;

  /// The display's corner radius.
  final double screenRadius;

  /// The border around the display: the black glass and the band together.
  final double edge;

  /// The metal band, the outside of [edge].
  final double band;

  /// The Dynamic Island: its width, height and gap from the screen's top.
  final ({double width, double height, double top})? island;

  /// A punch-hole camera: its diameter and its centre's distance from the screen's top.
  final ({double diameter, double top})? punch;

  /// A camera dot in the middle of the right bezel (a tablet's long edge): its diameter.
  final double? camera;

  /// The side buttons.
  final List<DeviceButton> buttons;

  /// The screen's width over its height, upright.
  double get ratio => screenWidth / screenHeight;
}

/// The iPhone side buttons: Action, volume up and down on the left; the side button and Camera
/// Control on the right.
const List<DeviceButton> _iphoneButtons = [
  (side: DeviceSide.left, at: 0.165, length: 0.045),
  (side: DeviceSide.left, at: 0.245, length: 0.085),
  (side: DeviceSide.left, at: 0.345, length: 0.085),
  (side: DeviceSide.right, at: 0.27, length: 0.13),
  (side: DeviceSide.right, at: 0.56, length: 0.065),
];

/// A phone or tablet Device frame draws. The Dynamic Island is 125 × 37 points, 11 below the
/// screen's top.
enum DeviceModel {
  /// iPhone 17: 6.3-inch 1206 × 2622 display (402 points), 71.5 mm wide body.
  iphone17(
    'iPhone 17',
    DeviceGeometry(
      screenWidth: 1206,
      screenHeight: 2622,
      screenRadius: 62 / 402,
      edge: 0.0369,
      band: 0.013,
      island: (width: 125 / 402, height: 37 / 402, top: 11 / 402),
      buttons: _iphoneButtons,
    ),
  ),

  /// iPhone Air: 6.5-inch 1260 × 2736 display (420 points), 74.7 mm wide body.
  iphoneAir(
    'iPhone Air',
    DeviceGeometry(
      screenWidth: 1260,
      screenHeight: 2736,
      screenRadius: 62 / 420,
      edge: 0.0369,
      band: 0.012,
      island: (width: 125 / 420, height: 37 / 420, top: 11 / 420),
      buttons: _iphoneButtons,
    ),
  ),

  /// iPhone 17 Pro: 6.3-inch 1206 × 2622 display (402 points), 71.9 mm wide body.
  iphone17Pro(
    'iPhone 17 Pro',
    DeviceGeometry(
      screenWidth: 1206,
      screenHeight: 2622,
      screenRadius: 62 / 402,
      edge: 0.0396,
      band: 0.015,
      island: (width: 125 / 402, height: 37 / 402, top: 11 / 402),
      buttons: _iphoneButtons,
    ),
  ),

  /// iPhone 17 Pro Max: 6.9-inch 1320 × 2868 display (440 points), 78.0 mm wide body.
  iphone17ProMax(
    'iPhone 17 Pro Max',
    DeviceGeometry(
      screenWidth: 1320,
      screenHeight: 2868,
      screenRadius: 62 / 440,
      edge: 0.0351,
      band: 0.0135,
      island: (width: 125 / 440, height: 37 / 440, top: 11 / 440),
      buttons: _iphoneButtons,
    ),
  ),

  /// iPad Pro 13-inch: 2064 × 2752 display, a thin even border (215.5 mm wide body), the front
  /// camera on the long edge.
  ipadPro(
    'iPad Pro',
    DeviceGeometry(
      screenWidth: 2064,
      screenHeight: 2752,
      screenRadius: 0.02,
      edge: 0.0426,
      band: 0.0055,
      camera: 0.0085,
      buttons: [
        (side: DeviceSide.top, at: 0.80, length: 0.07),
        (side: DeviceSide.right, at: 0.06, length: 0.06),
        (side: DeviceSide.right, at: 0.13, length: 0.06),
      ],
    ),
  ),

  /// An Android phone: a 20:9 1080 × 2400 display with a punch-hole camera.
  android(
    'Android',
    DeviceGeometry(
      screenWidth: 1080,
      screenHeight: 2400,
      screenRadius: 0.085,
      edge: 0.036,
      band: 0.012,
      punch: (diameter: 0.034, top: 0.030),
      buttons: [
        (side: DeviceSide.right, at: 0.20, length: 0.07),
        (side: DeviceSide.right, at: 0.30, length: 0.14),
      ],
    ),
  );

  const DeviceModel(this.label, this.geometry);

  /// Its name.
  final String label;

  /// Its shape.
  final DeviceGeometry geometry;

  /// The iPhones, in the model row's order.
  static const List<DeviceModel> iphones = [iphone17, iphoneAir, iphone17Pro, iphone17ProMax];

  /// The finishes it comes in.
  List<DeviceFinish> get finishes => switch (this) {
        iphone17Pro || iphone17ProMax => DeviceFinish.values,
        _ => const [DeviceFinish.black, DeviceFinish.silver],
      };
}

/// The colour of a device's band and buttons.
enum DeviceFinish {
  /// Black.
  black('Black', ImageColour(0.17, 0.17, 0.18), ImageColour(0.36, 0.36, 0.38), ImageColour(0.23, 0.23, 0.25)),

  /// Silver.
  silver('Silver', ImageColour(0.79, 0.80, 0.81), ImageColour(0.95, 0.95, 0.96), ImageColour(0.70, 0.71, 0.73)),

  /// The Pro's orange.
  orange('Orange', ImageColour(0.89, 0.46, 0.20), ImageColour(0.98, 0.67, 0.44), ImageColour(0.80, 0.40, 0.17)),

  /// The Pro's deep blue.
  blue('Deep blue', ImageColour(0.20, 0.25, 0.36), ImageColour(0.38, 0.44, 0.57), ImageColour(0.17, 0.21, 0.31));

  const DeviceFinish(this.label, this.band, this.highlight, this.button);

  /// The chip label.
  final String label;

  /// The band's colour, its highlight and the buttons'.
  final ImageColour band, highlight, button;
}

/// A rounded rectangle of a device, in its own pixels.
typedef DeviceBox = ({double x, double y, double w, double h, double r});

/// A device laid out around its screen: the body (the band's outside), the black glass inside the
/// band, the screen, the buttons standing out of the body, the camera cut-out over the screen or
/// the camera dot in the bezel, and the width of the band's highlight.
typedef HandheldLayout = ({
  DeviceBox body,
  DeviceBox glass,
  DeviceBox screen,
  List<DeviceBox> buttons,
  DeviceBox? cutout,
  DeviceBox? camera,
  double highlight,
});

/// [g]'s device around a [sw] x [sh] screen: upright when the screen is taller than wide, else on
/// its side (turned anticlockwise).
HandheldLayout handheldLayout(DeviceGeometry g, double sw, double sh) {
  final side = sw > sh;
  // Upright: W across, L down.
  final w = side ? sh : sw, l = side ? sw : sh;
  final e = g.edge * w, band = g.band * w;
  final r = g.screenRadius * w;
  final bw = w + 2 * e, bh = l + 2 * e;
  final body = (x: 0.0, y: 0.0, w: bw, h: bh, r: r + e);
  final glass = (x: band, y: band, w: bw - 2 * band, h: bh - 2 * band, r: r + e - band);
  final screen = (x: e, y: e, w: w, h: l, r: r);
  // Buttons stand out of the band by a little and are as thick as a third of the border.
  final bt = 0.3 * e, out = 0.2 * e;
  final buttons = [
    for (final b in g.buttons)
      switch (b.side) {
        DeviceSide.left => (x: -out, y: e + b.at * l, w: bt, h: b.length * l, r: bt / 2),
        DeviceSide.right => (x: bw - bt + out, y: e + b.at * l, w: bt, h: b.length * l, r: bt / 2),
        DeviceSide.top => (x: e + b.at * w, y: -out, w: b.length * w, h: bt, r: bt / 2),
      },
  ];
  DeviceBox? cutout;
  if (g.island case final i?) {
    final (iw, ih) = (i.width * w, i.height * w);
    cutout = (x: e + (w - iw) / 2, y: e + i.top * w, w: iw, h: ih, r: ih / 2);
  } else if (g.punch case final p?) {
    final d = p.diameter * w;
    cutout = (x: e + (w - d) / 2, y: e + p.top * w - d / 2, w: d, h: d, r: d / 2);
  }
  DeviceBox? camera;
  if (g.camera case final c?) {
    final d = c * w;
    camera = (x: bw - e / 2 - d / 2, y: (bh - d) / 2, w: d, h: d, r: d / 2);
  }
  final highlight = math.max(0.75, 0.25 * band);
  if (!side) return (body: body, glass: glass, screen: screen, buttons: buttons, cutout: cutout, camera: camera, highlight: highlight);
  // On its side: the upright drawing turned a quarter anticlockwise; its right edge is now the top.
  DeviceBox turn(DeviceBox b) => (x: b.y, y: bw - b.x - b.w, w: b.h, h: b.w, r: b.r);
  return (
    body: turn(body),
    glass: turn(glass),
    screen: turn(screen),
    buttons: [for (final b in buttons) turn(b)],
    cutout: cutout == null ? null : turn(cutout),
    camera: camera == null ? null : turn(camera),
    highlight: highlight,
  );
}
