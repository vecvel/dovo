// What a photo tool tells the shared screen (quick_tool_screen.dart): its settings, its options
// panel, the preview of the photo on screen and the files a run makes. The screen does the rest:
// photos in and out, the live preview, the output panel (format, quality, details), where to save,
// running with progress and cancel, saving and the result sheet. Convert photo
// (../convert/convert_photo.dart) is the pattern to copy.

import 'package:dovo_render/image.dart';
import 'package:flutter/widgets.dart';

import 'quick_tool_input.dart';
import 'quick_tool_output.dart';
import 'quick_tool_preview.dart';
import 'quick_tool_run.dart';
import 'quick_tool_widgets.dart' show QuickPreviewView;

/// What a tool knows while its screen is open.
@immutable
final class QuickToolContext {
  /// The photos, the one on screen ([current]) and what it says about itself ([info], null while
  /// it opens or when it can't be read), on a device whose engine has [features]. A tool that
  /// [QuickToolSpec.readsAllPhotos] also gets every photo's in [infos].
  const QuickToolContext({required this.photos, required this.current, required this.features, this.info, this.infos = const [], this.estimate});

  /// The photos the tool works on.
  final List<QuickToolInput> photos;

  /// The index of the photo on screen.
  final int current;

  /// What the photo on screen says about itself (size, format, details), once it is open.
  final ImageFileInfo? info;

  /// What the engine adds on this device (HEIC, subjects, text).
  final ImageFeatures features;

  /// What each photo says about itself, in [photos] order (null while it opens or when it can't
  /// be read); empty unless the tool [QuickToolSpec.readsAllPhotos].
  final List<ImageFileInfo?> infos;

  /// What the photo at [index] says about itself, when known.
  ImageFileInfo? infoOf(int index) => index == current && info != null ? info : (index < infos.length ? infos[index] : null);

  /// A rough size of the photo on screen as saved, from a preview that shows the saved look.
  final int? estimate;

  /// The photo on screen.
  QuickToolInput get photo => photos[current];
}

/// The shared output panel: which of its parts a tool shows.
@immutable
final class QuickOutputPanel {
  /// The panel; [allowed] limits the format chips (null: every format the device saves).
  const QuickOutputPanel({this.formats = true, this.quality = true, this.details = true, this.allowed});

  /// The format chips.
  final bool formats;

  /// The quality slider (only for JPEG and HEIC).
  final bool quality;

  /// Keep or remove the details (location).
  final bool details;

  /// The formats offered (null: all).
  final Set<QuickOutputFormat>? allowed;
}

/// The settings of a tool that has no options of its own (Convert photo: only the output panel).
@immutable
final class QuickNoSettings {
  /// No settings.
  const QuickNoSettings();
}

/// A photo tool's logic for the shared screen, with its settings of type [S] (an immutable value).
abstract class QuickToolSpec<S> {
  /// A spec.
  const QuickToolSpec();

  /// The settings the screen opens with.
  S initialSettings(QuickToolContext context);

  /// The output settings the screen opens with.
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings();

  /// The shared output panel; null hides it (the tool decides how files are saved).
  QuickOutputPanel? get outputPanel => const QuickOutputPanel();

  /// Whether the tool needs what every photo says about itself ([QuickToolContext.infos]), not only
  /// the one on screen (a layout of all the photos).
  bool get readsAllPhotos => false;

  /// Whether the photos can be put in another order by dragging them in the strip (the order
  /// matters to the result).
  bool get reorderable => false;

  /// The run button for [photos] photos ("Convert 3 photos").
  String actionLabel(int photos);

  /// The word for running, before "2 of 5" ("Converting").
  String get runningLabel;

  /// The tool's own options under the preview; null: none. Call [update] with new settings.
  Widget? options(BuildContext context, QuickToolContext tool, S settings, ValueChanged<S> update) => null;

  /// The preview card; null shows the shared [card]. A tool whose preview people work on (drag a
  /// divider, tap a colour) builds its own from the card's preview, busy flag, error and height.
  Widget? previewView(BuildContext context, QuickToolContext tool, S settings, ValueChanged<S> update, QuickPreviewView card) => null;

  /// The preview of the photo on screen; null shows no preview.
  QuickPreviewRequest? preview(QuickToolContext context, S settings, QuickOutputSettings output);

  /// The files a run makes from [QuickToolContext.photos].
  List<QuickToolJob> jobs(QuickToolContext context, S settings, QuickOutputSettings output);
}
