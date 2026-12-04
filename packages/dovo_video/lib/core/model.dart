// OWNER: CORE-01
// EXTENDED: AIS-01 (export lines for the 1.2.0 files)
//
// Public barrel: the immutable domain model of the video project (ARCH §5, §6); time and ids
// live in dovo_render. Pure Dart; no dart:io.
// Barrels never change after CORE-01 (BUILD_PLAN §2): a ticket that needs more public files
// re-exports them from one of its own files.

library;

export '../src/core/model/keyframes/keyframes.dart';
export '../src/core/model/model.dart';
export '../src/core/model/pool/pool.dart';

// 1.2.0 (AIS-01, AI_STUDIO_PLAN §3.2).
export '../src/core/model/cue_rich.dart';
export '../src/core/model/subtitle_presets.dart';
