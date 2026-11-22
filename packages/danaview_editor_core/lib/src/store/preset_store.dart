// OWNER: AIS-23
//
// The user's subtitle style presets (AI_STUDIO_PLAN D-62): one app-level file
// `<support>/danaview/editor/presets/subtitle_presets.json`
// (`{"format":"danaview.editor.subtitlePresets","schema":1,"presets":[…]}`), written atomically
// through `AtomicFile` over `StoreFs`, at most [maxUserSubtitlePresets] entries. Keep the name
// `PresetStore`: the editor's root provider `subtitlePresetStoreProvider` (AIS-01) is typed with it
// and EditorBootstrap (AIS-37) overrides it with [FilePresetStore].
//
// * Built-ins live in code (`BuiltInSubtitlePresets`); [PresetStore.byId] resolves both kinds, the
//   others manage user presets only (built-ins are read-only: duplicate one to change it).
// * Every change writes the whole file (main, tmp or bak always holds a valid copy, so a crash at
//   any step leaves a readable file). An entry that does not decode is dropped, never the file.
//   A file with no valid copy reads as no presets. A file written by a newer schema is read best
//   effort and never written (writes fail with `newerSchema`).
// * Names are user text: trimmed, 1–60 graphemes, never logged (rule 30).

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:path/path.dart' as p;

import '../model/subtitle_presets.dart';
import 'atomic_file.dart';
import 'owned_file_deleter.dart';
import 'store_fs.dart';
import 'store_roots.dart';

/// Thrown when saving a preset would exceed [maxUserSubtitlePresets].
final class PresetLimitReached implements Exception {
  /// Creates the exception.
  const PresetLimitReached();

  @override
  String toString() => 'PresetLimitReached($maxUserSubtitlePresets)';
}

/// The store of user subtitle presets (D-62; see the file header).
abstract class PresetStore {
  /// The user presets, in the order they were saved.
  Future<List<SubtitlePreset>> list();

  /// The built-in or user preset with [id], or null.
  Future<SubtitlePreset?> byId(String id);

  /// Saves [values] as a new user preset. Throws [ArgumentError] for an invalid name and
  /// [PresetLimitReached] when the store is full.
  Future<SubtitlePreset> save(String name, SubtitlePresetValues values);

  /// Replaces a user preset's values and bumps its revision.
  Future<SubtitlePreset> update(String id, SubtitlePresetValues values);

  /// Renames a user preset (the revision is unchanged: the values are).
  Future<SubtitlePreset> rename(String id, String name);

  /// Copies a built-in or user preset into a new user preset named [name] (default
  /// "`<name>` copy"). Throws [PresetLimitReached] when the store is full.
  Future<SubtitlePreset> duplicate(String id, {String? name});

  /// Deletes a user preset (a no-op for an unknown id). Tracks keep their copied values.
  Future<void> delete(String id);
}

/// The [PresetStore] over [StoreFs] (see the file header).
final class FilePresetStore implements PresetStore {
  /// Creates the store.
  FilePresetStore({
    required this.roots,
    required OwnedFileDeleter deleter,
    StoreFs fs = const LocalStoreFs(),
    DateTime Function()? clock,
    math.Random? random,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? math.Random.secure(),
        _atomic = AtomicFile(fs: fs, deleter: deleter, random: random);

  /// File format id.
  static const String format = 'danaview.editor.subtitlePresets';

  /// Schema written by this build.
  static const int schema = 1;

  /// `<support>/danaview/editor/presets/subtitle_presets.json`.
  static String pathOf(StoreRoots roots) => p.join(roots.editorSupport, 'presets', 'subtitle_presets.json');

  /// App roots.
  final StoreRoots roots;

  final DateTime Function() _clock;
  final math.Random _random;
  final AtomicFile _atomic;

  List<SubtitlePreset>? _presets;
  bool _readOnly = false;
  Future<void> _tail = Future<void>.value();

  @override
  Future<List<SubtitlePreset>> list() => _locked(() async => List.unmodifiable(await _load()));

  @override
  Future<SubtitlePreset?> byId(String id) async {
    final builtIn = BuiltInSubtitlePresets.byId(id);
    if (builtIn != null) return builtIn;
    return _locked(() async => (await _load()).where((x) => x.id == id).firstOrNull);
  }

  @override
  Future<SubtitlePreset> save(String name, SubtitlePresetValues values) {
    final clean = _name(name);
    return _locked(() async => _add(await _load(), clean, values));
  }

  @override
  Future<SubtitlePreset> update(String id, SubtitlePresetValues values) => _change(id, (old) {
        if (old.values == values) return old;
        return old.copyWith(values: values, revision: old.revision + 1, updatedAt: _clock().toUtc());
      });

  @override
  Future<SubtitlePreset> rename(String id, String name) {
    final clean = _name(name);
    return _change(id, (old) => old.name == clean ? old : old.copyWith(name: clean, updatedAt: _clock().toUtc()));
  }

  @override
  Future<SubtitlePreset> duplicate(String id, {String? name}) {
    final explicit = name == null ? null : _name(name);
    return _locked(() async {
      final presets = await _load();
      final source = BuiltInSubtitlePresets.byId(id) ?? presets.where((x) => x.id == id).firstOrNull;
      if (source == null) throw const StoreFailure(StoreFailureKind.notFound, 'preset');
      return _add(presets, explicit ?? _copyName(source.name), source.values);
    });
  }

  @override
  Future<void> delete(String id) {
    _rejectBuiltIn(id);
    return _locked(() async {
      final presets = await _load();
      if (!presets.any((x) => x.id == id)) return;
      _checkWritable();
      final next = [for (final x in presets) if (x.id != id) x];
      await _write(next);
      _presets = next;
    });
  }

  // ------------------------------------------------------------------- internals

  Future<T> _locked<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static String _name(String raw) {
    final clean = normalizeSubtitlePresetName(raw);
    if (clean == null) throw ArgumentError.value('(hidden)', 'name', 'must be 1-$maxSubtitlePresetNameLength characters');
    return clean;
  }

  static String _copyName(String name) {
    const suffix = ' copy';
    final room = maxSubtitlePresetNameLength - suffix.length;
    final chars = name.characters;
    return '${chars.length <= room ? name : chars.take(room).toString().trimRight()}$suffix';
  }

  static void _rejectBuiltIn(String id) {
    if (BuiltInSubtitlePresets.byId(id) != null) throw ArgumentError.value(id, 'id', 'built-in presets are read-only');
  }

  void _checkWritable() {
    if (_readOnly) throw const StoreFailure(StoreFailureKind.newerSchema, 'presets file');
  }

  Future<SubtitlePreset> _add(List<SubtitlePreset> presets, String name, SubtitlePresetValues values) async {
    if (presets.length >= maxUserSubtitlePresets) throw const PresetLimitReached();
    _checkWritable();
    String id;
    do {
      id = _newId();
    } while (presets.any((x) => x.id == id));
    final preset = SubtitlePreset(id: id, name: name, values: values, revision: 1, updatedAt: _clock().toUtc());
    final next = [...presets, preset];
    await _write(next);
    _presets = next;
    return preset;
  }

  Future<SubtitlePreset> _change(String id, SubtitlePreset Function(SubtitlePreset old) change) {
    _rejectBuiltIn(id);
    return _locked(() async {
      final presets = await _load();
      final i = presets.indexWhere((x) => x.id == id);
      if (i < 0) throw const StoreFailure(StoreFailureKind.notFound, 'preset');
      final changed = change(presets[i]);
      if (identical(changed, presets[i])) return changed;
      _checkWritable();
      final next = [...presets]..[i] = changed;
      await _write(next);
      _presets = next;
      return changed;
    });
  }

  static const String _base62 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';

  String _newId() {
    final b = StringBuffer('up_');
    for (var i = 0; i < 12; i++) {
      b.writeCharCode(_base62.codeUnitAt(_random.nextInt(62)));
    }
    return b.toString();
  }

  Future<void> _write(List<SubtitlePreset> presets) => _atomic.write(
        pathOf(roots),
        Uint8List.fromList(utf8.encode(jsonEncode({
          'format': format,
          'schema': schema,
          'presets': [for (final x in presets) x.toJson()],
        }))),
      );

  static Map<String, Object?>? _fileJson(Uint8List bytes) {
    try {
      final j = jsonDecode(utf8.decode(bytes));
      if (j is Map<String, Object?> && j['format'] == format && j['schema'] is int && j['presets'] is List<Object?>) return j;
    } on Object {
      // Not a presets file.
    }
    return null;
  }

  Future<List<SubtitlePreset>> _load() async {
    final cached = _presets;
    if (cached != null) return cached;
    Map<String, Object?>? file;
    try {
      file = _fileJson((await _atomic.read(pathOf(roots), isValid: (b) => _fileJson(b) != null)).bytes);
    } on StoreFailure catch (e) {
      if (e.kind != StoreFailureKind.notFound && e.kind != StoreFailureKind.corrupt) rethrow;
    }
    if (file == null) return _presets = const [];
    _readOnly = (file['schema']! as int) > schema;
    final out = <SubtitlePreset>[];
    final seen = <String>{};
    for (final e in file['presets']! as List<Object?>) {
      final preset = SubtitlePreset.tryFromJson(e);
      if (preset == null || !seen.add(preset.id)) continue;
      if (out.length >= maxUserSubtitlePresets) break;
      out.add(preset);
    }
    return _presets = List.unmodifiable(out);
  }
}
