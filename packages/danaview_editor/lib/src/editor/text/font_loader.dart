// OWNER: AIS-25
//
// FontLoader (AI_STUDIO_PLAN D-61, AIS-25): registers imported library fonts with the engine's font
// collection (`ui.loadFontFromList`) under `FontCatalog.importedFamilyOf(id)`.
//
// * The fonts used by the open project are loaded when the editor opens (`projectFontsProvider`
//   asks for them as soon as the project is there); every other imported font loads lazily, when a
//   font picker row shows it or it is picked.
// * Loads are deduplicated: one read and one registration per id, however many callers ask at once.
//   A failed load is remembered (the picker shows "Couldn't load", the project counts it as
//   missing) until [FontLoader.retry] or a re-import ([FontLoader.registerBytes]).
// * [FontLoader.registerBytes] is also the import flow's `canLoad` check (D-61: "a successful load
//   with `ui.loadFontFromList` before it is accepted"), so an imported font is usable at once.
// * Flutter cannot unregister a font: after a delete, [FontLoader.forget] only drops the id, and the
//   catalog stops resolving it (runs fall back to Figtree). A re-import registers the bytes again.
//
// Privacy (rule 30): nothing here logs names or paths; failures are counted per id only.

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'font_catalog.dart';

/// Registers font [bytes] under [family] (the app uses [registerFontWithEngine]).
typedef FontBytesRegistrar = Future<void> Function(Uint8List bytes, String family);

/// Reads the bytes of the imported font [id] (the library's `readFontBytes`).
typedef FontBytesReader = Future<Uint8List> Function(String id);

/// The engine registrar: `ui.loadFontFromList`.
Future<void> registerFontWithEngine(Uint8List bytes, String family) => ui.loadFontFromList(bytes, fontFamily: family);

/// The load state of one imported font.
enum FontLoadState {
  /// Not asked for yet.
  idle,

  /// Reading and registering.
  loading,

  /// Registered: the catalog resolves it.
  loaded,

  /// Reading or registering failed.
  failed,
}

/// Registers imported fonts with the engine (file header).
class FontLoader extends ChangeNotifier {
  /// Creates a loader reading bytes through [read] and registering them through [register].
  FontLoader({required FontBytesReader read, FontBytesRegistrar register = registerFontWithEngine})
      : _read = read,
        _register = register;

  final FontBytesReader _read;
  final FontBytesRegistrar _register;
  final Map<String, FontLoadState> _states = {};
  final Map<String, Future<bool>> _pending = {};
  bool _disposed = false;

  /// The state of [id].
  FontLoadState stateOf(String id) => _states[id] ?? FontLoadState.idle;

  /// Whether [id] is registered.
  bool isLoaded(String id) => _states[id] == FontLoadState.loaded;

  /// The registered ids.
  Set<String> get loaded => {
        for (final e in _states.entries)
          if (e.value == FontLoadState.loaded) e.key,
      };

  /// The ids whose load failed.
  Set<String> get failed => {
        for (final e in _states.entries)
          if (e.value == FontLoadState.failed) e.key,
      };

  /// Loads [id] once (deduplicated); true when it is registered. A failed id stays failed until
  /// [retry].
  Future<bool> ensureLoaded(String id) {
    switch (_states[id]) {
      case FontLoadState.loaded:
        return SynchronousFuture(true);
      case FontLoadState.failed:
        return SynchronousFuture(false);
      case FontLoadState.loading:
        return _pending[id] ?? SynchronousFuture(false);
      case FontLoadState.idle || null:
        return _start(id, () async => _read(id));
    }
  }

  /// Loads every id of [ids] that is not loaded or failed yet.
  Future<void> loadAll(Iterable<String> ids) async {
    await Future.wait([for (final id in ids.toSet()) ensureLoaded(id)]);
  }

  /// Forgets a failure of [id] and loads it again.
  Future<bool> retry(String id) {
    if (_states[id] == FontLoadState.failed) _states.remove(id);
    return ensureLoaded(id);
  }

  /// Registers [bytes] as the font [id] (the import's load check); true when it loaded.
  Future<bool> registerBytes(String id, Uint8List bytes) {
    if (_states[id] == FontLoadState.loaded) return SynchronousFuture(true);
    final pending = _pending[id];
    if (pending != null) return pending;
    return _start(id, () async => bytes);
  }

  /// Drops [id] (after a delete): the catalog stops resolving it.
  void forget(String id) {
    if (_states.remove(id) != null) _notify();
  }

  Future<bool> _start(String id, Future<Uint8List> Function() bytes) {
    _states[id] = FontLoadState.loading;
    _notify();
    final future = () async {
      var ok = false;
      try {
        await _register(await bytes(), FontCatalog.importedFamilyOf(id));
        ok = true;
      } on Object {
        // Reported as a state; the id is not logged (rule 30).
        ok = false;
      }
      _pending.remove(id)?.ignore();
      if (_states[id] == FontLoadState.loading) {
        _states[id] = ok ? FontLoadState.loaded : FontLoadState.failed;
        _notify();
      }
      return ok;
    }();
    _pending[id] = future;
    return future;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
