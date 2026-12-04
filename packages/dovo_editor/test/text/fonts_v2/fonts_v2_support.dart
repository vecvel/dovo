// OWNER: AIS-25
//
// Helpers of the fonts v2 tests (AI_STUDIO_PLAN AIS-25): an in-memory font library
// (`FileFontLibraryStore` over `MemoryStoreFs`), the AIS-23 fixture fonts (read from
// dovo_editor_core's test fixtures; Bebas Neue is OFL, its licence sits beside it), a fake
// picker environment, a recording font registrar, and the provider overrides that turn fonts v2 on
// for a harness.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor/src/app/editor_availability.dart';
import 'package:dovo_editor/src/app/editor_providers.dart';
import 'package:dovo_editor/src/editor/text/font_import_flow.dart';
import 'package:dovo_editor/src/editor/text/font_library_controller.dart';
import 'package:dovo_editor/src/editor/text/font_loader.dart';
import 'package:dovo_editor_core/model.dart' show MediaOrigin, PickedMedia;
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_core/testing.dart' show MemoryStoreFs;
import 'package:dovo_editor_engine_api/testing.dart' show FakeMediaPicker;
import 'package:path/path.dart' as p;

/// Roots of the in-memory library.
const StoreRoots fontRoots = StoreRoots(support: '/mem/support', cache: '/mem/cache', documents: '/mem/documents');

/// Bytes of the AIS-23 fixture [name] (`minimal.ttf`, `restricted.ttf`, `BebasNeue-Regular.ttf`, …).
Uint8List fontFixture(String name) => File(p.join('..', 'dovo_editor_core', 'test', 'fixtures', 'fonts', name)).readAsBytesSync();

/// Turns fonts v2 on for the current test (it rides `DOVO_AUTO_CAPTIONS`).
void enableFontsV2() {
  EditorFlags.debugAutoCaptionsOverride = true;
  addTearDown(() => EditorFlags.debugAutoCaptionsOverride = null);
}

/// A registrar that records registrations and can fail.
final class RecordingRegistrar {
  /// Families registered, in order.
  final List<String> families = [];

  /// Bytes registered per family.
  final Map<String, Uint8List> bytes = {};

  /// Whether registrations fail.
  bool fail = false;

  /// The registrar.
  Future<void> call(Uint8List data, String family) async {
    if (fail) throw StateError('load failed');
    families.add(family);
    bytes[family] = data;
  }
}

/// An in-memory font world: library store, picker environment and registrar.
final class FontWorld {
  /// Creates the world.
  FontWorld() {
    for (final d in [fontRoots.support, fontRoots.cache, fontRoots.documents, fontRoots.picksDir]) {
      fs.mkdirs(d);
    }
  }

  /// The file system.
  final MemoryStoreFs fs = MemoryStoreFs(clock: () => DateTime.utc(2026, 11, 22, 9));

  /// The only delete path.
  late final OwnedFileDeleter deleter = OwnedFileDeleter(fontRoots, fs: fs, assertOnViolation: false);

  /// The library.
  late final FileFontLibraryStore store = FileFontLibraryStore(roots: fontRoots, fs: fs, deleter: deleter, clock: () => DateTime.utc(2026, 11, 22, 10));

  /// The picker.
  final FakeMediaPicker picker = FakeMediaPicker();

  /// The registrar.
  final RecordingRegistrar registrar = RecordingRegistrar();

  /// `materializePick` calls (content:// picks).
  final List<String> materialized = [];

  /// The import environment.
  late final FontImportEnvironment env = FontImportEnvironment(
    picker: picker,
    picksDir: fontRoots.picksDir,
    deleter: deleter,
    materialize: (picked, intoDir) async {
      materialized.add(picked.uri);
      final path = p.join(intoDir, 'materialized-${materialized.length}.bin');
      fs.putFile(path, _content[picked.uri]!);
      return path;
    },
  );

  final Map<String, List<int>> _content = {};

  /// Scripts the next pick: a temporary copy under work/picks/ named [name] with [bytes]
  /// ([sizeHint] overrides the reported size).
  PickedMedia nextPick(String name, List<int> bytes, {int? sizeHint, bool contentUri = false}) {
    final PickedMedia pick;
    if (contentUri) {
      final uri = 'content://provider/doc/${_content.length}';
      _content[uri] = bytes;
      pick = PickedMedia(uri: uri, displayName: name, sizeBytes: sizeHint ?? bytes.length);
    } else {
      final path = p.join(fontRoots.picksDir, 'pick-${fs.filePaths.length}-$name');
      fs.putFile(path, bytes);
      pick = PickedMedia(uri: path, displayName: name, origin: MediaOrigin.files, isTemporaryCopy: true, sizeBytes: sizeHint ?? bytes.length);
    }
    picker.nextPicks = [pick];
    return pick;
  }

  /// Writes a project's `refs.json` listing [fonts].
  void projectUsing(String projectId, Set<String> fonts) => fs.putFile(
        p.join(fontRoots.projectDir(projectId), 'refs.json'),
        utf8.encode(jsonEncode({
          'v': 1,
          'managed': <Object?>[],
          'derived': <Object?>[],
          'grants': <Object?>[],
          'bookmarks': <Object?>[],
          'fonts': fonts.toList()..sort(),
        })),
      );

  /// Imports [name] straight into the library (no flow) and returns it.
  Future<LibraryFont> seed(String name, {String? displayName}) async {
    final path = p.join(fontRoots.picksDir, 'seed-$name');
    fs.putFile(path, fontFixture(name));
    final r = await store.importFile(path, fileName: name, displayName: displayName);
    return (r as FontImported).font;
  }

  /// Provider overrides turning on the library, the import environment and the registrar.
  List<Override> get overrides => [
        fontLibraryProvider.overrideWithValue(store),
        fontImportEnvironmentProvider.overrideWithValue(env),
        fontRegistrarProvider.overrideWithValue(registrar.call),
      ];
}

/// Whether [registrar] registered the imported font [id].
bool registered(RecordingRegistrar registrar, String id) => registrar.families.contains('dovo_imported_$id');

/// Lets the library's futures (memory fs, microtasks) settle inside a widget test.
Future<void> settleLibrary(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
}

/// The load state of [id] in [c].
FontLoadState loadStateIn(ProviderContainer c, String id) => c.read(fontLibraryControllerProvider).loadStateOf(id);
