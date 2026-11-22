// OWNER: AIS-26
//
// The copy of the subtitle style presets sheet (AI_STUDIO_PLAN §4.3 U17, D-62). Preset names are
// user text: they appear in the UI only and are never logged (rule 30).

/// Copy of the style presets sheet (U17).
abstract final class PresetsStrings {
  /// The sheet's title.
  static const String title = 'Caption presets';

  /// The style section's row label and its button.
  static const String presetLabel = 'Preset';

  /// The style section's button that opens the sheet.
  static const String openPresets = 'Presets…';

  /// The style section's value when the track has no preset.
  static const String noPreset = 'None';

  /// The style section's value when the track's preset is deleted or unknown here.
  static const String customPreset = 'Custom';

  /// The built-in section's heading.
  static const String builtInHeading = 'Built-in';

  /// The user section's heading.
  static const String myPresetsHeading = 'My presets';

  /// The "Built-in" badge.
  static const String builtInBadge = 'Built-in';

  /// The chip on the preset the track uses.
  static const String inUse = 'In use';

  /// The chip when the track has diverged from its preset.
  static const String modified = 'Modified';

  /// The chip when the preset changed after the track applied it.
  static const String updated = 'Updated since applied';

  /// The badge of a preset whose imported font is missing.
  static const String missingFont = 'Font missing';

  /// Semantics and tooltip of the missing-font badge.
  static const String missingFontHint = 'This preset uses an imported font that isn’t available. Captions will show in the app’s default font.';

  /// Empty "My presets" (U17).
  static const String emptyMine = 'Save a track’s style to reuse it in any project.';

  /// The user presets could not be read.
  static const String loadFailed = 'Your presets couldn’t be loaded.';

  /// Retry loading.
  static const String retry = 'Try again';

  /// The presets file is not wired (tests, an unconfigured editor).
  static const String unavailable = 'Saved presets aren’t available here.';

  /// The track is locked.
  static const String locked = 'This track is locked. Unlock it to apply a preset.';

  /// The sample caption drawn on every tile.
  static const String sample = 'Every word counts';

  /// Save current style.
  static const String saveCurrent = 'Save current style as preset';

  /// The save prompt's title.
  static const String saveTitle = 'Save preset';

  /// The rename prompt's title.
  static const String renameTitle = 'Rename preset';

  /// The name field's hint.
  static const String nameHint = 'Preset name';

  /// Save.
  static const String save = 'Save';

  /// Cancel.
  static const String cancel = 'Cancel';

  /// The name is empty or too long.
  static const String nameInvalid = 'Use 1 to 60 characters.';

  /// The default name of a saved style.
  static const String defaultName = 'My style';

  /// Apply to track (menu and semantics hint).
  static const String apply = 'Apply to track';

  /// Rename (menu).
  static const String rename = 'Rename…';

  /// Duplicate (menu).
  static const String duplicate = 'Duplicate';

  /// Update a user preset with the track's current values (menu).
  static const String updateFromTrack = 'Update with current style';

  /// Delete (menu).
  static const String delete = 'Delete…';

  /// The delete confirmation's title.
  static const String deleteTitle = 'Delete this preset?';

  /// The delete confirmation's message.
  static const String deleteMessage = 'Tracks that use it keep their style.';

  /// The delete confirmation's button.
  static const String deleteConfirm = 'Delete';

  /// Semantics of a tile's menu.
  static String menuOf(String name) => 'More for $name';

  /// Semantics of a tile.
  static String tileSemantics(String name, {required bool builtIn, required bool current, required bool diverged, required bool fontMissing}) => [
        name,
        if (builtIn) builtInBadge,
        if (current) inUse,
        if (current && diverged) modified,
        if (fontMissing) missingFont,
      ].join(', ');

  // ---- Toasts ------------------------------------------------------------------------------------

  /// A preset was applied.
  static const String applied = 'Preset applied';

  /// A preset was saved.
  static const String saved = 'Preset saved';

  /// A preset was renamed.
  static const String renamed = 'Preset renamed';

  /// A preset was duplicated.
  static const String duplicated = 'Preset duplicated';

  /// A preset was updated.
  static const String updatedToast = 'Preset updated';

  /// A preset was deleted.
  static const String deleted = 'Preset deleted';

  /// The store is full.
  static const String limitReached = 'You can keep up to 100 presets. Delete one to save another.';

  /// The presets file was written by a newer version.
  static const String readOnly = 'These presets were saved by a newer version of Danaview and can’t be changed here.';

  /// Any other failure.
  static const String failed = 'That didn’t work. Try again.';

  /// The preset could not be applied (the track changed or is locked).
  static const String applyFailed = 'This preset couldn’t be applied.';

  /// Disabled reason of the action without a subtitle track.
  static const String noTrack = 'Add a subtitle track first.';

  /// Disabled reason of the action while the project can't be edited.
  static const String notEditable = 'The project can’t be edited right now.';
}
