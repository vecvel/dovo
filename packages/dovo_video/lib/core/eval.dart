// OWNER: CORE-01
// EXTENDED: AIS-01 (export lines for the 1.2.0 files)
//
// Public barrel: evaluation, geometry, time maps, transition limits, visual packing and the
// project validator (ARCH §6.4, §6.7, §6.9, §11.6, §13.5). Pure Dart.

library;

export '../src/core/eval/clip_time_map.dart';
export '../src/core/eval/evaluate.dart';
export '../src/core/eval/geometry.dart';
export '../src/core/eval/speed_math.dart';
export '../src/core/eval/text_animation_eval.dart';
export '../src/core/eval/text_layout_spec.dart';
export '../src/core/eval/transition_limits.dart';
export '../src/core/eval/visual_packing.dart';
export '../src/core/validate/validate.dart';

// 1.2.0 (AIS-01, AI_STUDIO_PLAN §3.2).
export '../src/core/eval/cue_text_ops.dart';
export '../src/core/eval/karaoke_eval.dart';
