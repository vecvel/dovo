// OWNER: CORE-01
//
// Public barrel of the render contract's data (ARCH §11, §14.1): the RenderPlan v1 and its codec,
// validator and diff, render ranges, export and encode settings, sprite requests, time, ids,
// placement geometry, the text layout spec, media ports and the LUT formats. Pure Dart; no
// dart:io, no Flutter. The video editor's compiler (the dovo_video core) and the photo editor build
// plans from these types; engines and the reference renderer read them.

library;

export 'src/color/lut/cube_lut.dart';
export 'src/color/lut/float16.dart';
export 'src/color/lut/vlut.dart';
export 'src/geometry/canvas.dart';
export 'src/geometry/geometry.dart';
export 'src/ids/ids.dart';
export 'src/media/media_access_port.dart';
export 'src/media/media_probe.dart';
export 'src/media/picked_media.dart';
export 'src/media/resolved_media.dart';
export 'src/plan/bitrate.dart';
export 'src/plan/encode_settings.dart';
export 'src/plan/export_presets.dart';
export 'src/plan/export_settings.dart';
export 'src/plan/plan_diff.dart';
export 'src/plan/plan_json.dart';
export 'src/plan/plan_validator.dart';
export 'src/plan/render_plan.dart';
export 'src/plan/render_ranges.dart';
export 'src/plan/sprite_request.dart';
export 'src/text/text_layout_spec.dart';
export 'src/time/map_segment.dart';
export 'src/time/time.dart';
export 'src/time/timecode.dart';
