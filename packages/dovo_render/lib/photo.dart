// OWNER: INT-101
//
// Public barrel of the photo recipe, the image engine's input (ARCH v1.2 §4.4, §5.7, §6.2;
// ENGINE_TODO §7.2): recipes and their codec, still lowering, colour (recipe LUT, HSL, curves),
// geometry, masks, overlays and export, and the photo-clip lowering of the timeline. It lives next
// to the render plan; dovo_photo builds recipes (and keeps the document, history, store, presets
// and batch) and the video editor reads them on image clips. Pure Dart; no dart:io, no Flutter.
//
// A ticket that needs more public files re-exports them from one of its own files exported here
// (VED-02 from photo/model/model.dart and photo/codec/codec.dart, and so on).

library;

export 'src/color/curves/curves.dart';
export 'src/color/hsl/hsl.dart';
export 'src/color/recipe_lut.dart';
export 'src/photo/codec/codec.dart';
export 'src/photo/color_space.dart';
export 'src/photo/export/export.dart';
export 'src/photo/geometry/geometry.dart';
export 'src/photo/ken_burns.dart';
export 'src/photo/lowering/stages.dart';
export 'src/photo/lowering/still_compiler.dart';
export 'src/photo/masks/masks.dart';
export 'src/photo/metadata_policy.dart';
export 'src/photo/model/model.dart';
export 'src/photo/overlays/overlays.dart';
export 'src/photo/tone/tone.dart';
export 'src/plan/lowering_photo_clip.dart';
