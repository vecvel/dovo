// OWNER: CORE-08
// EXTENDED: AIS-02 (rich cue rules, invariants I10 and I11)
//
// Sub-barrel of `lib/src/core/validate/` (exported by `lib/core/eval.dart`): the project validator for
// invariants I1–I11 and `repair()` (ARCH §6.9, domain.md §5, AI_STUDIO_PLAN §3.3).
// `ProjectOpenWarning` stays declared here because the repository contract
// (`LoadedProject.warnings`, CORE-25) refers to it. Of the rich cue rules only the grapheme count
// is public; the checks and repairs stay internal to the validator and `repair()`.

import 'package:meta/meta.dart';

export 'repair.dart';
export 'rich_cue_rules.dart' show cueGraphemeCount;
export 'transition_bounds.dart';
export 'validator.dart';
export 'violation.dart';

/// Something `repair()` fixed or an unknown value met while opening a project (never fatal).
@immutable
final class ProjectOpenWarning {
  /// Creates a warning with a stable [code] and a message without paths or user content.
  const ProjectOpenWarning(this.code, [this.message = '']);

  /// Stable code (e.g. `unknownEnum`, `overlapRepaired`, `offGridSnapped`; `repair()` uses the
  /// codes of `RepairCodes`).
  final String code;

  /// Diagnostic detail.
  final String message;

  @override
  bool operator ==(Object other) => other is ProjectOpenWarning && other.code == code && other.message == message;

  @override
  int get hashCode => Object.hash(code, message);

  @override
  String toString() => 'ProjectOpenWarning($code${message.isEmpty ? '' : ': $message'})';
}
