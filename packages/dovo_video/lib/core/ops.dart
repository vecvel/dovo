// OWNER: CORE-01
// EXTENDED: AIS-01 (export lines for the 1.2.0 files)
//
// Public barrel: editing commands, rejections, outcomes, clipboard, selection, snapping and the
// snapshot-history session (ARCH §7). Pure Dart.

library;

export '../src/core/ops/clipboard.dart';
export '../src/core/ops/dry_run.dart';
export '../src/core/ops/edit_command.dart';
export '../src/core/ops/edit_context.dart';
export '../src/core/ops/limits.dart';
export '../src/core/ops/outcome.dart';
export '../src/core/ops/placement.dart';
export '../src/core/ops/rejections.dart';
export '../src/core/ops/requantize.dart';
export '../src/core/ops/selection.dart';
export '../src/core/ops/snapping.dart';
export '../src/core/session/session.dart';

// 1.2.0 (AIS-01, AI_STUDIO_PLAN §3.2).
export '../src/core/ops/speech_snap.dart';
