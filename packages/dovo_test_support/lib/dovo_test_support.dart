// Shared screen-test checks (dev dependency only, never shipped): the surface matrix and the owner's
// UI rules (no overflow, Figtree chrome text, no round text buttons, neutral hairline borders, no
// hover or press effect), used by the screen tests of every package that builds on the kit.

library;

export 'src/neutral_borders.dart';
export 'src/no_press_effects.dart';
export 'src/owner_ui_rules.dart';
export 'src/surface_matrix.dart';
