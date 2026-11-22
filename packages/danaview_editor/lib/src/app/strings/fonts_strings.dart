// OWNER: AIS-25
//
// Copy of fonts v2 (AI_STUDIO_PLAN §4.3 U16, U19 and D-61): the font picker's tabs, script chips
// and empty states, the import flow (rights reminder, errors, done toasts), the missing-font banner
// and Settings › Video editor › Fonts. Plain, specific and with a next step where one exists
// (ARCH §19). The rights reminder and the U16 error lines are the owner-approved wording (D-61).

import 'package:danaview_editor_core/formats.dart' show SfntError, SfntErrorCode;
import 'package:danaview_editor_core/store.dart' show FontImportFailure, maxFontDisplayNameLength, maxLibraryFonts;

import '../../editor/text/font_library_controller.dart' show FontPickerTab, FontScriptFilter;

/// Copy of fonts v2 (U16, U19, D-61).
abstract final class FontsStrings {
  // ---- Picker ---------------------------------------------------------------------------------

  /// The label of [tab].
  static String tab(FontPickerTab tab) => switch (tab) {
        FontPickerTab.all => 'All',
        FontPickerTab.favourites => 'Favourites',
        FontPickerTab.recent => 'Recent',
        FontPickerTab.imported => 'Imported',
      };

  /// Semantics label of the tab row.
  static const String tabs = 'Font lists';

  /// Semantics label of the script chips.
  static const String scripts = 'Filter by script';

  /// The chip that clears the script filter.
  static const String allScripts = 'All scripts';

  /// The label of a script chip.
  static String script(FontScriptFilter filter) => switch (filter) {
        FontScriptFilter.latin => 'Latin',
        FontScriptFilter.greek => 'Greek',
        FontScriptFilter.cyrillic => 'Cyrillic',
        FontScriptFilter.arabic => 'Arabic',
        FontScriptFilter.hebrew => 'Hebrew',
        FontScriptFilter.devanagari => 'Devanagari',
        FontScriptFilter.bengali => 'Bengali',
        FontScriptFilter.gurmukhi => 'Gurmukhi',
        FontScriptFilter.gujarati => 'Gujarati',
        FontScriptFilter.tamil => 'Tamil',
        FontScriptFilter.telugu => 'Telugu',
        FontScriptFilter.kannada => 'Kannada',
        FontScriptFilter.malayalam => 'Malayalam',
        FontScriptFilter.sinhala => 'Sinhala',
        FontScriptFilter.thai => 'Thai',
        FontScriptFilter.cjk => 'CJK (system)',
      };

  /// The script badge of a row: the first script, plus a count of the others.
  static String scriptBadge(List<FontScriptFilter> scripts) {
    if (scripts.isEmpty) return 'Symbols';
    final first = script(scripts.first);
    return scripts.length == 1 ? first : '$first +${scripts.length - 1}';
  }

  /// "Import font…".
  static const String importFont = 'Import font…';

  /// Empty state of the All tab with a search (no search keeps the v1 copy of TextStrings).
  static String noMatch(String query) => 'No font matches "$query".';

  /// Empty Favourites tab.
  static const String emptyFavourites = 'Tap the star on a font to keep it here.';

  /// Empty Recent tab.
  static const String emptyRecent = 'Fonts you choose show up here.';

  /// Empty Imported tab.
  static const String emptyImported = 'Import a .ttf or .otf font to use it in captions and titles.';

  /// Empty Imported tab where import is not available.
  static const String emptyImportedNoImport = 'No imported fonts yet.';

  /// No font of the chosen script in this list.
  static String emptyScript(FontScriptFilter filter) => 'No ${script(filter)} fonts in this list.';

  /// The CJK chip's note (D-60: CJK uses the system fonts).
  static const String cjkNote = "Chinese, Japanese and Korean text uses your device's fonts. Import a CJK font to choose one.";

  /// Semantics label of a picker row.
  static String row(String name, {required String kind, required String scripts, required bool selected, required bool favourite}) =>
      '$name, $kind, $scripts${favourite ? ', favourite' : ''}${selected ? ', selected' : ''}';

  /// The kind caption of an imported font.
  static const String importedKind = 'imported';

  /// Shown while an imported font loads.
  static const String loading = 'Loading…';

  /// Shown when an imported font failed to load.
  static const String notLoaded = "Couldn't load";

  /// Semantics and tooltip of the star of [name].
  static String favourite(String name, {required bool on}) => on ? 'Remove $name from favourites' : 'Add $name to favourites';

  // ---- Import flow (D-61) ---------------------------------------------------------------------

  /// Title of the rights reminder.
  static const String reminderTitle = 'Import this font?';

  /// The rights reminder, shown on every import (D-61, owner wording).
  static const String reminder =
      "Only import fonts you have the right to use in videos you make and share. Some font licences don't allow this.";

  /// The stronger line for a font whose `fsType` restricts embedding (D-61, owner wording).
  static const String reminderRestricted =
      "This font's licence restricts embedding. Check its licence before you publish videos that use it.";

  /// The font the reminder is about: family and style.
  static String reminderFont(String family, String style) =>
      style.trim().isEmpty || style.trim().toLowerCase() == 'regular' ? family : '$family $style';

  /// Confirms the import.
  static const String import = 'Import';

  /// Cancels the import.
  static const String cancel = 'Cancel';

  /// Not a .ttf/.otf font, or a collection or web font (U16).
  static const String errorUnsupported = "This file isn't a font Danaview can use (.ttf or .otf).";

  /// Larger than 30 MB (U16).
  static const String errorTooLarge = 'Font files up to 30 MB are supported.';

  /// The load check failed (U16).
  static const String errorLoad = "This font couldn't be loaded.";

  /// The library is full.
  static const String errorLibraryFull =
      'You can keep up to $maxLibraryFonts imported fonts. Delete one in Settings › Video editor › Fonts, then try again.';

  /// The picker failed to open.
  static const String errorPicker = "The file picker couldn't open. Try again.";

  /// The picked file could not be read or stored.
  static const String errorRead = "This file couldn't be read. Try again, or pick another copy.";

  /// The copy for an import refused for [reason] (with the inspector's [sfnt] error, if any).
  static String importError(FontImportFailure reason, [SfntError? sfnt]) => switch (reason) {
        FontImportFailure.unsupportedType => errorUnsupported,
        FontImportFailure.tooLarge => errorTooLarge,
        FontImportFailure.loadFailed => errorLoad,
        FontImportFailure.libraryFull => errorLibraryFull,
        FontImportFailure.invalidFont => sfnt == null ? errorLoad : inspectorError(sfnt.code),
      };

  /// The copy for an inspector rejection (every [SfntErrorCode] maps to one of the U16 lines).
  static String inspectorError(SfntErrorCode code) => switch (code) {
        SfntErrorCode.tooLarge => errorTooLarge,
        SfntErrorCode.fontCollection ||
        SfntErrorCode.woff ||
        SfntErrorCode.woff2 ||
        SfntErrorCode.notSfnt ||
        SfntErrorCode.noUnicodeCmap =>
          errorUnsupported,
        SfntErrorCode.truncated ||
        SfntErrorCode.badTableDirectory ||
        SfntErrorCode.badChecksum ||
        SfntErrorCode.missingTable ||
        SfntErrorCode.badTable ||
        SfntErrorCode.missingFamilyName =>
          errorLoad,
      };

  /// The done toast.
  static String imported(String name) => '$name imported';

  /// The file was already in the library.
  static String alreadyImported(String name) => '$name is already in your fonts';

  // ---- Missing fonts (U19, D-61) --------------------------------------------------------------

  /// The banner: "1 font used in this project is missing".
  static String missingBanner(int count) =>
      count == 1 ? '1 font used in this project is missing' : '$count fonts used in this project are missing';

  /// The banner's second line.
  static String missingHint(int count) =>
      count == 1 ? 'Captions using it show in the app’s default font until you import it again.' : 'Captions using them show in the app’s default font until you import them again.';

  /// Semantics label of the banner.
  static String missingSemantics(int count) => '${missingBanner(count)}. ${missingHint(count)}';

  /// Hides the banner for this session.
  static const String dismissMissing = 'Hide this notice';

  /// A missing font was re-linked.
  static String relinked(String name) => '$name is back. Captions using it show in it again.';

  /// The imported font is not one of the missing ones.
  static const String notTheMissingFont = "That isn't the missing font. It was added to your fonts.";

  // ---- Settings › Video editor › Fonts --------------------------------------------------------

  /// Section header.
  static const String section = 'Fonts';

  /// The title of the section's card.
  static const String settingsTitle = 'Imported fonts';

  /// The description of the section's card.
  static const String settingsDescription =
      'Fonts you import work in every project. Deleting one makes captions that use it show in the app’s default font.';

  /// How many fonts the library holds.
  static String librarySummary(int count) => count == 1 ? '1 of $maxLibraryFonts fonts' : '$count of $maxLibraryFonts fonts';

  /// No imported fonts yet.
  static const String settingsEmpty = 'No imported fonts yet. Import a .ttf or .otf font to use it in captions and titles.';

  /// The library could not be read.
  static const String settingsError = "Your fonts couldn't be read. Try again later.";

  /// How many projects use a font.
  static String usedIn(int count) => switch (count) {
        0 => 'Not used in any project',
        1 => 'Used in 1 project',
        _ => 'Used in $count projects',
      };

  /// The detail line of a font: style, format, size and usage.
  static String fontDetail({required String style, required String format, required int sizeBytes, required int? usage}) {
    final parts = [
      if (style.trim().isNotEmpty) style.trim(),
      format.toUpperCase(),
      fileSize(sizeBytes),
      if (usage != null) usedIn(usage),
    ];
    return parts.join(' · ');
  }

  /// A file size ("61 KB", "1.2 MB").
  static String fileSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).ceil()} KB';
    final mb = bytes / (1024 * 1024);
    return '${mb < 10 ? mb.toStringAsFixed(1) : mb.round()} MB';
  }

  /// Rename button and dialog.
  static const String rename = 'Rename';

  /// Title of the rename dialog.
  static const String renameTitle = 'Rename font';

  /// Hint of the rename field.
  static const String renameHint = 'Font name';

  /// The rename dialog's validation message.
  static const String renameInvalid = 'Use 1 to $maxFontDisplayNameLength characters.';

  /// Semantics label of the rename button of [name].
  static String renameFont(String name) => 'Rename $name';

  /// Delete button.
  static const String delete = 'Delete';

  /// Semantics label of the delete button of [name].
  static String deleteFont(String name) => 'Delete $name';

  /// Title of the delete confirmation.
  static String deleteTitle(String name) => 'Delete $name?';

  /// The delete confirmation (U16): "Used in 2 projects. Captions using it will show in the app’s default font."
  static String deleteMessage(int usage) =>
      usage == 0 ? 'No project uses it. You can import it again later.' : '${usedIn(usage)}. Captions using it will show in the app’s default font.';

  /// Toast after a delete.
  static String deleted(String name) => '$name deleted';

  /// Toast after a failed rename or delete.
  static const String changeFailed = "That change couldn't be saved. Try again.";
}
