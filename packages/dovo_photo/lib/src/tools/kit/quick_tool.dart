// What a photo tool is, for the places that list and open it (Editor › Photo, the viewer's ⋯ menu,
// the library's selection bar): its id, title, icon, one line about it, the platforms it runs on,
// how many photos it takes and the screen it opens. In code they are "quick tools", apart from the
// photo editor's tray tools (`PhotoToolId`).
//
// [QuickToolId] fixes every tool's place and group in the hub (the owner's list, ENGINE_TODO §3D);
// a tool shows once its definition is in the catalog (quick_tool_catalog.dart) and it runs here.

import 'package:dovo_render/image.dart' show ImageFeatures;
import 'package:flutter/widgets.dart';

import 'quick_tool_input.dart';
import 'quick_tool_port.dart';

/// The groups of the hub's Photo section, in order.
enum QuickToolGroup {
  /// Format, size and pages.
  convert('Convert and size'),

  /// Frames, layouts and wallpapers.
  layout('Frames and layouts'),

  /// Backgrounds, colours and comparing.
  cutOut('Cut out and compare'),

  /// GIFs.
  animation('Animation');

  const QuickToolGroup(this.title);

  /// The group's heading.
  final String title;
}

/// Where the hub lists a tool.
enum QuickToolSection {
  /// Editor › Photo.
  photo,

  /// Editor › Document (a tool that starts from PDFs).
  document,
}

/// Every photo tool, in hub order. Built or not; the catalog says which are.
enum QuickToolId {
  /// The photo editor (S8, Still Photo Mode): the app shell opens it.
  editPhoto(null),

  /// Convert photo: another format, keeping or removing details.
  convert(QuickToolGroup.convert),

  /// Compress: smaller files.
  compress(QuickToolGroup.convert),

  /// Resize: new pixel sizes.
  resize(QuickToolGroup.convert),

  /// Rotate photo (the viewer's Save rotated copy): the app shell runs it.
  rotate(QuickToolGroup.convert),

  /// Photos to PDF (the PDF tools' merge): the app shell runs it.
  photosToPdf(QuickToolGroup.convert),

  /// Border and frame.
  border(QuickToolGroup.layout),

  /// Device frame: phone, laptop, browser, window.
  deviceFrame(QuickToolGroup.layout),

  /// Combine photos into one.
  combine(QuickToolGroup.layout),

  /// Contact sheet.
  contactSheet(QuickToolGroup.layout),

  /// Split into tiles.
  splitTiles(QuickToolGroup.layout),

  /// Wallpaper maker.
  wallpaper(QuickToolGroup.layout),

  /// Remove background (solid, white, green screen, signature).
  removeBackground(QuickToolGroup.cutOut),

  /// Compare two photos.
  compare(QuickToolGroup.cutOut),

  /// Colours in photo.
  colours(QuickToolGroup.cutOut),

  /// Make GIF.
  makeGif(QuickToolGroup.animation),

  /// GIF to photos.
  gifToPhotos(QuickToolGroup.animation),

  /// PDF to photos (listed under Documents).
  pdfToPhotos(null, QuickToolSection.document);

  const QuickToolId(this.group, [this.section = QuickToolSection.photo]);

  /// Its group in the Photo section (null: before the groups, or another section).
  final QuickToolGroup? group;

  /// Where the hub lists it.
  final QuickToolSection section;
}

/// How many photos a tool takes.
@immutable
final class QuickToolInputs {
  /// At least [min], at most [max] (null: any number).
  const QuickToolInputs(this.min, [this.max]) : assert(min >= 1 && (max == null || max >= min));

  /// One photo.
  static const single = QuickToolInputs(1, 1);

  /// One photo or many (each made into its own file, or together).
  static const many = QuickToolInputs(1);

  /// Exactly two (Compare).
  static const pair = QuickToolInputs(2, 2);

  /// Two or more (Combine, Make GIF).
  static const several = QuickToolInputs(2);

  /// The fewest.
  final int min;

  /// The most (null: any number).
  final int? max;

  /// Whether more than one may be picked.
  bool get multiple => max == null || max! > 1;

  /// Whether [count] photos are right.
  bool accepts(int count) => count >= min && (max == null || count <= max!);
}

/// The platforms a tool runs on unless it says otherwise (the image engine's).
const Set<TargetPlatform> quickToolPlatforms = {TargetPlatform.iOS, TargetPlatform.android, TargetPlatform.macOS};

/// Opens [tool]'s screen on [inputs] (already picked, never empty).
typedef QuickToolScreenBuilder = Widget Function(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs);

/// One photo tool.
@immutable
final class QuickToolDefinition {
  /// A tool; without [builder] the app shell runs it (Rotate photo, Photos to PDF, Edit photo).
  const QuickToolDefinition({
    required this.id,
    required this.title,
    required this.description,
    required this.icon,
    this.keywords = const [],
    this.platforms = quickToolPlatforms,
    this.inputs = QuickToolInputs.many,
    this.accepts = QuickToolAccepts.photos,
    this.needs,
    this.builder,
  });

  /// Its id: place and group in the hub.
  final QuickToolId id;

  /// The row's title ("Convert photo").
  final String title;

  /// The row's one line: what it does.
  final String description;

  /// Its own icon (DovoIcons).
  final IconData icon;

  /// Words a hub search finds it by, besides its title.
  final List<String> keywords;

  /// Where it runs.
  final Set<TargetPlatform> platforms;

  /// How many photos it takes.
  final QuickToolInputs inputs;

  /// What its picker offers.
  final QuickToolAccepts accepts;

  /// What it needs of the engine on this device (HEIC, subjects, text); null: nothing more.
  final bool Function(ImageFeatures features)? needs;

  /// Its screen (null: the app shell runs it).
  final QuickToolScreenBuilder? builder;
}
