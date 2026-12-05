// The photo tools that are built: one arm per tool in [quickToolOf] (null until its lane lands it),
// and [quickToolsProvider], the ones this build, platform and engine run. Adding a tool is one arm
// here; its place comes from QuickToolId. Each arm stands apart so lanes don't touch each
// other's lines.

import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoIcons;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../image_engine.dart';
import '../../photo_flags.dart';
import '../border/border_frame.dart';
import '../colours/colours_in_photo.dart';
import '../combine/combine_photos.dart';
import '../compare/compare_photos.dart';
import '../compress/compress_photo.dart';
import '../contact_sheet/contact_sheet.dart';
import '../convert/convert_photo.dart';
import '../device_frame/device_frame.dart';
import '../gif_to_photos/gif_to_photos.dart';
import '../make_gif/make_gif.dart';
import '../pdf_to_photos/pdf_to_photos.dart';
import '../remove_background/remove_background.dart';
import '../resize/resize_photo.dart';
import '../split/split_tiles.dart';
import '../wallpaper/wallpaper.dart';
import 'quick_tool.dart';
import 'quick_tool_port.dart';

/// The definition of [id], or null while it isn't built.
QuickToolDefinition? quickToolOf(QuickToolId id) => switch (id) {
      QuickToolId.editPhoto => editPhotoTool,

      QuickToolId.convert => convertPhotoTool,

      QuickToolId.compress => compressPhotoTool,

      QuickToolId.resize => resizePhotoTool,

      QuickToolId.rotate => rotatePhotoTool,

      QuickToolId.photosToPdf => photosToPdfTool,

      QuickToolId.border => borderFrameTool,

      QuickToolId.deviceFrame => deviceFrameTool,

      QuickToolId.combine => combinePhotosTool,

      QuickToolId.contactSheet => contactSheetTool,

      QuickToolId.splitTiles => splitTilesTool,

      QuickToolId.wallpaper => wallpaperTool,

      QuickToolId.removeBackground => removeBackgroundTool,

      QuickToolId.compare => comparePhotosTool,

      QuickToolId.colours => coloursInPhotoTool,

      QuickToolId.makeGif => makeGifTool,

      QuickToolId.gifToPhotos => gifToPhotosTool,

      QuickToolId.pdfToPhotos => pdfToPhotosTool,
    };

/// The photo editor (S8): the app shell opens it, behind its own flag.
const editPhotoTool = QuickToolDefinition(
  id: QuickToolId.editPhoto,
  title: 'Edit photo',
  description: 'Crop, adjust and filter',
  icon: DovoIcons.editPhoto,
  keywords: ['edit', 'adjust', 'crop', 'filter', 'photo', 'image', 'picture'],
  inputs: QuickToolInputs.single,
);

/// A turned copy of a photo (photo_rotation.dart): the app shell runs it.
const rotatePhotoTool = QuickToolDefinition(
  id: QuickToolId.rotate,
  title: 'Rotate photo',
  description: 'Save a turned copy',
  icon: DovoIcons.rotateRight,
  keywords: ['rotate', 'turn', 'orientation', 'photo', 'image', 'picture', 'copy'],
  inputs: QuickToolInputs.single,
);

/// The PDF tools' merge of photos as pages, a page each (one photo makes a one-page PDF): the app
/// shell runs it.
const photosToPdfTool = QuickToolDefinition(
  id: QuickToolId.photosToPdf,
  title: 'Photos to PDF',
  description: 'Make one PDF from photos',
  icon: DovoIcons.photosToPdf,
  keywords: ['pdf', 'photos', 'images', 'pictures', 'convert', 'combine', 'merge', 'scan'],
);

/// The tools with their own screen that this build, platform and engine run, in hub order: none
/// without `DOVO_PHOTO_TOOLS` or the image engine, and those taking PDFs only where the app
/// supplies PDF pages ([quickPdfPagesProvider]). The tools the app shell runs (Rotate photo,
/// Photos to PDF, Edit photo) are not in it; the hub adds them by its own rules.
final quickToolsProvider = Provider<List<QuickToolDefinition>>((ref) {
  if (!PhotoFlags.toolsEnabled) return const [];
  final engine = ref.watch(imageEngineProvider);
  if (engine == null) return const [];
  final platform = defaultTargetPlatform;
  final pdfPages = ref.watch(quickPdfPagesProvider);
  return [
    for (final id in QuickToolId.values)
      if (quickToolOf(id) case final tool?
          when tool.builder != null &&
              tool.platforms.contains(platform) &&
              (tool.needs?.call(engine.features) ?? true) &&
              (tool.accepts != QuickToolAccepts.pdfs || pdfPages != null))
        tool,
  ];
}, name: 'quickToolsProvider');
