// OWNER: AIS-25
//
// The editor side of the imported-font library (AI_STUDIO_PLAN D-61, U16, U19; AIS-25):
//
// * [FontLibraryController] (app level, [fontLibraryControllerProvider]) lists the library
//   (`FontLibraryStore`, AIS-23), inspects and imports picked files (the load check registers the
//   bytes through [FontLoader], so a new font is usable at once), renames, deletes and counts usage.
//   Its state carries which fonts are registered with the engine.
// * The store is `fontLibraryProvider` (EditorBootstrap overrides it, AIS-37). Until that wiring
//   lands, a wired editor runtime gets a `FileFontLibraryStore` over its roots; with neither (an
//   unconfigured editor, most tests) or with fonts v2 off, the library is unavailable: no imported
//   fonts, no import, no banner, and the catalog is the bundled one.
// * Fonts v2 ships with the rich subtitles of slice S5 and is behind its flag
//   (`DOVO_AUTO_CAPTIONS`, [fontsV2Enabled]).
// * [libraryFontCatalog] is what `fontCatalogProvider` returns: the bundled catalog plus the
//   imported fonts that are registered, so the preview overlay, the handles, the picker and export
//   sprites resolve an imported id to its family once it is loaded, and to Figtree before that or
//   when the font is missing (D-61). The catalog fonts that are ready (shipped, or downloaded,
//   ContentFontStore) resolve to themselves the same way.
// * [projectFontsProvider] lists the imported fonts the open project uses (the same walk as
//   `refs.json`), asks the loader for them when the editor opens, and reports the missing ones
//   (not in the library, or failed to load) for the missing-font banner.
// * Favourites and recent fonts are preferences: `editor.fonts.favourites` and
//   `editor.fonts.recent` (JSON lists of font ids, [FontPicks]).
//
// Privacy (rule 30): font names, file names and paths are never logged.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_video/core/formats.dart' show FontScript;
import 'package:dovo_video/core/model.dart' show EditProject;
import 'package:dovo_video/core/store.dart';
import 'package:dovo_render/fonts.dart' show bundledContentFontIds;
import 'package:dovo_render/plan.dart';

import '../../app/editor_availability.dart' show EditorFlags;
import '../../app/editor_bootstrap.dart' show editorRuntimeProvider;
import '../../app/editor_prefs.dart';
import '../../app/editor_providers.dart';
import 'content_font_store.dart' show contentFontReadyIdsProvider;
import 'font_catalog.dart';
import 'font_loader.dart';

/// Whether fonts v2 (import, favourites, recent, the missing-font banner) is on: it ships with the
/// rich subtitles of slice S5 behind `DOVO_AUTO_CAPTIONS`.
bool get fontsV2Enabled => EditorFlags.autoCaptionsEnabled;

// =================================================================================================
// Picker lists and script filters
// =================================================================================================

/// The font picker's tabs (U16).
enum FontPickerTab {
  /// Every font.
  all,

  /// Starred fonts.
  favourites,

  /// Recently picked fonts.
  recent,

  /// Imported fonts.
  imported,
}

/// The font picker's script chips (U16).
enum FontScriptFilter {
  /// Latin.
  latin({FontScript.latin}),

  /// Greek.
  greek({FontScript.greek}),

  /// Cyrillic.
  cyrillic({FontScript.cyrillic}),

  /// Arabic.
  arabic({FontScript.arabic}),

  /// Hebrew.
  hebrew({FontScript.hebrew}),

  /// Devanagari.
  devanagari({FontScript.devanagari}),

  /// Bengali.
  bengali({FontScript.bengali}),

  /// Gurmukhi.
  gurmukhi({FontScript.gurmukhi}),

  /// Gujarati.
  gujarati({FontScript.gujarati}),

  /// Tamil.
  tamil({FontScript.tamil}),

  /// Telugu.
  telugu({FontScript.telugu}),

  /// Kannada.
  kannada({FontScript.kannada}),

  /// Malayalam.
  malayalam({FontScript.malayalam}),

  /// Sinhala.
  sinhala({FontScript.sinhala}),

  /// Thai.
  thai({FontScript.thai}),

  /// Chinese, Japanese and Korean: the system fonts draw them (D-60) unless a CJK font is imported.
  cjk({FontScript.han, FontScript.kana, FontScript.hangul});

  const FontScriptFilter(this.scripts);

  /// The scripts this chip matches (any of them).
  final Set<FontScript> scripts;

  /// Whether a font supporting [fontScripts] matches.
  bool matches(Set<FontScript> fontScripts) => fontScripts.any(scripts.contains);

  /// The chips matching [fontScripts], in chip order.
  static List<FontScriptFilter> of(Set<FontScript> fontScripts) => [
        for (final f in values)
          if (f.matches(fontScripts)) f,
      ];
}

// =================================================================================================
// Favourites and recent (preferences)
// =================================================================================================

/// The preference keys of fonts v2.
abstract final class FontPrefKeys {
  /// Starred font ids (JSON list, most recently starred last).
  static const String favourites = 'editor.fonts.favourites';

  /// Recently picked font ids (JSON list, most recent first).
  static const String recent = 'editor.fonts.recent';
}

/// Favourite and recent fonts over [prefs] (`editor.fonts.*`).
final class FontPicks {
  /// Wraps [prefs].
  const FontPicks(this.prefs);

  /// Most recent fonts kept.
  static const int maxRecent = 12;

  /// Most favourites kept.
  static const int maxFavourites = 100;

  /// The preferences.
  final EditorPrefs prefs;

  /// Starred font ids.
  List<String> get favourites => _list(FontPrefKeys.favourites);

  /// Recently picked font ids, most recent first.
  List<String> get recent => _list(FontPrefKeys.recent);

  /// Whether [id] is starred.
  bool isFavourite(String id) => favourites.contains(id);

  /// Stars or unstars [id].
  Future<void> toggleFavourite(String id) {
    final list = favourites;
    final next = list.contains(id) ? [for (final f in list) if (f != id) f] : [...list, id];
    return _write(FontPrefKeys.favourites, next.length > maxFavourites ? next.sublist(next.length - maxFavourites) : next);
  }

  /// Records a pick of [id].
  Future<void> noteUsed(String id) {
    final next = [id, for (final f in recent) if (f != id) f];
    return _write(FontPrefKeys.recent, next.take(maxRecent).toList());
  }

  /// Drops [id] from both lists (after a delete).
  Future<void> forget(String id) async {
    if (favourites.contains(id)) await _write(FontPrefKeys.favourites, [for (final f in favourites) if (f != id) f]);
    if (recent.contains(id)) await _write(FontPrefKeys.recent, [for (final f in recent) if (f != id) f]);
  }

  List<String> _list(String key) {
    final raw = prefs.readString(key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final j = jsonDecode(raw);
      if (j is! List<Object?>) return const [];
      final seen = <String>{};
      return [
        for (final e in j)
          if (e is String && e.isNotEmpty && e.length <= 64 && seen.add(e)) e,
      ];
    } on FormatException {
      return const [];
    }
  }

  Future<void> _write(String key, List<String> ids) => prefs.writeString(key, ids.isEmpty ? null : jsonEncode(ids));
}

// =================================================================================================
// Library state and controller
// =================================================================================================

/// The library as the editor sees it.
@immutable
final class FontLibraryState {
  /// Creates a state.
  const FontLibraryState({
    this.available = false,
    this.ready = false,
    this.fonts = const [],
    this.loaded = const {},
    this.failed = const {},
    this.loading = const {},
    this.error = false,
  });

  /// The unavailable library (not wired, or fonts v2 off).
  static const FontLibraryState unavailable = FontLibraryState();

  /// Whether a library store is wired (import, manage and the banner work).
  final bool available;

  /// Whether the first listing finished.
  final bool ready;

  /// The imported fonts, in import order.
  final List<LibraryFont> fonts;

  /// Ids registered with the engine.
  final Set<String> loaded;

  /// Ids whose load failed.
  final Set<String> failed;

  /// Ids being loaded.
  final Set<String> loading;

  /// The library could not be listed.
  final bool error;

  /// The font with [id], or null.
  LibraryFont? byId(String id) {
    for (final f in fonts) {
      if (f.id == id) return f;
    }
    return null;
  }

  /// The library fonts that are registered (what the catalog resolves).
  List<LibraryFont> get loadedFonts => [
        for (final f in fonts)
          if (loaded.contains(f.id)) f,
      ];

  /// The load state of [id].
  FontLoadState loadStateOf(String id) => loaded.contains(id)
      ? FontLoadState.loaded
      : failed.contains(id)
          ? FontLoadState.failed
          : loading.contains(id)
              ? FontLoadState.loading
              : FontLoadState.idle;

  /// A copy with the given fields replaced.
  FontLibraryState copyWith({
    bool? ready,
    List<LibraryFont>? fonts,
    Set<String>? loaded,
    Set<String>? failed,
    Set<String>? loading,
    bool? error,
  }) =>
      FontLibraryState(
        available: available,
        ready: ready ?? this.ready,
        fonts: fonts ?? this.fonts,
        loaded: loaded ?? this.loaded,
        failed: failed ?? this.failed,
        loading: loading ?? this.loading,
        error: error ?? this.error,
      );

  @override
  bool operator ==(Object other) =>
      other is FontLibraryState &&
      other.available == available &&
      other.ready == ready &&
      listEquals(other.fonts, fonts) &&
      setEquals(other.loaded, loaded) &&
      setEquals(other.failed, failed) &&
      setEquals(other.loading, loading) &&
      other.error == error;

  @override
  int get hashCode => Object.hash(available, ready, Object.hashAll(fonts), Object.hashAllUnordered(loaded),
      Object.hashAllUnordered(failed), Object.hashAllUnordered(loading), error);
}

/// The library controller (file header).
class FontLibraryController extends Notifier<FontLibraryState> {
  /// Creates a controller over [store] (null: the library is unavailable), registering fonts through
  /// [register].
  FontLibraryController({FontLibraryStore? store, FontBytesRegistrar register = registerFontWithEngine})
      : _overrideStore = store,
        _overrideRegister = register,
        _fromRef = false;

  FontLibraryController._fromRef()
      : _overrideStore = null,
        _overrideRegister = null,
        _fromRef = true;

  final FontLibraryStore? _overrideStore;
  final FontBytesRegistrar? _overrideRegister;
  final bool _fromRef;
  late final FontLibraryStore? _store = _fromRef ? ref.watch(fontLibraryStoreOrNullProvider) : _overrideStore;
  late final FontBytesRegistrar _register =
      _fromRef ? ref.watch(fontRegistrarProvider) : (_overrideRegister ?? registerFontWithEngine);
  FontLoader? _loader;

  @override
  FontLibraryState build() {
    ref.onDispose(_disposeController);
    final s = _store;
    if (s != null && _loader == null) {
      _loader = FontLoader(read: s.readFontBytes, register: _register)..addListener(_syncLoads);
      unawaited(Future.microtask(refresh));
    }
    return s == null ? FontLibraryState.unavailable : const FontLibraryState(available: true);
  }

  /// The store, or null when unavailable.
  FontLibraryStore? get store => _store;

  /// The loader, or null when unavailable.
  FontLoader? get loader => _loader;

  void _syncLoads() {
    final l = _loader;
    if (l == null || !ref.mounted) return;
    final loading = {
      for (final f in state.fonts)
        if (l.stateOf(f.id) == FontLoadState.loading) f.id,
    };
    state = state.copyWith(loaded: l.loaded, failed: l.failed, loading: loading);
  }

  /// Lists the library again.
  Future<void> refresh() async {
    final s = _store;
    if (s == null) return;
    try {
      final fonts = await s.list();
      if (ref.mounted) state = state.copyWith(ready: true, fonts: fonts, error: false);
    } on Object {
      if (ref.mounted) state = state.copyWith(ready: true, error: true);
    }
  }

  /// Waits for the first listing.
  Future<void> get whenReady async {
    if (state.ready || _store == null) return;
    await refresh();
  }

  /// Loads [id] when it is in the library; true when it is registered.
  Future<bool> ensureLoaded(String id) async {
    final l = _loader;
    if (l == null) return false;
    await whenReady;
    if (state.byId(id) == null) return false;
    return l.ensureLoaded(id);
  }

  /// Loads [id] again after a failure (a re-import of the same file); true when registered.
  Future<bool> retryLoad(String id) async {
    final l = _loader;
    if (l == null) return false;
    await whenReady;
    if (state.byId(id) == null) return false;
    return l.retry(id);
  }

  /// Loads every library font of [ids].
  Future<void> loadAll(Iterable<String> ids) async {
    final l = _loader;
    if (l == null) return;
    await whenReady;
    await l.loadAll([
      for (final id in ids)
        if (state.byId(id) != null) id,
    ]);
  }

  /// Inspects a picked file for the rights reminder.
  Future<FontInspectionOutcome> inspect(String path, {String? fileName}) {
    final s = _store;
    if (s == null) throw const StoreFailure(StoreFailureKind.notFound, 'font library');
    return s.inspectFile(path, fileName: fileName);
  }

  /// Imports a picked file. The load check registers the bytes under [expectedId] (the id the
  /// inspection returned), so the font is usable at once; without it the check registers them
  /// under a probe family and the font loads from the library afterwards.
  Future<FontImportOutcome> importFile(String path, {String? fileName, String? expectedId}) async {
    final s = _store;
    final l = _loader;
    if (s == null || l == null) throw const StoreFailure(StoreFailureKind.notFound, 'font library');
    final outcome = await s.importFile(
      path,
      fileName: fileName,
      canLoad: (bytes) => expectedId == null ? _probe(bytes) : l.registerBytes(expectedId, bytes),
    );
    if (outcome is FontImported) {
      await refresh();
      // A duplicate, one whose earlier load failed, or a probe-checked import: (re)load it.
      if (!l.isLoaded(outcome.font.id)) await l.retry(outcome.font.id);
    }
    return outcome;
  }

  Future<bool> _probe(Uint8List bytes) async {
    try {
      await _register(bytes, _probeFamily);
      return true;
    } on Object {
      return false;
    }
  }

  static const String _probeFamily = 'dovo_import_probe';

  /// Renames [id]'s display name.
  Future<LibraryFont> rename(String id, String displayName) async {
    final s = _store;
    if (s == null) throw const StoreFailure(StoreFailureKind.notFound, 'font library');
    final renamed = await s.rename(id, displayName);
    await refresh();
    return renamed;
  }

  /// Deletes [id]; projects using it fall back to Figtree.
  Future<void> delete(String id) async {
    final s = _store;
    if (s == null) return;
    await s.delete(id);
    _loader?.forget(id);
    await refresh();
  }

  /// How many projects use each font.
  Future<Map<String, int>> usage() async {
    final s = _store;
    if (s == null) return const {};
    try {
      return await s.usage();
    } on Object {
      return const {};
    }
  }

  void _disposeController() {
    _loader
      ?..removeListener(_syncLoads)
      ..dispose();
    _loader = null;
  }
}

/// Registers font bytes with the engine (tests override it to count or fail registrations).
final fontRegistrarProvider = Provider<FontBytesRegistrar>((ref) => registerFontWithEngine, name: 'fontRegistrarProvider');

/// The library store when one is wired and fonts v2 is on (file header), else null.
final fontLibraryStoreOrNullProvider = Provider<FontLibraryStore?>((ref) {
  if (!fontsV2Enabled) return null;
  try {
    return ref.watch(fontLibraryProvider);
  } on EditorNotConfiguredError {
    // AIS-37 wires the provider; until then a wired runtime gets a store over its roots.
  } on ProviderException catch (e) {
    if (e.exception is! EditorNotConfiguredError) rethrow;
  }
  final runtime = ref.watch(editorRuntimeProvider);
  if (runtime == null) return null;
  return FileFontLibraryStore(roots: runtime.roots, deleter: OwnedFileDeleter(runtime.roots));
}, name: 'fontLibraryStoreOrNullProvider');

/// The app-level font library controller.
final fontLibraryControllerProvider = NotifierProvider<FontLibraryController, FontLibraryState>(
  FontLibraryController._fromRef,
  name: 'fontLibraryControllerProvider',
);

/// What `fontCatalogProvider` returns: the catalog with the families ready on this device
/// (`contentFontReadyIdsProvider`) plus the registered imported fonts.
FontCatalog libraryFontCatalog(Ref ref) {
  final ready = ref.watch(contentFontReadyIdsProvider);
  final loaded = ref.watch(fontLibraryControllerProvider.select((s) => s.loadedFonts));
  final catalog = setEquals(ready, bundledContentFontIds) ? FontCatalog.instance : FontCatalog(ready: ready);
  return loaded.isEmpty ? catalog : catalog.withImported(loaded);
}

/// Favourites and recent fonts of the editor preferences, or null when they are not wired.
final fontPicksProvider = Provider<FontPicks?>((ref) {
  try {
    return FontPicks(ref.watch(editorPrefsProvider));
  } on EditorNotConfiguredError {
    return null;
  } on ProviderException catch (e) {
    if (e.exception is! EditorNotConfiguredError) rethrow;
    return null;
  }
}, name: 'fontPicksProvider');

// =================================================================================================
// The open project's fonts
// =================================================================================================

/// The imported fonts of an open project.
@immutable
final class ProjectFonts {
  /// Creates the value.
  const ProjectFonts({this.used = const {}, this.missing = const {}});

  /// Imported font ids the project uses.
  final Set<String> used;

  /// Used ids the library does not have, or that failed to load (they render in Figtree).
  final Set<String> missing;

  @override
  bool operator ==(Object other) => other is ProjectFonts && setEquals(other.used, used) && setEquals(other.missing, missing);

  @override
  int get hashCode => Object.hash(Object.hashAllUnordered(used), Object.hashAllUnordered(missing));
}

final Expando<Set<String>> _fontIdsCache = Expando<Set<String>>('importedFontIds');

/// The imported font ids of [project] (memoized per project instance).
Set<String> projectImportedFontIds(EditProject? project) {
  if (project == null) return const {};
  return _fontIdsCache[project] ??= importedFontIdsOf(project);
}

/// The imported fonts of the open project [id]: loads them when the editor opens and reports the
/// missing ones. Empty while the library is unavailable.
final projectFontsProvider = Provider.autoDispose.family<ProjectFonts, ProjectId>((ref, id) {
  final library = ref.watch(fontLibraryControllerProvider);
  if (!library.available || !library.ready || library.error) return const ProjectFonts();
  final key = ref.watch(_projectFontKeyProvider(id));
  if (key.isEmpty) return const ProjectFonts();
  final used = key.split(',').toSet();
  final pending = [
    for (final f in used)
      if (library.byId(f) != null && library.loadStateOf(f) == FontLoadState.idle) f,
  ];
  if (pending.isNotEmpty) {
    final controller = ref.read(fontLibraryControllerProvider.notifier);
    scheduleMicrotask(() => unawaited(controller.loadAll(pending)));
  }
  return ProjectFonts(used: used, missing: {
    for (final f in used)
      if (library.byId(f) == null || library.failed.contains(f)) f,
  });
}, name: 'projectFontsProvider');

/// The sorted, comma-joined imported font ids of project [id] (rebuilds only when the set changes).
final _projectFontKeyProvider = Provider.autoDispose.family<String, ProjectId>((ref, id) {
  final ids = ref.watch(editorControllerProvider(id).select((s) => (projectImportedFontIds(s.project).toList()..sort()).join(',')));
  return ids;
}, name: 'projectFontKeyProvider');
