// OWNER: INT-101
//
// The build flags dovo_photo reads (ARCH v1.2 V2-04). Every flag is a compile-time
// `--dart-define`, default false and never flipped in code.
//
// * `DOVO_BEAUTY`: the Beauty tool of the photo tray (VED-26). Off: no Beauty tool.
// * `DOVO_PHOTO_TOOLS`: the photo tools (ENGINE_TODO §3D, Editor › Photo, the viewer's ⋯ menu and
//   the library's selection bar). Off: only Rotate photo and Photos to PDF, which predate it.
//   Release and phone builds pass it (scripts/release_defines.txt), so they show each tool as it
//   lands; the hub lists only the tools that are built and run on the platform.
//
// Still Photo Mode itself (`DOVO_PHOTO_EDITOR`) is decided where the photo intents are routed,
// not here. This is the only file of the package that reads build flags (architecture rule F in
// test/architecture/dependency_rules_test.dart); the overrides are test-only.

import 'package:flutter/foundation.dart';

/// The compile-time flags of the photo package.
///
/// See ARCH v1.2 V2-04, §3.
abstract final class PhotoFlags {
  /// `DOVO_BEAUTY`: the Beauty & Retouching suite. Default false.
  static const bool beauty = bool.fromEnvironment('DOVO_BEAUTY');

  /// `DOVO_PHOTO_TOOLS`: the photo tools. Default false.
  static const bool tools = bool.fromEnvironment('DOVO_PHOTO_TOOLS');

  /// Test-only override of [beauty]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugBeautyOverride;

  /// Test-only override of [tools]; null uses the compile-time value.
  @visibleForTesting
  static bool? debugToolsOverride;

  /// The effective `DOVO_BEAUTY` value.
  static bool get beautyEnabled => debugBeautyOverride ?? beauty;

  /// The effective `DOVO_PHOTO_TOOLS` value.
  static bool get toolsEnabled => debugToolsOverride ?? tools;

  /// Clears the overrides of this class.
  @visibleForTesting
  static void debugReset() {
    debugBeautyOverride = null;
    debugToolsOverride = null;
  }
}
