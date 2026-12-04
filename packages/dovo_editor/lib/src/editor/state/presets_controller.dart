// OWNER: AIS-26
//
// The subtitle style presets of the editor (AI_STUDIO_PLAN D-62, U17; AIS-26):
//
// * [PresetsController] (app level, [presetsControllerProvider]) lists the user presets of
//   `PresetStore` (AIS-23) and saves, renames, duplicates, updates and deletes them. The presets file
//   is app-level, so a preset saved while one project is open applies in any other.
// * The store is `subtitlePresetStoreProvider` (EditorBootstrap overrides it, AIS-37). Until that
//   wiring lands, a wired editor runtime gets a `FilePresetStore` over its roots; with neither (an
//   unconfigured editor, most tests) the user presets are unavailable and the sheet offers the
//   built-ins only. Rich subtitles ride `DOVO_AUTO_CAPTIONS` until slice S5 ships.
// * Applying a preset is one `ApplySubtitlePreset` ([applyPresetCommand], one history entry): the
//   values are copied into the track with `presetRef {id, builtIn, revision}`, so deleting or
//   changing a preset never changes a track that used it.
// * [TrackPresetStatus] says which preset a track uses and whether it has diverged ("Modified":
//   the track's values differ from the revision it applied) or the preset has a newer revision.
// * [missingPresetFonts] lists the imported fonts a preset uses that the library doesn't have (or
//   failed to load): the sheet shows a warning badge, and those captions render in Figtree (D-61).
//
// Privacy (rule 30): preset names are user text and are never logged.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart' show ApplySubtitlePreset;
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_render/plan.dart';

import '../../app/editor_availability.dart' show EditorFlags;
import '../../app/editor_bootstrap.dart' show editorRuntimeProvider;
import '../../app/editor_providers.dart';
import '../text/font_library_controller.dart' show FontLibraryState;

// =================================================================================================
// Applying and status
// =================================================================================================

/// The one command that applies [preset] to subtitle lane [track] (copies the values, records the
/// reference).
ApplySubtitlePreset applyPresetCommand(TrackId track, SubtitlePreset preset) => ApplySubtitlePreset(
      track,
      style: preset.values.style,
      karaoke: preset.values.karaoke,
      position: preset.values.position,
      speakerDisplay: preset.values.speakerDisplay,
      emotionStyles: preset.values.emotionStyles,
      presetRef: preset.ref,
    );

/// The preset of [ref] among the built-ins and [user], or null (deleted, or the user presets are
/// not available).
SubtitlePreset? resolvePreset(SubtitlePresetRef? ref, List<SubtitlePreset> user) {
  if (ref == null) return null;
  if (ref.builtIn) return BuiltInSubtitlePresets.byId(ref.id);
  for (final p in user) {
    if (p.id == ref.id) return p;
  }
  return null;
}

/// Which preset a track uses and how it compares (U17's chips).
@immutable
final class TrackPresetStatus {
  /// Creates a status.
  const TrackPresetStatus({this.ref, this.preset, this.modified = false, this.newerRevision = false});

  /// The status of a track styled by [data], resolving user presets in [user].
  ///
  /// * [modified]: the track's values differ from the revision it applied. Only knowable while the
  ///   preset is still at that revision (older revisions' values are not kept).
  /// * [newerRevision]: the preset was changed after the track applied it.
  factory TrackPresetStatus.of(SubtitleTrackData data, List<SubtitlePreset> user) {
    final ref = data.presetRef;
    final preset = resolvePreset(ref, user);
    if (ref == null || preset == null) return TrackPresetStatus(ref: ref);
    final same = preset.revision == ref.revision;
    return TrackPresetStatus(
      ref: ref,
      preset: preset,
      modified: same && !preset.values.matches(data),
      newerRevision: !same,
    );
  }

  /// The reference the track recorded, or null.
  final SubtitlePresetRef? ref;

  /// The preset, or null when it is unknown or deleted.
  final SubtitlePreset? preset;

  /// "Modified": the track has diverged from the preset.
  final bool modified;

  /// The preset has a newer revision than the one the track applied.
  final bool newerRevision;

  /// Whether the track uses preset [id].
  bool uses(String id) => ref?.id == id;

  @override
  bool operator ==(Object other) =>
      other is TrackPresetStatus && other.ref == ref && other.preset == preset && other.modified == modified && other.newerRevision == newerRevision;

  @override
  int get hashCode => Object.hash(ref, preset, modified, newerRevision);
}

/// The content-font ids [values] uses (track style and karaoke highlight).
Set<String> presetFontIds(SubtitlePresetValues values) => {
      values.style.fontFamily,
      if (values.karaoke.highlight.fontFamily != null) values.karaoke.highlight.fontFamily!,
    };

/// The imported fonts of [values] that [library] can't supply: not in the library or failed to
/// load; every imported font when the library is unavailable. Empty while the library is still
/// reading its index.
Set<String> missingPresetFonts(SubtitlePresetValues values, FontLibraryState library) {
  final imported = {
    for (final f in presetFontIds(values))
      if (isImportedFontId(f)) f,
  };
  if (imported.isEmpty) return const {};
  if (!library.available || library.error) return imported;
  if (!library.ready) return const {};
  return {
    for (final f in imported)
      if (library.byId(f) == null || library.failed.contains(f)) f,
  };
}

// =================================================================================================
// The controller
// =================================================================================================

/// What a preset operation came to.
enum PresetOpStatus {
  /// Done.
  done,

  /// The name is empty or longer than 60 characters.
  invalidName,

  /// The store holds 100 presets already.
  limitReached,

  /// The presets file was written by a newer version (read only).
  readOnly,

  /// No store is wired.
  unavailable,

  /// The preset is gone, or the write failed.
  failed,
}

/// The result of a preset operation: its status and, when done, the preset.
typedef PresetOpResult = ({PresetOpStatus status, SubtitlePreset? preset});

/// The user presets.
@immutable
final class PresetsState {
  /// Creates a state.
  const PresetsState({this.available = false, this.ready = false, this.presets = const [], this.error = false});

  /// No store wired: built-ins only.
  static const PresetsState unavailable = PresetsState();

  /// Whether a store is wired.
  final bool available;

  /// Whether the user presets were read.
  final bool ready;

  /// The user presets, in the order they were saved.
  final List<SubtitlePreset> presets;

  /// Whether the last read failed.
  final bool error;

  /// The user preset [id], or null.
  SubtitlePreset? byId(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// A copy with the given fields replaced.
  PresetsState copyWith({bool? ready, List<SubtitlePreset>? presets, bool? error}) =>
      PresetsState(available: available, ready: ready ?? this.ready, presets: presets ?? this.presets, error: error ?? this.error);

  @override
  bool operator ==(Object other) =>
      other is PresetsState && other.available == available && other.ready == ready && other.error == error && listEquals(other.presets, presets);

  @override
  int get hashCode => Object.hash(available, ready, error, Object.hashAll(presets));
}

/// The user presets over a [PresetStore] (file header).
class PresetsController extends Notifier<PresetsState> {
  /// Creates the controller over [store] (null: unavailable) and reads the presets.
  PresetsController({PresetStore? store})
      : _overrideStore = store,
        _fromRef = false;

  PresetsController._fromRef()
      : _overrideStore = null,
        _fromRef = true;

  final PresetStore? _overrideStore;
  final bool _fromRef;

  late final PresetStore? _store = _fromRef ? ref.watch(presetStoreOrNullProvider) : _overrideStore;

  @override
  PresetsState build() {
    if (_store != null) unawaited(Future.microtask(refresh));
    return _store == null ? PresetsState.unavailable : const PresetsState(available: true);
  }

  /// Reads the user presets again.
  Future<void> refresh() async {
    final s = _store;
    if (s == null) return;
    try {
      final list = await s.list();
      if (ref.mounted) state = state.copyWith(ready: true, presets: list, error: false);
    } on Object {
      if (ref.mounted) state = state.copyWith(ready: true, error: true);
    }
  }

  /// Saves [values] as a new preset named [name].
  Future<PresetOpResult> save(String name, SubtitlePresetValues values) => _run((s) => s.save(name, values));

  /// Renames user preset [id].
  Future<PresetOpResult> rename(String id, String name) => _run((s) => s.rename(id, name));

  /// Copies a built-in or user preset into a new user preset.
  Future<PresetOpResult> duplicate(String id) => _run((s) => s.duplicate(id));

  /// Replaces user preset [id]'s values (a new revision).
  Future<PresetOpResult> update(String id, SubtitlePresetValues values) => _run((s) => s.update(id, values));

  /// Deletes user preset [id]. Tracks that used it keep their values.
  Future<PresetOpResult> delete(String id) => _run((s) async {
        await s.delete(id);
        return null;
      });

  Future<PresetOpResult> _run(Future<SubtitlePreset?> Function(PresetStore s) body) async {
    final s = _store;
    if (s == null) return (status: PresetOpStatus.unavailable, preset: null);
    PresetOpResult result;
    try {
      result = (status: PresetOpStatus.done, preset: await body(s));
    } on PresetLimitReached {
      result = (status: PresetOpStatus.limitReached, preset: null);
    } on ArgumentError {
      result = (status: PresetOpStatus.invalidName, preset: null);
    } on StoreFailure catch (e) {
      result = (status: e.kind == StoreFailureKind.newerSchema ? PresetOpStatus.readOnly : PresetOpStatus.failed, preset: null);
    } on Object {
      result = (status: PresetOpStatus.failed, preset: null);
    }
    await refresh();
    return result;
  }
}

/// The presets store when one is wired and rich subtitles are on (file header), else null.
final presetStoreOrNullProvider = Provider<PresetStore?>((ref) {
  if (!EditorFlags.autoCaptionsEnabled) return null;
  try {
    return ref.watch(subtitlePresetStoreProvider);
  } on EditorNotConfiguredError {
    // AIS-37 wires the provider; until then a wired runtime gets a store over its roots.
  } on ProviderException catch (e) {
    if (e.exception is! EditorNotConfiguredError) rethrow;
  }
  final runtime = ref.watch(editorRuntimeProvider);
  if (runtime == null) return null;
  return FilePresetStore(roots: runtime.roots, deleter: OwnedFileDeleter(runtime.roots));
}, name: 'presetStoreOrNullProvider');

/// The app-level presets controller.
final presetsControllerProvider = NotifierProvider<PresetsController, PresetsState>(
  PresetsController._fromRef,
  name: 'presetsControllerProvider',
);
