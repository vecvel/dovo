// OWNER: AIS-25
//
// The font import flow and the missing-font banner (AI_STUDIO_PLAN U16, U19, D-61; AIS-25):
//
// * [FontImportFlow.run]: pick (`MediaPickKind.font` from Files, AIS-24) → name check
//   (`isFontPickName`; Android may hand back `application/octet-stream`) → a local copy
//   (`materializePick` for `content://` picks) → inspect (`FontLibraryStore.inspectFile`: type,
//   30 MB, sfnt validation) → the rights reminder on every import, with the stronger line when
//   `fsType` restricts embedding → import into the library (its load check registers the bytes with
//   `ui.loadFontFromList`) → done. A file already in the library is reported as such (and loaded).
//   Every refusal maps to one U16 line ([FontsStrings.importError]). Temporary copies are deleted
//   through `OwnedFileDeleter`.
// * [runFontImport] runs the flow from a widget and shows the done or error toast. With `missing`
//   ids (the banner) it reports a re-link: the id is `usr_<sha256[0:16]>`, so importing the same
//   file again restores the exact font (family plus hash), and the runs that fell back to Figtree
//   render in it again. Another file is still imported and the toast says it isn't the missing one.
// * [MissingFontsBanner]: "1 font used in this project is missing" with Import font… under the
//   editor's top bar; nothing when no font is missing or fonts v2 is off. Hiding it lasts until the
//   set of missing fonts changes.
//
// Privacy (rule 30): file names, font names and paths are never logged; failures log a type only.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_core/formats.dart' show SfntInfo, maxFontFileBytes;
import 'package:danaview_editor_core/model.dart' show PickedMedia, ProjectId;
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart'
    show MediaPickKind, MediaPickRequest, MediaPickSource, MediaPicker, isFontPickName;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:path/path.dart' as p;

import '../../app/editor_bootstrap.dart' show editorRuntimeProvider;
import '../../app/editor_providers.dart';
import '../../app/strings/fonts_strings.dart';
import '../editor_scope.dart';
import 'font_library_controller.dart';

// =================================================================================================
// Environment
// =================================================================================================

/// Copies a non-file pick (`content://`) into [intoDir] and returns the copy's path.
typedef FontPickMaterializer = Future<String> Function(PickedMedia picked, String intoDir);

/// What the import flow needs from the app.
final class FontImportEnvironment {
  /// Creates an environment.
  const FontImportEnvironment({required this.picker, required this.picksDir, this.materialize, this.deleter});

  /// The system pickers (AIS-24's font kind).
  final MediaPicker picker;

  /// `<cache>/danaview/editor/work/picks`.
  final String picksDir;

  /// Copies `content://` picks (Android); null when picks are always files.
  final FontPickMaterializer? materialize;

  /// Deletes temporary copies (the only delete path, D-44); null leaves them (the work dir is
  /// purgeable).
  final OwnedFileDeleter? deleter;
}

/// The app's import environment (engine picker and the runtime's roots), or null when the editor
/// is not wired (tests override it).
final fontImportEnvironmentProvider = Provider<FontImportEnvironment?>((ref) {
  final runtime = ref.watch(editorRuntimeProvider);
  if (runtime == null) return null;
  final engine = ref.watch(editorEngineProvider);
  return FontImportEnvironment(
    picker: engine.picker,
    picksDir: runtime.roots.picksDir,
    materialize: engine.access.materializePick,
    deleter: OwnedFileDeleter(runtime.roots),
  );
}, name: 'fontImportEnvironmentProvider');

/// Whether "Import font…" can run here: fonts v2 on, a library and an import environment.
bool fontImportAvailable(WidgetRef ref) =>
    ref.watch(fontLibraryControllerProvider.select((s) => s.available)) && ref.watch(fontImportEnvironmentProvider) != null;

// =================================================================================================
// Flow
// =================================================================================================

/// The outcome of [FontImportFlow.run].
@immutable
sealed class FontImportResult {
  const FontImportResult();
}

/// The user cancelled the picker or the reminder.
final class FontImportCancelled extends FontImportResult {
  /// Creates the result.
  const FontImportCancelled();
}

/// The font is in the library (and registered).
final class FontImportDone extends FontImportResult {
  /// Creates the result.
  const FontImportDone(this.font, {this.duplicate = false});

  /// The library font.
  final LibraryFont font;

  /// The file was already in the library.
  final bool duplicate;
}

/// The import was refused or failed; [message] is the U16 copy.
final class FontImportFailed extends FontImportResult {
  /// Creates the result.
  const FontImportFailed(this.message);

  /// Copy for the user.
  final String message;
}

/// Shows the rights reminder for [info]; true when the user chose Import.
typedef FontRightsReminder = Future<bool> Function(BuildContext context, SfntInfo info);

/// The import flow (file header).
final class FontImportFlow {
  /// Creates the flow.
  const FontImportFlow({required this.controller, required this.env, this.reminder = showFontRightsReminder});

  /// The library.
  final FontLibraryController controller;

  /// Picker and files.
  final FontImportEnvironment env;

  /// The rights reminder.
  final FontRightsReminder reminder;

  /// Runs the flow; [context] hosts the reminder.
  Future<FontImportResult> run(BuildContext context) async {
    final List<PickedMedia> picks;
    try {
      picks = await env.picker.pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.font}, multiple: false));
    } on Object catch (e) {
      debugPrint('[Fonts] Picker failed: ${e.runtimeType}');
      return const FontImportFailed(FontsStrings.errorPicker);
    }
    if (picks.isEmpty) return const FontImportCancelled();
    final picked = picks.first;
    final temporary = <String>[];
    if (picked.isTemporaryCopy) {
      final path = ImportPolicy.pathOf(picked.uri);
      if (path != null) temporary.add(path);
    }
    try {
      final name = picked.displayName.trim().isEmpty ? p.basename(picked.uri) : picked.displayName.trim();
      if (!isFontPickName(name)) return const FontImportFailed(FontsStrings.errorUnsupported);
      final size = picked.sizeBytes;
      if (size != null && size > maxFontFileBytes) return const FontImportFailed(FontsStrings.errorTooLarge);
      var path = ImportPolicy.pathOf(picked.uri);
      if (path == null) {
        final materialize = env.materialize;
        if (materialize == null) return const FontImportFailed(FontsStrings.errorRead);
        path = await materialize(picked, env.picksDir);
        temporary.add(path);
      }

      final inspection = await controller.inspect(path, fileName: name);
      final FontCandidate candidate;
      switch (inspection) {
        case FontImportRejected(:final reason, :final sfnt):
          return FontImportFailed(FontsStrings.importError(reason, sfnt));
        case FontInspected(:final existing?):
          await controller.retryLoad(existing.id);
          return FontImportDone(existing, duplicate: true);
        case FontInspected(candidate: final c):
          candidate = c;
      }

      if (!context.mounted) return const FontImportCancelled();
      if (!await reminder(context, candidate.info)) return const FontImportCancelled();

      final outcome = await controller.importFile(path, fileName: name, expectedId: candidate.id);
      return switch (outcome) {
        FontImported(:final font, :final duplicate) => FontImportDone(font, duplicate: duplicate),
        FontImportRejected(:final reason, :final sfnt) => FontImportFailed(FontsStrings.importError(reason, sfnt)),
      };
    } on StoreFailure catch (e) {
      debugPrint('[Fonts] Import failed: ${e.kind.name}');
      return const FontImportFailed(FontsStrings.errorRead);
    } on Object catch (e) {
      debugPrint('[Fonts] Import failed: ${e.runtimeType}');
      return const FontImportFailed(FontsStrings.errorRead);
    } finally {
      final deleter = env.deleter;
      if (deleter != null) {
        for (final t in temporary) {
          try {
            await deleter.delete(t);
          } on Object catch (e) {
            debugPrint('[Fonts] Could not delete a picked copy: ${e.runtimeType}');
          }
        }
      }
    }
  }
}

/// Key of the rights reminder dialog.
const ValueKey<String> fontReminderKey = ValueKey<String>('fonts.reminder');

/// Key of the reminder's stronger line (restricted embedding).
const ValueKey<String> fontReminderRestrictedKey = ValueKey<String>('fonts.reminder.restricted');

/// Key of the reminder's Import button.
const ValueKey<String> fontReminderImportKey = ValueKey<String>('fonts.reminder.import');

/// Key of the reminder's Cancel button.
const ValueKey<String> fontReminderCancelKey = ValueKey<String>('fonts.reminder.cancel');

/// The rights reminder (D-61): shown on every import, with Import and Cancel, and the stronger line
/// when the font's licence restricts embedding.
Future<bool> showFontRightsReminder(BuildContext context, SfntInfo info) async {
  final result = await showDanaviewDialog<bool>(
    context,
    builder: (dialog) => DanaviewDialog(
      key: fontReminderKey,
      icon: DanaviewIcons.font,
      title: FontsStrings.reminderTitle,
      message: FontsStrings.reminder,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            FontsStrings.reminderFont(info.family, info.style),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: DanaviewTextStyles.headline.copyWith(fontWeight: FontWeight.w500),
          ),
          if (info.embeddingRestricted) ...[
            const SizedBox(height: DanaviewSpacing.sm),
            Row(
              key: fontReminderRestrictedKey,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: DanaviewIcon(DanaviewIcons.warning, size: 18, color: DanaviewColors.warning),
                ),
                const SizedBox(width: DanaviewSpacing.sm),
                Expanded(
                  child: Text(
                    FontsStrings.reminderRestricted,
                    style: DanaviewTextStyles.subhead.copyWith(color: DanaviewColors.textPrimary),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
      actions: [
        DanaviewButton.secondary(
          key: fontReminderCancelKey,
          label: FontsStrings.cancel,
          onPressed: () => Navigator.of(dialog).pop(false),
        ),
        DanaviewButton.primary(
          key: fontReminderImportKey,
          label: FontsStrings.import,
          onPressed: () => Navigator.of(dialog).pop(true),
        ),
      ],
    ),
  );
  return result ?? false;
}

/// Runs the import flow from a widget and shows the done or error toast; returns the imported (or
/// already imported) font, or null. [missing] are the open project's missing ids (the banner's
/// re-link). Does nothing (null) when import is not available.
Future<LibraryFont?> runFontImport(
  BuildContext context,
  WidgetRef ref, {
  Set<String> missing = const {},
  FontRightsReminder reminder = showFontRightsReminder,
}) async {
  final env = ref.read(fontImportEnvironmentProvider);
  final controller = ref.read(fontLibraryControllerProvider.notifier);
  if (env == null || !ref.read(fontLibraryControllerProvider).available) return null;
  final result = await FontImportFlow(controller: controller, env: env, reminder: reminder).run(context);
  if (!context.mounted) return result is FontImportDone ? result.font : null;
  switch (result) {
    case FontImportCancelled():
      return null;
    case FontImportFailed(:final message):
      DanaviewToast.show(context, message, icon: DanaviewIcons.error, kind: DanaviewToastKind.error);
      return null;
    case FontImportDone(:final font, :final duplicate):
      final String message;
      if (missing.contains(font.id)) {
        message = FontsStrings.relinked(font.displayName);
      } else if (missing.isNotEmpty) {
        message = FontsStrings.notTheMissingFont;
      } else {
        message = duplicate ? FontsStrings.alreadyImported(font.displayName) : FontsStrings.imported(font.displayName);
      }
      DanaviewToast.show(context, message, icon: DanaviewIcons.checkCircle, kind: DanaviewToastKind.success);
      return font;
  }
}

// =================================================================================================
// Missing-font banner (U19)
// =================================================================================================

/// Below this width the banner stacks its text above its buttons.
const double _stackBelow = 420;

/// "1 font used in this project is missing" with Import font… (file header).
class MissingFontsBanner extends ConsumerStatefulWidget {
  /// Creates the banner for the project of the nearest `EditorScope` (or [projectId]).
  const MissingFontsBanner({super.key, this.projectId});

  /// The project, when not below an `EditorScope`.
  final ProjectId? projectId;

  /// The banner's key.
  static const ValueKey<String> bannerKey = ValueKey<String>('missing-fonts-banner');

  /// The Import font… button's key.
  static const ValueKey<String> importKey = ValueKey<String>('missing-fonts-import');

  /// The hide button's key.
  static const ValueKey<String> dismissKey = ValueKey<String>('missing-fonts-dismiss');

  @override
  ConsumerState<MissingFontsBanner> createState() => _MissingFontsBannerState();
}

class _MissingFontsBannerState extends ConsumerState<MissingFontsBanner> {
  Set<String>? _dismissed;
  bool _busy = false;

  Future<void> _import(Set<String> missing) async {
    setState(() => _busy = true);
    try {
      await runFontImport(context, ref, missing: missing);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.projectId ?? EditorScope.maybeIdOf(context);
    if (id == null) return const SizedBox.shrink();
    final missing = ref.watch(projectFontsProvider(id).select((f) => f.missing));
    if (missing.isEmpty || setEquals(_dismissed, missing)) return const SizedBox.shrink();
    final canImport = fontImportAvailable(ref);
    final count = missing.length;
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          FontsStrings.missingBanner(count),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: DanaviewTextStyles.body.copyWith(fontWeight: FontWeight.w600, color: DanaviewColors.textPrimary),
        ),
        const SizedBox(height: 2),
        Text(
          FontsStrings.missingHint(count),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: DanaviewTextStyles.caption.copyWith(color: DanaviewColors.textSecondary),
        ),
      ],
    );
    final importButton = canImport
        ? DanaviewButton.tonal(
            key: MissingFontsBanner.importKey,
            label: FontsStrings.importFont,
            icon: DanaviewIcons.import,
            size: DanaviewButtonSize.sm,
            onPressed: _busy ? null : () => unawaited(_import(missing)),
          )
        : null;
    final dismiss = DanaviewIconButton(
      key: MissingFontsBanner.dismissKey,
      icon: DanaviewIcons.close,
      size: 44,
      iconSize: 16,
      tooltip: FontsStrings.dismissMissing,
      semanticLabel: FontsStrings.dismissMissing,
      onPressed: () => setState(() => _dismissed = missing),
    );
    return Padding(
      key: MissingFontsBanner.bannerKey,
      padding: const EdgeInsets.symmetric(horizontal: DanaviewSpacing.sm, vertical: DanaviewSpacing.xs),
      child: Semantics(
        container: true,
        liveRegion: true,
        label: FontsStrings.missingSemantics(count),
        child: DanaviewSurface(
          color: DanaviewColors.surfaceElevated,
          padding: const EdgeInsets.fromLTRB(DanaviewSpacing.md, DanaviewSpacing.xs, DanaviewSpacing.xs, DanaviewSpacing.xs),
          child: LayoutBuilder(
            builder: (context, constraints) {
              const icon = Padding(
                padding: EdgeInsets.only(top: 2, right: DanaviewSpacing.sm),
                child: DanaviewIcon(DanaviewIcons.font, size: 18, color: DanaviewColors.warning),
              );
              if (constraints.maxWidth < _stackBelow) {
                // Narrow: the text beside the hide button, Import font… on its own line.
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(padding: const EdgeInsets.only(top: DanaviewSpacing.xs), child: icon),
                        Expanded(child: Padding(padding: const EdgeInsets.only(top: DanaviewSpacing.xs), child: ExcludeSemantics(child: text))),
                        dismiss,
                      ],
                    ),
                    if (importButton != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: DanaviewSpacing.xs),
                        child: Align(alignment: AlignmentDirectional.centerStart, child: importButton),
                      ),
                  ],
                );
              }
              return Row(
                children: [
                  icon,
                  Expanded(child: ExcludeSemantics(child: text)),
                  const SizedBox(width: DanaviewSpacing.sm),
                  if (importButton != null) importButton,
                  dismiss,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
