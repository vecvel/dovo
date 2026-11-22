// OWNER: UX-30
// EXTENDED: AIS-22 (FontCatalog v2: entries with category, scripts, weights and source; the
// bundled Noto families of D-60; fallbackChain(); fontsVersion; AI_STUDIO_PLAN AIS-22)
// EXTENDED: AIS-25 (fontCatalogProvider adds the registered imported fonts: libraryFontCatalog)
//
// FontCatalog (ARCH §17.8, D-30): stable content-font ids -> family names, the families the font
// picker offers, search, and the FontResolver API-04's TextLayoutEngine takes (preview overlay,
// handles and export sprites resolve ids through it, so they agree).
//
// * Ids are the ones of package:danaview_editor_fonts (`figtree`, `inter`, `playfair`, …,
//   `noto-sans-arabic`, …) plus imported fonts (`usr_<16 hex>`, D-61). An unknown id, an empty id,
//   a family that is not in the bundle, or an imported id the catalog does not hold resolves to
//   the bundled Figtree, as API-04 requires ("unknown -> Figtree").
// * Resolved names are package-qualified (`packages/danaview_editor_fonts/Inter`), so content
//   Figtree never depends on the UI kit's chrome font.
// * The v1 picker (UX-30) lists [FontCatalog.available]: the bundled curated families only, as in
//   1.1, whatever the flags. Search matches the display name, the id and the category, ignoring
//   case, spaces, hyphens and underscores. The bundled Noto families are listed only by picker v2
//   (AIS-25, behind the rich-subtitles flag) through [FontCatalog.pickerFamilies]; they resolve by
//   id everywhere ([FontCatalog.isAvailable], [FontCatalog.resolve], [FontCatalog.entries] and the
//   fallback chain).
//
// v2 (AIS-22, D-60):
// * [FontCatalog.entries] describe every font the catalog knows: id, Flutter family, display
//   name, category, scripts (from the generated table of danaview_editor_fonts, the same rule as
//   AIS-23's sfnt inspector), weights and the source (`bundled | imported | system`).
// * [FontCatalog.fallbackChain] is the bundled chain of D-56/D-60: Inter, then Noto Sans Arabic,
//   Hebrew, Devanagari, Bengali, Gurmukhi, Gujarati, Tamil, Telugu, Kannada, Malayalam, Sinhala
//   and Thai; the system fallback follows (CJK, emoji). [FontCatalog.textLayoutEngine] builds API-04's
//   `TextLayoutEngine` with the resolver and that chain as `fallbackFamilies`; the preview engine
//   provider (`previewTextEngineProvider`, UX-19) and the export sprites (`ExportEnvironment`,
//   UX-39) use it, so Arabic or Devanagari text in a Figtree cue draws with the bundled Noto, the
//   same in preview and export and on every device.
// * [FontCatalog.fontsVersion] is the version of the bundled set and chain that sprite keys carry;
//   it equals AIS-14's `contentFontsVersion` (2).
// * Imported fonts (D-61): AIS-25's font loader registers each imported font's bytes under
//   [FontCatalog.importedFamilyOf] (`ui.loadFontFromList(bytes, fontFamily: …)`) and builds the
//   catalog with [FontCatalog.withImported]; the resolver then returns that family.
//
// Wiring (FIX-FONTS): `previewTextEngineProvider` (UX-19) and `exportEnvironmentProvider`'s sprite
// engine (UX-39) build their engine with [FontCatalog.textLayoutEngine] of <fontCatalogProvider>,
// so the preview overlay, the handles and export sprites resolve ids through this one catalog.
// [fontCatalogProvider] also supplies the catalog to the text panel (tests override it).
// Bold: Flutter applies the `wght` axis of a variable font for `FontWeight.w700` (checked on
// Flutter 3.44: identical ink to `FontVariation('wght', 700)`), so no explicit variation is needed.
// Licences: the app's Settings > About > Open-source licences screen (FIX-LICENSES) calls
// `registerContentFontLicenses()` from the router, so the OFL text of every bundled curated family
// is listed there; the Noto entries are registered by AIS-37. The package barrel exports it.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/formats.dart' show FontScript;
import 'package:danaview_editor_core/plan.dart' show contentFontsVersion;
import 'package:danaview_editor_core/store.dart' show LibraryFont;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show FontResolver, TextLayoutEngine;
import 'package:danaview_editor_fonts/danaview_editor_fonts.dart';

import 'font_library_controller.dart' show libraryFontCatalog;

export 'package:danaview_editor_fonts/danaview_editor_fonts.dart'
    show
        ContentFontCategory,
        ContentFontFamily,
        contentFallbackFamilyIds,
        contentFontFamilies,
        defaultContentFontId,
        notoFontFamilies,
        registerContentFontLicenses;

/// The content-font catalog of the editor (the text panel and font picker read it; tests and
/// INT-02 may override it). AIS-25: the bundled catalog plus the imported fonts that are registered
/// ([libraryFontCatalog]; just the bundled catalog while the library is unavailable).
final Provider<FontCatalog> fontCatalogProvider = Provider<FontCatalog>(libraryFontCatalog);

/// Where a catalog font comes from (AIS-22).
enum FontSource {
  /// Shipped in package:danaview_editor_fonts.
  bundled,

  /// Imported by the user into the font library (D-61).
  imported,

  /// A font of the operating system (named by its family, not shipped).
  system,
}

/// One font the catalog knows (FontCatalog v2, AIS-22).
@immutable
final class FontCatalogEntry {
  /// Creates an entry.
  const FontCatalogEntry({
    required this.id,
    required this.family,
    required this.displayName,
    required this.source,
    this.category,
    this.scripts = const {},
    this.weights = const [400],
    this.hasItalic = false,
  });

  /// The entry of a bundled family.
  factory FontCatalogEntry.bundled(ContentFontFamily f) => FontCatalogEntry(
        id: f.id,
        family: f.packagedFamily,
        displayName: f.family,
        source: FontSource.bundled,
        category: f.category,
        scripts: scriptsByName(f.scripts),
        weights: List.unmodifiable(f.weights),
        hasItalic: f.hasItalic,
      );

  /// The entry of an imported library font (D-61); its family is [FontCatalog.importedFamilyOf].
  factory FontCatalogEntry.imported(LibraryFont font) => FontCatalogEntry(
        id: font.id,
        family: FontCatalog.importedFamilyOf(font.id),
        displayName: font.displayName,
        source: FontSource.imported,
        scripts: font.info.scripts,
        weights: [font.info.weightClass],
        hasItalic: font.info.italic,
      );

  /// Stable id stored in projects.
  final String id;

  /// The Flutter font family this entry resolves to (package-qualified for bundled families).
  final String family;

  /// The name shown in the font picker.
  final String displayName;

  /// Where the font comes from.
  final FontSource source;

  /// The look of a bundled family; null for imported and system fonts.
  final ContentFontCategory? category;

  /// The scripts the font supports.
  final Set<FontScript> scripts;

  /// The upright weights the font has (others are matched or synthesized by the engine).
  final List<int> weights;

  /// Whether the font has an italic style (otherwise italic is synthesized).
  final bool hasItalic;

  /// [FontScript]s by their names (unknown names are skipped).
  static Set<FontScript> scriptsByName(Iterable<String> names) => {
        for (final n in names) ...FontScript.values.where((s) => s.name == n),
      };

  @override
  bool operator ==(Object other) =>
      other is FontCatalogEntry &&
      other.id == id &&
      other.family == family &&
      other.displayName == displayName &&
      other.source == source &&
      other.category == category &&
      setEquals(other.scripts, scripts) &&
      listEquals(other.weights, weights) &&
      other.hasItalic == hasItalic;

  @override
  int get hashCode =>
      Object.hash(id, family, displayName, source, category, Object.hashAllUnordered(scripts), Object.hashAll(weights), hasItalic);

  @override
  String toString() => 'FontCatalogEntry($id, ${source.name})';
}

/// Content-font ids -> families (ARCH §17.8; v2: AIS-22).
final class FontCatalog {
  /// A catalog over the curated [families] and the Noto [noto] families; [bundled] is the set of
  /// ids whose files are bundled. [imported] are the user's imported fonts and [system] named
  /// system families (both empty by default).
  FontCatalog({
    List<ContentFontFamily>? families,
    List<ContentFontFamily>? noto,
    Set<String>? bundled,
    List<FontCatalogEntry> imported = const [],
    List<FontCatalogEntry> system = const [],
  })  : families = List.unmodifiable(families ?? contentFontFamilies),
        noto = List.unmodifiable(noto ?? notoFontFamilies),
        _bundled = bundled ?? bundledContentFontIds,
        imported = List.unmodifiable([
          for (final e in imported)
            if (e.source == FontSource.imported) e,
        ]),
        system = List.unmodifiable([
          for (final e in system)
            if (e.source == FontSource.system) e,
        ]) {
    assert(this.families.any((f) => f.id == defaultContentFontId), 'the catalog needs the default family');
  }

  /// The catalog of the app (the curated set, the Noto families and the bundle).
  static final FontCatalog instance = FontCatalog();

  /// The version of the bundled set and fallback chain that export sprite keys carry (equals
  /// AIS-14's `contentFontsVersion`). Bump both together when the bundle or chain changes.
  static const int fontsVersion = contentFontsVersion;

  /// The family an imported font's bytes are registered under (`ui.loadFontFromList`, AIS-25).
  static String importedFamilyOf(String id) => 'danaview_imported_$id';

  /// Every curated family, in picker order.
  final List<ContentFontFamily> families;

  /// The Noto script families of D-60, in catalog order.
  final List<ContentFontFamily> noto;

  /// The user's imported fonts (D-61), in library order.
  final List<FontCatalogEntry> imported;

  /// Named system families (not shipped; never in the fallback chain, which ends in the system
  /// fallback anyway).
  final List<FontCatalogEntry> system;

  final Set<String> _bundled;

  /// This catalog with [fonts] as its imported fonts (AIS-25 rebuilds it when the library changes).
  FontCatalog withImported(Iterable<LibraryFont> fonts) => FontCatalog(
        families: families,
        noto: noto,
        bundled: _bundled,
        imported: [for (final f in fonts) FontCatalogEntry.imported(f)],
        system: system,
      );

  /// Every font of the catalog: the bundled curated families, the bundled Noto families, the
  /// imported fonts, then the system ones.
  List<FontCatalogEntry> get entries => [
        for (final f in [...families, ...noto])
          if (_bundled.contains(f.id)) FontCatalogEntry.bundled(f),
        ...imported,
        ...system,
      ];

  /// The entry of [id], or null when the catalog has no font with that id.
  FontCatalogEntry? entry(String id) {
    for (final e in entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// The entries supporting [script].
  List<FontCatalogEntry> entriesFor(FontScript script) => [
        for (final e in entries)
          if (e.scripts.contains(script)) e,
      ];

  /// The families the v1 picker (UX-30) offers: the bundled curated families, in picker order. The
  /// Noto families are not among them (picker v2 lists them, [pickerFamilies]).
  List<ContentFontFamily> get available => [
        for (final f in families)
          if (_bundled.contains(f.id)) f,
      ];

  /// The bundled families picker v2 (AIS-25) offers: the curated ones, then the Noto ones.
  List<ContentFontFamily> get pickerFamilies => [
        for (final f in [...families, ...noto])
          if (isAvailable(f.id)) f,
      ];

  /// Whether [id] names a bundled family (curated or Noto; what [resolve] renders as itself).
  bool isAvailable(String id) => _bundled.contains(id) && (families.any((f) => f.id == id) || noto.any((f) => f.id == id));

  /// The bundled family of [id] (curated or Noto), or null when [id] is not one of them.
  ContentFontFamily? byId(String id) {
    for (final f in families) {
      if (f.id == id) return f;
    }
    for (final f in noto) {
      if (f.id == id) return f;
    }
    return null;
  }

  /// The default family (Figtree).
  ContentFontFamily get fallback => byId(defaultContentFontId)!;

  /// The family [id] renders with: itself when bundled, else Figtree.
  ContentFontFamily familyFor(String id) {
    final f = byId(id);
    return f != null && isAvailable(f.id) ? f : fallback;
  }

  FontCatalogEntry? _importedOrSystem(String id) {
    for (final e in imported) {
      if (e.id == id) return e;
    }
    for (final e in system) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// The Flutter font family of [id] (package-qualified for bundled families, the registered
  /// family for imported ones); unknown -> Figtree. A [FontResolver].
  String resolve(String fontId) => _importedOrSystem(fontId)?.family ?? familyFor(fontId).packagedFamily;

  /// [resolve] as a [FontResolver] for API-04's TextLayoutEngine.
  FontResolver get resolver => resolve;

  /// The bundled fallback chain (D-56, D-60): the families of [contentFallbackFamilyIds] that are
  /// bundled, in that order. Injected as `TextLayoutEngine.fallbackFamilies`, ahead of the system
  /// fallback.
  List<String> fallbackChain() => [
        for (final id in contentFallbackFamilyIds)
          if (isAvailable(id)) byId(id)!.packagedFamily,
      ];

  /// API-04's text layout engine over this catalog: [resolve] as the font resolver and
  /// [fallbackChain] as `fallbackFamilies` (the preview engine provider and export sprites).
  TextLayoutEngine textLayoutEngine({int cacheSize = 512}) =>
      TextLayoutEngine(fontResolver: resolve, fallbackFamilies: fallbackChain(), cacheSize: cacheSize);

  /// Display name of [id] ("Playfair Display", an imported font's name); an unknown id shows as
  /// Figtree's name.
  String displayName(String id) => _importedOrSystem(id)?.displayName ?? familyFor(id).family;

  /// The [available] families (the v1 picker's) matching [query] (all of them for a blank query).
  List<ContentFontFamily> search(String query) {
    final q = normalize(query);
    if (q.isEmpty) return available;
    return [
      for (final f in available)
        if (normalize(f.family).contains(q) || normalize(f.id).contains(q) || normalize(f.category.name).contains(q)) f,
    ];
  }

  /// Lowercase, no spaces/hyphens/underscores (so "playfair d", "Playfair-Display" match).
  static String normalize(String s) => s.toLowerCase().replaceAll(RegExp(r'[\s\-_]+'), '');
}
