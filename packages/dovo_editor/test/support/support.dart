// OWNER: UX-01
//
// Shared test support for dovo_editor (BUILD_PLAN UX-01): import
// `../support/support.dart` (relative to your test directory) for the harness, fakes, the surface
// matrix and the owner UI rules (the kit's checks, package:dovo_test_support/dovo_test_support.dart, with the
// editor's user-content regions exempt).

export 'package:dovo_test_support/dovo_test_support.dart' hide expectOwnerUiRules, ownerUiViolations;

export 'editor_test_harness.dart';
export 'fake_media_pool_service.dart';
export 'fake_project_repository.dart';
export 'owner_ui_rules.dart';
export 'row_heights.dart';
