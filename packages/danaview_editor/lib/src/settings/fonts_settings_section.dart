// OWNER: AIS-25
//
// Settings › Video editor › Fonts (AI_STUDIO_PLAN U16, D-61): manage the imported fonts.
//
// * A card with the library summary ("3 of 200 fonts") and Import font… (the same flow as the
//   picker: validation, rights reminder, done toast).
// * One row per imported font: its display name drawn in the font itself (content preview), a
//   Figtree detail line (style, format, size, "Used in 2 projects"), Rename (display name only) and
//   Delete. Delete confirms with the usage count: "Used in 2 projects. Captions using it will show
//   in Figtree." Fonts are never removed any other way (D-61).
// * Each tile loads its font lazily, once it reaches the viewport ([FontVisibilityLoad]); until
//   then its name draws in Figtree.
// * Rows wrap into a grid on wide screens. The section renders nothing while the library is
//   unavailable (not wired, or fonts v2 off).
//
// Privacy (rule 30): names are shown, never logged.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/store.dart' show LibraryFont, normalizeFontDisplayName;
import 'package:danaview_features/chrome.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../app/strings/fonts_strings.dart';
import '../editor/contracts/content_text.dart';
import '../editor/text/font_catalog.dart';
import '../editor/text/font_import_flow.dart' show fontImportAvailable, runFontImport;
import '../editor/text/font_library_controller.dart';
import '../editor/text/font_loader.dart' show FontLoadState;
import '../editor/text/font_visibility_load.dart';

/// Settings › Video editor › Fonts (file header).
class FontsSettingsSection extends ConsumerStatefulWidget {
  /// Creates the section.
  const FontsSettingsSection({super.key});

  /// The section's key.
  static const ValueKey<String> sectionKey = ValueKey<String>('fonts-settings');

  /// The Import font… button's key.
  static const ValueKey<String> importKey = ValueKey<String>('fonts-settings-import');

  /// The empty state's key.
  static const ValueKey<String> emptyKey = ValueKey<String>('fonts-settings-empty');

  /// The row of [id].
  static ValueKey<String> rowKey(String id) => ValueKey<String>('fonts-settings-font-$id');

  /// The rename button of [id].
  static ValueKey<String> renameKey(String id) => ValueKey<String>('fonts-settings-rename-$id');

  /// The delete button of [id].
  static ValueKey<String> deleteKey(String id) => ValueKey<String>('fonts-settings-delete-$id');

  @override
  ConsumerState<FontsSettingsSection> createState() => _FontsSettingsSectionState();
}

class _FontsSettingsSectionState extends ConsumerState<FontsSettingsSection> {
  Map<String, int>? _usage;
  List<LibraryFont>? _counted;
  bool _busy = false;

  Future<void> _count(FontLibraryController controller, List<LibraryFont> fonts) async {
    _counted = fonts;
    final usage = await controller.usage();
    if (mounted && identical(_counted, fonts)) setState(() => _usage = usage);
  }

  Future<void> _run(Future<void> Function() body) async {
    setState(() => _busy = true);
    try {
      await body();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rename(LibraryFont font) async {
    final name = await showDanaviewPrompt(
      context,
      title: FontsStrings.renameTitle,
      hint: FontsStrings.renameHint,
      initialValue: font.displayName,
      confirmLabel: FontsStrings.rename,
      cancelLabel: FontsStrings.cancel,
      validator: (v) => normalizeFontDisplayName(v) == null ? FontsStrings.renameInvalid : null,
      prefixIcon: DanaviewIcons.font,
    );
    if (name == null || !mounted || normalizeFontDisplayName(name) == font.displayName) return;
    await _run(() async {
      try {
        await ref.read(fontLibraryControllerProvider.notifier).rename(font.id, name);
      } on Object catch (e) {
        debugPrint('[Fonts] Rename failed: ${e.runtimeType}');
        if (mounted) DanaviewToast.show(context, FontsStrings.changeFailed, icon: DanaviewIcons.error, kind: DanaviewToastKind.error);
      }
    });
  }

  Future<void> _delete(LibraryFont font) async {
    final controller = ref.read(fontLibraryControllerProvider.notifier);
    final usage = (await controller.usage())[font.id] ?? 0;
    if (!mounted) return;
    final ok = await showDanaviewConfirm(
      context,
      title: FontsStrings.deleteTitle(font.displayName),
      message: FontsStrings.deleteMessage(usage),
      confirmLabel: FontsStrings.delete,
      cancelLabel: FontsStrings.cancel,
      destructive: true,
      icon: DanaviewIcons.delete,
    );
    if (!ok || !mounted) return;
    final picks = ref.read(fontPicksProvider);
    await _run(() async {
      try {
        await controller.delete(font.id);
        await picks?.forget(font.id);
        if (mounted) DanaviewToast.show(context, FontsStrings.deleted(font.displayName), icon: DanaviewIcons.checkCircle, kind: DanaviewToastKind.success);
      } on Object catch (e) {
        debugPrint('[Fonts] Delete failed: ${e.runtimeType}');
        if (mounted) DanaviewToast.show(context, FontsStrings.changeFailed, icon: DanaviewIcons.error, kind: DanaviewToastKind.error);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final library = ref.watch(fontLibraryControllerProvider);
    if (!library.available) return const SizedBox.shrink();
    final controller = ref.read(fontLibraryControllerProvider.notifier);
    if (library.ready && !identical(_counted, library.fonts)) unawaited(_count(controller, library.fonts));
    final canImport = fontImportAvailable(ref);
    final usage = _usage;
    return Column(
      key: FontsSettingsSection.sectionKey,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const DanaviewLibrarySectionHeader(FontsStrings.section, topSpacing: DanaviewSpacing.md),
        DanaviewSurface(
          color: DanaviewColors.surface,
          padding: const EdgeInsets.all(DanaviewSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(DanaviewSpacing.xs, DanaviewSpacing.xs, DanaviewSpacing.xs, 0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const DanaviewIconTile(DanaviewIcons.font, size: 40),
                    const SizedBox(width: DanaviewSpacing.md),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 1),
                          Semantics(
                            header: true,
                            child: Text(
                              FontsStrings.settingsTitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: DanaviewTextStyles.headline.copyWith(fontWeight: FontWeight.w500),
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(FontsStrings.settingsDescription, style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3)),
                          const SizedBox(height: 3),
                          Text(
                            FontsStrings.librarySummary(library.fonts.length),
                            style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3, color: DanaviewColors.textPrimary),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (canImport) ...[
                const SizedBox(height: DanaviewSpacing.md),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: DanaviewButton.secondary(
                    key: FontsSettingsSection.importKey,
                    label: FontsStrings.importFont,
                    icon: DanaviewIcons.import,
                    size: DanaviewButtonSize.sm,
                    onPressed: _busy ? null : () => unawaited(_run(() async => runFontImport(context, ref))),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: DanaviewSpacing.sm),
        if (library.error)
          _Note(key: FontsSettingsSection.emptyKey, text: FontsStrings.settingsError)
        else if (library.ready && library.fonts.isEmpty)
          const _Note(key: FontsSettingsSection.emptyKey, text: FontsStrings.settingsEmpty)
        else
          LayoutBuilder(builder: (context, constraints) {
            final width = constraints.maxWidth;
            final columns = width >= 900 ? 3 : (width >= 560 ? 2 : 1);
            const gap = DanaviewSpacing.sm;
            final cell = (width - gap * (columns - 1)) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final f in library.fonts)
                  SizedBox(
                    width: cell,
                    child: FontVisibilityLoad(
                      key: FontsSettingsSection.rowKey(f.id),
                      active: library.loadStateOf(f.id) == FontLoadState.idle,
                      onVisible: () => unawaited(controller.ensureLoaded(f.id)),
                      child: _FontTile(
                        font: f,
                        loaded: library.loadStateOf(f.id) == FontLoadState.loaded,
                        usage: usage == null ? null : (usage[f.id] ?? 0),
                        busy: _busy,
                        onRename: () => unawaited(_rename(f)),
                        onDelete: () => unawaited(_delete(f)),
                      ),
                    ),
                  ),
              ],
            );
          }),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.xs, vertical: DanaviewSpacing.xs),
        child: Text(text, style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3)),
      );
}

class _FontTile extends StatelessWidget {
  const _FontTile({required this.font, required this.loaded, required this.usage, required this.busy, required this.onRename, required this.onDelete});

  final LibraryFont font;

  /// Whether the font is registered; until then the name draws in Figtree.
  final bool loaded;
  final int? usage;
  final bool busy;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final detail = FontsStrings.fontDetail(style: font.info.style, format: font.info.fileExtension, sizeBytes: font.sizeBytes, usage: usage);
    return DanaviewSurface(
      color: DanaviewColors.surface,
      padding: const EdgeInsetsDirectional.fromSTEB(DanaviewSpacing.md, DanaviewSpacing.sm, DanaviewSpacing.xs, DanaviewSpacing.sm),
      child: Semantics(
        container: true,
        label: '${font.displayName}, $detail',
        child: Row(
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    EditorContentTextRegion(
                      child: Text(
                        font.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: loaded ? FontCatalog.importedFamilyOf(font.id) : FontCatalog.instance.fallback.packagedFamily,
                          fontFamilyFallback: [FontCatalog.instance.fallback.packagedFamily],
                          fontSize: 18,
                          height: 1.3,
                          color: DanaviewColors.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis, style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3)),
                  ],
                ),
              ),
            ),
            DanaviewIconButton(
              key: FontsSettingsSection.renameKey(font.id),
              icon: DanaviewIcons.rename,
              size: DanaviewSpacing.minTapTarget,
              iconSize: 18,
              tooltip: FontsStrings.rename,
              semanticLabel: FontsStrings.renameFont(font.displayName),
              onPressed: busy ? null : onRename,
            ),
            DanaviewIconButton(
              key: FontsSettingsSection.deleteKey(font.id),
              icon: DanaviewIcons.delete,
              size: DanaviewSpacing.minTapTarget,
              iconSize: 18,
              tooltip: FontsStrings.delete,
              semanticLabel: FontsStrings.deleteFont(font.displayName),
              onPressed: busy ? null : onDelete,
            ),
          ],
        ),
      ),
    );
  }
}
