// OWNER: UX-30
// EXTENDED: AIS-25 (font picker v2: tabs, script chips, favourites, recent, imported fonts, live
// preview of the selection's text, Import font…; AI_STUDIO_PLAN U16, D-61)
// EXTENDED: S5-W (the Noto families of AIS-22 are listed only with the rich-subtitles flag,
// `DOVO_AUTO_CAPTIONS`; with it off the v1 picker lists the ten curated families as in 1.1)
// EXTENDED: AIS-22 (FontCatalog.available is the curated ten for the v1 picker; picker v2 lists
// FontCatalog.pickerFamilies, the curated and the Noto families)
//
// The content-font picker (ux.md §10.8, ARCH §17.8): a search field over the catalog's available
// families and one row per family whose name is drawn *in that family* (content preview, exempt
// from the chrome font rule through EditorContentTextRegion). The category is a Figtree caption
// beside it, so the row also reads in a font the user can't read (Pacifico) and for screen
// readers. Tapping a row reports its id; the selected row shows a check. The list is a Column (ten
// families): the text panel scrolls it.
//
// v2 (AIS-25, U16), shown when fonts v2 is on (`DOVO_AUTO_CAPTIONS`, slice S5) and the picker
// sits under the editor's ProviderScope; otherwise the v1 picker above is unchanged:
//
// * Search; tabs All / Favourites / Recent / Imported (a segmented control: a row of pills that
//   scrolls sideways when narrow); script chips (Latin, Arabic, Hebrew, Devanagari, …, CJK (system)) in one row
//   that scrolls sideways, clipped to the picker. Search, tab and script combine.
// * Rows draw a live preview of [FontPicker.previewText] (the selection's text, or the cue text)
//   in their font, with the catalog's fallback chain like the engine, or the family name when the
//   host passes no text. Below it a Figtree caption (name and kind) and a script badge; a star
//   toggles the favourite (`editor.fonts.favourites`), and a pick is recorded in
//   `editor.fonts.recent`. On wide pickers (≥ 560 px) the rows wrap into a grid.
// * Imported fonts are listed from the library and load lazily, per row: a row asks the loader for
//   its font only once it is laid out in (or near) the viewport of the enclosing scrollable
//   ([FontVisibilityLoad]; the open project's fonts are already loaded, `projectFontsProvider`).
//   Until then its preview draws in Figtree and the caption says "Loading…" (or "Couldn't load").
// * "Import font…" runs the import flow (picker, validation, rights reminder, done toast) and
//   switches to the Imported tab. Empty states per tab; the CJK chip explains that CJK text uses the
//   device's fonts (D-60).
// * [FontPicker.selectionOf] maps a stored font id to the row id to select: imported and catalog
//   ids stay themselves (downloaded or not); anything else selects Figtree.
//
// Downloads (ENGINE_TODO §7.5; v1 and v2): only Figtree ships. A family that is not on the device
// previews in Figtree with "Download · 330 KB" and a download glyph; it downloads once its row is
// laid out in (or near) the viewport ([FontVisibilityLoad]), so opening the picker fetches what the
// user sees. While it downloads the row shows the percentage and a thin progress bar; a failed
// download says so and a tap tries again. Tapping a family that is not ready downloads it first
// (ahead of the others) and selects it once it is ready, unless another font was picked meanwhile.
// Offline, a note above the list says so with Try again; Figtree and the downloaded fonts keep
// working. Without a store (no editor runtime) rows select at once.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_video/core/formats.dart' show FontScript;
import 'package:dovo_video/core/store.dart' show LibraryFont, isImportedFontId;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../app/strings/fonts_strings.dart';
import '../../app/strings/text_strings.dart';
import '../contracts/content_text.dart';
import '../text/content_font_store.dart';
import '../text/font_catalog.dart';
import '../text/font_import_flow.dart' show fontImportAvailable, runFontImport;
import '../text/font_library_controller.dart';
import '../text/font_loader.dart' show FontLoadState;
import '../text/font_visibility_load.dart';

/// Content-font picker; each family previewed in itself (ARCH §17.8).
class FontPicker extends StatefulWidget {
  /// Creates the picker for [selectedId], reporting picks to [onSelected].
  const FontPicker({
    super.key,
    required this.selectedId,
    required this.onSelected,
    this.catalog,
    this.enabled = true,
    this.previewText,
  });

  /// The id of the current font (an unknown id selects nothing).
  final String selectedId;

  /// A family was picked.
  final ValueChanged<String> onSelected;

  /// The catalog (default [FontCatalog.instance]).
  final FontCatalog? catalog;

  /// Whether rows accept taps.
  final bool enabled;

  /// v2: the text the rows preview (the selection's or the cue's text); null previews the family
  /// names.
  final String? previewText;

  /// The key of the row of [id].
  static ValueKey<String> rowKey(String id) => ValueKey<String>('text.font.$id');

  /// The key of the search field.
  static const ValueKey<String> searchKey = ValueKey<String>('text.font.search');

  /// The key of the empty state.
  static const ValueKey<String> emptyKey = ValueKey<String>('text.font.empty');

  /// v2: the key of the tab control.
  static const ValueKey<String> tabsKey = ValueKey<String>('text.font.tabs');

  /// v2: the key of the script chip of [filter] (null: All scripts).
  static ValueKey<String> scriptKey(FontScriptFilter? filter) => ValueKey<String>('text.font.script.${filter?.name ?? 'all'}');

  /// v2: the key of the star of [id].
  static ValueKey<String> favouriteKey(String id) => ValueKey<String>('text.font.star.$id');

  /// v2: the key of the preview text of [id].
  static ValueKey<String> previewKey(String id) => ValueKey<String>('text.font.preview.$id');

  /// v2: the key of the Import font… button.
  static const ValueKey<String> importKey = ValueKey<String>('text.font.import');

  /// The key of the offline note.
  static const ValueKey<String> offlineKey = ValueKey<String>('text.font.offline');

  /// The key of the download progress bar of [id].
  static ValueKey<String> progressKey(String id) => ValueKey<String>('text.font.progress.$id');

  /// The row id to select for the stored [fontId]: imported and catalog ids stay themselves
  /// (downloaded or not), anything else is the default family.
  static String selectionOf(FontCatalog catalog, String fontId) => isImportedFontId(fontId) ? fontId : (catalog.byId(fontId) ?? catalog.fallback).id;

  @override
  State<FontPicker> createState() => _FontPickerState();
}

class _FontPickerState extends State<FontPicker> {
  String _query = '';
  FontPickerTab _tab = FontPickerTab.all;
  FontScriptFilter? _script;

  /// The family a tap is downloading before it is selected.
  String? _pending;

  FontCatalog get _catalog => widget.catalog ?? FontCatalog.instance;

  static bool _hasScope(BuildContext context) {
    try {
      ProviderScope.containerOf(context, listen: false);
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasScope(context)) return _v1(context, null);
    return Consumer(builder: (context, ref, _) {
      final store = ref.watch(contentFontStoreProvider);
      if (fontsV2Enabled) return _v2Scoped(context, ref, store);
      return _withStore(store, () => _v1(context, store));
    });
  }

  /// [build] again whenever [store] changes (download states and progress).
  static Widget _withStore(ContentFontStore? store, Widget Function() build) =>
      store == null ? build() : ListenableBuilder(listenable: store, builder: (context, _) => build());

  // ---- Downloads ------------------------------------------------------------------------------

  /// The download state of the catalog family [id] (ready when the catalog renders it as itself).
  ContentFontStatus _statusOf(String id, ContentFontStore? store) {
    if (_catalog.isAvailable(id)) return ContentFontStatus.ready;
    final status = store?.statusOf(id) ?? ContentFontStatus.notDownloaded;
    // Registered, but the catalog has not rebuilt yet.
    return status.isReady ? ContentFontStatus.downloaded : status;
  }

  /// Whether a visible row of [status] should ask the store for its family.
  static bool _wantsDownload(ContentFontStatus status) => status.state == ContentFontState.notDownloaded || status.state == ContentFontState.downloaded;

  /// Picks the catalog family [id]: at once when it is ready (or there is no store), else after
  /// its download, unless another font was picked meanwhile.
  void _pick(String id, ContentFontStore? store, {void Function(String id)? onUsed}) {
    if (store == null || _catalog.isAvailable(id)) {
      _pending = null;
      onUsed?.call(id);
      widget.onSelected(id);
      return;
    }
    _pending = id;
    unawaited(store.ensureReady(id, priority: true).then((ok) {
      if (!ok || !mounted || _pending != id) return;
      _pending = null;
      onUsed?.call(id);
      widget.onSelected(id);
    }));
  }

  /// The offline note with Try again (null unless a download failed for lack of a connection).
  Widget? _offlineNote(ContentFontStore? store, List<ContentFontFamily> families) {
    if (store == null || !store.offline) return null;
    return Padding(
      key: FontPicker.offlineKey,
      padding: const EdgeInsets.only(bottom: DovoSpacing.xs),
      child: Semantics(
        container: true,
        liveRegion: true,
        child: Row(
          children: [
            const DovoIcon(DovoIcons.cloudOff, size: 18, color: DovoColors.textSecondary),
            const SizedBox(width: DovoSpacing.sm),
            Expanded(
              child: Text(
                TextStrings.fontsOffline,
                style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary),
              ),
            ),
            DovoButton.text(
              label: TextStrings.fontsTryAgain,
              size: DovoButtonSize.sm,
              onPressed: widget.enabled
                  ? () {
                      for (final f in families) {
                        if (store.statusOf(f.id).state == ContentFontState.failed) unawaited(store.ensureReady(f.id));
                      }
                    }
                  : null,
            ),
          ],
        ),
      ),
    );
  }

  Widget _v2Scoped(BuildContext context, WidgetRef ref, ContentFontStore? store) {
    final library = ref.watch(fontLibraryControllerProvider);
    final picks = ref.watch(fontPicksProvider);
    final canImport = fontImportAvailable(ref);
    final controller = ref.read(fontLibraryControllerProvider.notifier);
    Widget body(FontPicks? picks) => _withStore(
          store,
          () => _v2(
            context,
            _V2Data(
              library: library,
              favourites: picks?.favourites ?? const [],
              recent: picks?.recent ?? const [],
              onToggleFavourite: picks == null ? null : (id) => unawaited(picks.toggleFavourite(id)),
              onUsed: picks == null ? null : (id) => unawaited(picks.noteUsed(id)),
              onImport: canImport ? () => runFontImport(context, ref) : null,
              ensureLoaded: (id) => unawaited(controller.ensureLoaded(id)),
              store: store,
            ),
          ),
        );
    if (picks == null) return body(null);
    return ListenableBuilder(listenable: picks.prefs, builder: (context, _) => body(picks));
  }

  // ---- v1 (UX-30) -----------------------------------------------------------------------------

  Widget _v1(BuildContext context, ContentFontStore? store) {
    final matches = [for (final f in _catalog.search(_query)) if (fontsV2Enabled || !f.isNoto) f]; // EXTENDED: S5-W
    final offline = _offlineNote(store, matches);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoSearchField(
          key: FontPicker.searchKey,
          hint: TextStrings.searchFonts,
          semanticLabel: TextStrings.searchFonts,
          debounce: Duration.zero,
          onChanged: (q) => setState(() => _query = q),
        ),
        const SizedBox(height: DovoSpacing.sm),
        if (offline != null) offline,
        if (matches.isEmpty)
          Padding(
            key: FontPicker.emptyKey,
            padding: const EdgeInsets.symmetric(vertical: DovoSpacing.md),
            child: Text(
              TextStrings.noFonts(_query.trim()),
              style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary),
            ),
          ),
        for (final f in matches)
          FontVisibilityLoad(
            key: FontPicker.rowKey(f.id),
            active: store != null && _wantsDownload(_statusOf(f.id, store)),
            onVisible: () => unawaited(store?.ensureReady(f.id)),
            child: _FontRow(
              family: f,
              status: _statusOf(f.id, store),
              placeholderFamily: _catalog.fallback.packagedFamily,
              selected: f.id == widget.selectedId,
              enabled: widget.enabled,
              onTap: () => _pick(f.id, store),
            ),
          ),
      ],
    );
  }

  // ---- v2 (AIS-25) ----------------------------------------------------------------------------

  List<_PickerFont> _allFonts(FontLibraryState library, ContentFontStore? store) => [
        for (final f in _catalog.pickerFamilies) _PickerFont.catalog(f, _statusOf(f.id, store)), // EXTENDED: AIS-22 (curated + Noto)
        for (final f in library.fonts) _PickerFont.imported(f, library.loadStateOf(f.id)),
      ];

  List<_PickerFont> _tabFonts(List<_PickerFont> all, _V2Data data) {
    _PickerFont? byId(String id) {
      for (final f in all) {
        if (f.id == id) return f;
      }
      return null;
    }

    return switch (_tab) {
      FontPickerTab.all => all,
      FontPickerTab.favourites => [for (final id in data.favourites) ...?_single(byId(id))],
      FontPickerTab.recent => [for (final id in data.recent) ...?_single(byId(id))],
      FontPickerTab.imported => [for (final f in all) if (f.imported) f],
    };
  }

  static List<_PickerFont>? _single(_PickerFont? f) => f == null ? null : [f];

  bool _matchesQuery(_PickerFont f, String q) =>
      q.isEmpty || FontCatalog.normalize(f.name).contains(q) || FontCatalog.normalize(f.id).contains(q) || FontCatalog.normalize(f.kind).contains(q);

  String _emptyText(_V2Data data) {
    final q = _query.trim();
    if (_script == FontScriptFilter.cjk) return FontsStrings.cjkNote;
    if (q.isNotEmpty) return TextStrings.noFonts(q);
    if (_script case final s?) return FontsStrings.emptyScript(s);
    return switch (_tab) {
      FontPickerTab.all => TextStrings.noFonts(q),
      FontPickerTab.favourites => FontsStrings.emptyFavourites,
      FontPickerTab.recent => FontsStrings.emptyRecent,
      FontPickerTab.imported => data.onImport == null ? FontsStrings.emptyImportedNoImport : FontsStrings.emptyImported,
    };
  }

  Future<void> _import(_V2Data data) async {
    final font = await data.onImport?.call();
    if (font != null && mounted) {
      setState(() {
        _tab = FontPickerTab.imported;
        _script = null;
      });
    }
  }

  Widget _v2(BuildContext context, _V2Data data) {
    final all = _allFonts(data.library, data.store);
    final store = data.store;
    final q = FontCatalog.normalize(_query);
    final script = _script;
    final matches = [
      for (final f in _tabFonts(all, data))
        if ((script == null || script.matches(f.scripts)) && _matchesQuery(f, q)) f,
    ];
    final chips = [
      for (final s in FontScriptFilter.values)
        if (s == FontScriptFilter.cjk || s == script || all.any((f) => s.matches(f.scripts))) s,
    ];
    final favourites = data.favourites.toSet();
    final preview = _previewOf(widget.previewText);
    final offline = _offlineNote(store, _catalog.pickerFamilies);

    final search = DovoSearchField(
      key: FontPicker.searchKey,
      hint: TextStrings.searchFonts,
      semanticLabel: TextStrings.searchFonts,
      debounce: Duration.zero,
      onChanged: (v) => setState(() => _query = v),
    );
    final importButton = data.onImport == null
        ? null
        : DovoButton.secondary(
            key: FontPicker.importKey,
            label: FontsStrings.importFont,
            icon: DovoIcons.import,
            size: DovoButtonSize.field,
            onPressed: widget.enabled ? () => unawaited(_import(data)) : null,
          );

    // Lazy loading: an imported font loads, and a catalog family downloads, when its row reaches the
    // viewport (file header).
    Widget row(_PickerFont f) => FontVisibilityLoad(
          key: FontPicker.rowKey(f.id),
          active: f.imported ? f.loadState == FontLoadState.idle : store != null && _wantsDownload(f.download),
          onVisible: () => f.imported ? data.ensureLoaded(f.id) : unawaited(store?.ensureReady(f.id)),
          child: _FontRowV2(
            font: f,
            placeholderFamily: _catalog.fallback.packagedFamily,
            preview: preview,
            selected: f.id == widget.selectedId,
            favourite: favourites.contains(f.id),
            enabled: widget.enabled,
            onTap: () {
              if (!f.imported) return _pick(f.id, store, onUsed: data.onUsed);
              _pending = null;
              data.ensureLoaded(f.id);
              data.onUsed?.call(f.id);
              widget.onSelected(f.id);
            },
            onToggleFavourite: data.onToggleFavourite == null ? null : () => data.onToggleFavourite!(f.id),
          ),
        );

    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final columns = width >= 900 ? 3 : (width >= 560 ? 2 : 1);
      const gap = DovoSpacing.xs;
      final cell = columns == 1 ? width : (width - gap * (columns - 1)) / columns;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (importButton != null && width >= 420)
            Row(children: [Expanded(child: search), const SizedBox(width: DovoSpacing.sm), importButton])
          else ...[
            search,
            if (importButton != null) ...[
              const SizedBox(height: DovoSpacing.sm),
              Align(alignment: AlignmentDirectional.centerStart, child: importButton),
            ],
          ],
          const SizedBox(height: DovoSpacing.sm),
          Semantics(
            container: true,
            label: FontsStrings.tabs,
            child: DovoSegmentedControl<FontPickerTab>(
              key: FontPicker.tabsKey,
              value: _tab,
              enabled: widget.enabled,
              options: [for (final t in FontPickerTab.values) DovoOption(value: t, label: FontsStrings.tab(t))],
              onChanged: (t) => setState(() => _tab = t),
            ),
          ),
          const SizedBox(height: DovoSpacing.xs),
          Semantics(
            container: true,
            label: FontsStrings.scripts,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.hardEdge,
              child: Row(
                children: [
                  for (final s in <FontScriptFilter?>[null, ...chips]) ...[
                    if (s != null) const SizedBox(width: DovoSpacing.xs),
                    DovoChoiceChip(
                      key: FontPicker.scriptKey(s),
                      label: s == null ? FontsStrings.allScripts : FontsStrings.script(s),
                      selected: _script == s,
                      enabled: widget.enabled,
                      onTap: () => setState(() => _script = s),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: DovoSpacing.xs),
          if (offline != null) offline,
          if (matches.isEmpty)
            Padding(
              key: FontPicker.emptyKey,
              padding: const EdgeInsets.symmetric(vertical: DovoSpacing.md, horizontal: DovoSpacing.xs),
              child: Text(
                _emptyText(data),
                style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: DovoColors.textSecondary),
              ),
            )
          else if (columns == 1)
            for (final f in matches) row(f)
          else
            Wrap(
              spacing: gap,
              children: [for (final f in matches) SizedBox(width: cell, child: row(f))],
            ),
        ],
      );
    });
  }

  /// The preview text: one line, at most 40 characters; null when blank.
  static String? _previewOf(String? text) {
    if (text == null) return null;
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isEmpty) return null;
    final chars = line.runes.toList();
    return chars.length <= 40 ? line : '${String.fromCharCodes(chars.take(40)).trimRight()}…';
  }
}

/// What the v2 picker reads from the providers.
final class _V2Data {
  const _V2Data({
    required this.library,
    required this.favourites,
    required this.recent,
    required this.onToggleFavourite,
    required this.onUsed,
    required this.onImport,
    required this.ensureLoaded,
    required this.store,
  });

  final FontLibraryState library;
  final List<String> favourites;
  final List<String> recent;
  final void Function(String id)? onToggleFavourite;
  final void Function(String id)? onUsed;
  final Future<LibraryFont?> Function()? onImport;
  final void Function(String id) ensureLoaded;
  final ContentFontStore? store;
}

/// One font of the v2 picker.
final class _PickerFont {
  const _PickerFont({
    required this.id,
    required this.family,
    required this.name,
    required this.kind,
    required this.scripts,
    required this.imported,
    this.loadState = FontLoadState.loaded,
    this.download = ContentFontStatus.ready,
    this.downloadBytes = 0,
  });

  factory _PickerFont.catalog(ContentFontFamily f, ContentFontStatus download) => _PickerFont(
        id: f.id,
        family: f.packagedFamily,
        name: f.family,
        kind: TextStrings.categoryName(f.category),
        scripts: FontCatalogEntry.scriptsByName(f.scripts),
        imported: false,
        download: download,
        downloadBytes: f.downloadBytes,
      );

  factory _PickerFont.imported(LibraryFont f, FontLoadState state) => _PickerFont(
        id: f.id,
        family: FontCatalog.importedFamilyOf(f.id),
        name: f.displayName,
        kind: FontsStrings.importedKind,
        scripts: f.info.scripts,
        imported: true,
        loadState: state,
      );

  final String id;
  final String family;
  final String name;
  final String kind;
  final Set<FontScript> scripts;
  final bool imported;
  final FontLoadState loadState;

  /// The download state of a catalog family (ready for imported fonts).
  final ContentFontStatus download;

  /// The bytes a catalog family downloads.
  final int downloadBytes;

  /// Whether the font renders as itself now.
  bool get ready => imported ? loadState == FontLoadState.loaded : download.isReady;

  List<FontScriptFilter> get filters => FontScriptFilter.of(scripts);
}

/// The caption of a catalog family in [status] (null when it is on the device).
String? _downloadCaption(ContentFontStatus status, int bytes) => switch (status.state) {
      ContentFontState.ready || ContentFontState.downloaded => null,
      ContentFontState.notDownloaded => TextStrings.fontNotDownloaded(bytes),
      ContentFontState.downloading => TextStrings.fontDownloading(status.progress),
      ContentFontState.failed => TextStrings.fontDownloadFailed,
    };

/// The trailing glyph of a row: the check when selected, the download glyph when not on the device.
Widget? _trailing(ContentFontStatus status, {required bool selected}) {
  if (selected) return const DovoIcon(DovoIcons.check, size: 20, color: DovoColors.primary);
  if (status.state == ContentFontState.notDownloaded || status.state == ContentFontState.failed) {
    return const DovoIcon(DovoIcons.download, size: 18, color: DovoColors.textSecondary);
  }
  return null;
}

/// The thin progress bar under a downloading row.
Widget _progress(String id, ContentFontStatus status) => Padding(
      padding: const EdgeInsets.only(top: DovoSpacing.xxs),
      child: DovoProgressBar(key: FontPicker.progressKey(id), value: status.progress, height: 2),
    );

class _FontRowV2 extends StatelessWidget {
  const _FontRowV2({
    required this.font,
    required this.placeholderFamily,
    required this.preview,
    required this.selected,
    required this.favourite,
    required this.enabled,
    required this.onTap,
    required this.onToggleFavourite,
  });

  final _PickerFont font;

  /// The family the preview draws in until an imported font is registered (Figtree).
  final String placeholderFamily;
  final String? preview;
  final bool selected;
  final bool favourite;
  final bool enabled;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavourite;

  @override
  Widget build(BuildContext context) {
    final scripts = FontsStrings.scriptBadge(font.filters);
    final status = font.imported
        ? switch (font.loadState) {
            FontLoadState.idle || FontLoadState.loading => FontsStrings.loading,
            FontLoadState.failed => FontsStrings.notLoaded,
            FontLoadState.loaded => null,
          }
        : _downloadCaption(font.download, font.downloadBytes);
    final downloading = font.download.state == ContentFontState.downloading;
    final caption = [
      if (preview != null) font.name,
      font.kind,
      if (status != null) status,
    ].join(' · ');
    final captionStyle = DovoTextStyles.caption.copyWith(
      fontFamily: DovoFonts.family,
      color: selected ? DovoColors.textPrimary : DovoColors.textSecondary,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.xxs),
      child: Container(
        decoration: BoxDecoration(
          color: selected ? DovoColors.surfaceElevatedHigher : null,
          borderRadius: DovoRadius.controlAll,
        ),
        child: Row(
          children: [
            Expanded(
              child: DovoPressable(
                onTap: enabled ? onTap : null,
                enabled: enabled,
                selected: selected,
                semanticLabel: FontsStrings.row(font.name, kind: font.kind, scripts: scripts, selected: selected, favourite: favourite) +
                    TextStrings.fontRowState(font.download.state, font.download.progress),
                borderRadius: DovoRadius.controlAll,
                child: Container(
                  constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
                  padding: const EdgeInsetsDirectional.fromSTEB(DovoSpacing.md, DovoSpacing.xs, DovoSpacing.xs, DovoSpacing.xs),
                  child: ExcludeSemantics(
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              EditorContentTextRegion(
                                child: Text(
                                  preview ?? font.name,
                                  key: FontPicker.previewKey(font.id),
                                  maxLines: 1,
                                  softWrap: false,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: font.ready ? font.family : placeholderFamily,
                                    fontSize: 18,
                                    height: 1.3,
                                    color: DovoColors.textPrimary,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  Flexible(
                                    flex: 2,
                                    child: Text(caption, maxLines: 1, overflow: TextOverflow.ellipsis, style: captionStyle),
                                  ),
                                  const SizedBox(width: DovoSpacing.xs),
                                  Flexible(child: _ScriptBadge(scripts)),
                                ],
                              ),
                              if (downloading) _progress(font.id, font.download),
                            ],
                          ),
                        ),
                        SizedBox(width: 24, child: _trailing(font.download, selected: selected)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (onToggleFavourite != null)
              DovoIconButton(
                key: FontPicker.favouriteKey(font.id),
                icon: favourite ? DovoIcons.favouriteFilled : DovoIcons.favourite,
                size: DovoSpacing.minTapTarget,
                iconSize: 18,
                color: favourite ? DovoColors.textPrimary : DovoColors.textSecondary,
                selected: favourite,
                tooltip: FontsStrings.favourite(font.name, on: favourite),
                semanticLabel: FontsStrings.favourite(font.name, on: favourite),
                onPressed: enabled ? onToggleFavourite : null,
              ),
          ],
        ),
      ),
    );
  }
}

/// The script badge: a neutral filled tag (no outline).
class _ScriptBadge extends StatelessWidget {
  const _ScriptBadge(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: const BoxDecoration(color: DovoColors.highlight, borderRadius: BorderRadius.all(Radius.circular(4))),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, fontSize: 11, height: 1.3, color: DovoColors.textSecondary),
        ),
      );
}

class _FontRow extends StatelessWidget {
  const _FontRow({
    required this.family,
    required this.status,
    required this.placeholderFamily,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final ContentFontFamily family;

  /// The family's download state.
  final ContentFontStatus status;

  /// The family the name draws in until the family is ready (Figtree).
  final String placeholderFamily;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fg = selected ? DovoColors.textPrimary : DovoColors.textSecondary;
    final caption = _downloadCaption(status, family.downloadBytes) ?? TextStrings.categoryName(family.category);
    final row = Row(
      children: [
        Expanded(
          child: EditorContentTextRegion(
            child: Text(
              family.family,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: status.isReady ? family.packagedFamily : placeholderFamily,
                fontSize: 18,
                height: 1.3,
                color: DovoColors.textPrimary,
              ),
            ),
          ),
        ),
        const SizedBox(width: DovoSpacing.sm),
        Flexible(
          child: Text(
            caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.end,
            style: DovoTextStyles.caption.copyWith(fontFamily: DovoFonts.family, color: fg),
          ),
        ),
        SizedBox(width: 28, child: Align(alignment: AlignmentDirectional.centerEnd, child: _trailing(status, selected: selected))),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: DovoSpacing.xxs),
      child: DovoPressable(
        onTap: enabled ? onTap : null,
        enabled: enabled,
        selected: selected,
        semanticLabel: TextStrings.fontRow(family.family, family.category, selected: selected) + TextStrings.fontRowState(status.state, status.progress),
        borderRadius: DovoRadius.controlAll,
        child: Container(
          constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
          padding: const EdgeInsets.symmetric(horizontal: DovoSpacing.md, vertical: DovoSpacing.xs),
          decoration: BoxDecoration(
            color: selected ? DovoColors.surfaceElevatedHigher : null,
            borderRadius: DovoRadius.controlAll,
          ),
          child: ExcludeSemantics(
            child: status.state == ContentFontState.downloading ? Column(mainAxisSize: MainAxisSize.min, children: [row, _progress(family.id, status)]) : row,
          ),
        ),
      ),
    );
  }
}
