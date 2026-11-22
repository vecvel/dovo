// OWNER: AIS-23
//
// FileFontLibraryStore (D-61) over FaultInjectingFs(MemoryStoreFs): import (validation, hashing,
// dedupe, limits, load check), inspect, rename, delete, usage counting across fake projects,
// recovery of leftovers, and a crash at every step of every operation leaving a valid index.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:danaview_editor_core/src/formats/sfnt_inspector.dart';
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_core/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../formats/sfnt/support/sfnt_builder.dart';

const StoreRoots roots = StoreRoots(support: '/mem/support', cache: '/mem/cache', documents: '/mem/documents');

Uint8List fixture(String name) => File(p.join('test', 'fixtures', 'fonts', name)).readAsBytesSync();

final class World {
  World() {
    for (final d in [roots.support, roots.cache, roots.documents]) {
      memory.mkdirs(d);
    }
  }

  final MemoryStoreFs memory = MemoryStoreFs(clock: () => DateTime.utc(2026, 11, 22, 9));
  late final FaultInjectingFs fs = FaultInjectingFs(memory);
  late final OwnedFileDeleter deleter = OwnedFileDeleter(roots, fs: fs, assertOnViolation: false);
  int _seed = 1;

  FileFontLibraryStore store() => FileFontLibraryStore(
        roots: roots,
        fs: fs,
        deleter: deleter,
        clock: () => DateTime.utc(2026, 11, 22, 10, _seed),
        random: Random(_seed++),
      );

  String get dir => FileFontLibraryStore.directoryOf(roots);
  String get index => p.join(dir, 'index.json');

  /// Places [bytes] as a picked file under work/picks/ and returns its path.
  String pick(String name, List<int> bytes) {
    final path = p.join(roots.picksDir, name);
    memory.putFile(path, bytes);
    return path;
  }

  List<String> libraryFiles() => [
        for (final f in memory.filePaths)
          if (p.dirname(f) == dir) p.basename(f),
      ];

  void refs(String projectId, Object json) =>
      memory.putFile(p.join(roots.projectDir(projectId), 'refs.json'), utf8.encode(jsonEncode(json)));
}

String sha(List<int> b) => sha256.convert(b).toString();

Uint8List fontNamed(String family) => buildSfnt(SfntRecipe(family: family));

void main() {
  late World w;
  setUp(() => w = World());

  group('import', () {
    test('a valid font is copied under its hash, indexed, and gets a usr_ id', () async {
      final bytes = fixture('minimal.ttf');
      final s = w.store();
      final r = await s.importFile(w.pick('Picked Font.ttf', bytes));
      expect(r, isA<FontImported>());
      final font = (r as FontImported).font;
      expect(r.duplicate, isFalse);
      expect(font.sha256, sha(bytes));
      expect(font.id, 'usr_${sha(bytes).substring(0, 16)}');
      expect(isImportedFontId(font.id), isTrue);
      expect(font.displayName, 'Danaview Minimal');
      expect(font.sizeBytes, bytes.length);
      expect(font.info.family, 'Danaview Minimal');
      expect(font.importedAt.isUtc, isTrue);
      expect(w.libraryFiles()..sort(), ['${sha(bytes)}.ttf', 'index.json']);
      expect(w.memory.peek(p.join(w.dir, '${sha(bytes)}.ttf')), bytes);
      expect(w.memory.peek(p.join(roots.picksDir, 'Picked Font.ttf')), bytes, reason: 'the pick is only read');
      expect(await w.store().list(), [font], reason: 'a new instance reads the index');
    });

    test('CFF fonts are stored as .otf; display names default to family + style', () async {
      final r = await w.store().importFile(w.pick('a.otf', fixture('minimal-bold-italic.otf'))) as FontImported;
      expect(r.font.fileName, endsWith('.otf'));
      expect(r.font.displayName, 'Danaview Minimal Bold Italic');
    });

    test('a given display name is used (cleaned)', () async {
      final r = await w.store().importFile(w.pick('a.ttf', fixture('minimal.ttf')), displayName: '  Brand   Sans ') as FontImported;
      expect(r.font.displayName, 'Brand Sans');
    });

    test('the same file twice is deduplicated by hash', () async {
      final s = w.store();
      final a = await s.importFile(w.pick('one.ttf', fixture('minimal.ttf'))) as FontImported;
      final b = await s.importFile(w.pick('two.TTF', fixture('minimal.ttf'))) as FontImported;
      expect(b.duplicate, isTrue);
      expect(b.font, a.font);
      expect(await s.list(), hasLength(1));
      expect(w.libraryFiles(), hasLength(2), reason: 'one font file + index');
    });

    test('rejections: type, size, inspector errors, load check', () async {
      final s = w.store();
      Future<FontImportRejected> rejected(String name, List<int> bytes, {FontLoadCheck? canLoad, String? fileName}) async {
        final r = await s.importFile(w.pick(name, bytes), canLoad: canLoad, fileName: fileName);
        expect(r, isA<FontImportRejected>());
        return r as FontImportRejected;
      }

      expect((await rejected('a.woff', fixture('minimal.ttf'))).reason, FontImportFailure.unsupportedType);
      expect((await rejected('a', fixture('minimal.ttf'))).reason, FontImportFailure.unsupportedType);
      final ttc = Uint8List(64)..setAll(0, ascii.encode('ttcf'));
      final c = await rejected('c.ttf', ttc);
      expect((c.reason, c.sfnt?.code), (FontImportFailure.unsupportedType, SfntErrorCode.fontCollection));
      final broken = Uint8List.fromList(fixture('minimal.ttf'));
      final (offset, _) = tableLocation(broken, 'name');
      broken[offset + 3] ^= 0x10;
      final b = await rejected('b.ttf', broken);
      expect((b.reason, b.sfnt), (FontImportFailure.invalidFont, const SfntError(SfntErrorCode.badChecksum, 'name')));
      final big = Uint8List(maxFontFileBytes + 1)..setAll(0, ascii.encode('OTTO'));
      expect((await rejected('big.otf', big)).reason, FontImportFailure.tooLarge);
      var loadCalls = 0;
      final l = await rejected('ok.ttf', fixture('minimal.ttf'), canLoad: (bytes) async {
        loadCalls++;
        expect(bytes, fixture('minimal.ttf'));
        return false;
      });
      expect((l.reason, loadCalls), (FontImportFailure.loadFailed, 1));
      expect(await s.list(), isEmpty);
      expect(w.libraryFiles(), isEmpty, reason: 'nothing was written');
      // The original file name decides the type when the pick path has none.
      expect(await s.importFile(w.pick('pick-123', fixture('minimal.ttf')), fileName: 'Font.TTF'), isA<FontImported>());
    });

    test('a missing pick is a StoreFailure', () async {
      await expectLater(w.store().importFile(p.join(roots.picksDir, 'gone.ttf')),
          throwsA(isA<StoreFailure>().having((f) => f.kind, 'kind', StoreFailureKind.notFound)));
    });

    test('at most 200 fonts; a duplicate of a stored font is still found when full', () async {
      final s = w.store();
      final first = fontNamed('Family 0');
      for (var i = 0; i < maxLibraryFonts; i++) {
        final r = await s.importFile(w.pick('f$i.ttf', i == 0 ? first : fontNamed('Family $i')));
        expect(r, isA<FontImported>(), reason: '$i');
      }
      final full = await s.importFile(w.pick('extra.ttf', fontNamed('Family extra')));
      expect((full as FontImportRejected).reason, FontImportFailure.libraryFull);
      expect(await s.importFile(w.pick('again.ttf', first)), isA<FontImported>().having((r) => r.duplicate, 'duplicate', isTrue));
      final inspected = await s.inspectFile(w.pick('extra2.ttf', fontNamed('Family extra')));
      expect((inspected as FontImportRejected).reason, FontImportFailure.libraryFull);
      expect(await w.store().list(), hasLength(maxLibraryFonts));
    });
  });

  group('inspect', () {
    test('reports restricted embedding and an existing copy without writing', () async {
      final s = w.store();
      final r = await s.inspectFile(w.pick('r.ttf', fixture('restricted.ttf'))) as FontInspected;
      expect(r.candidate.info.embeddingRestricted, isTrue);
      expect(r.existing, isNull);
      expect(r.candidate.id, 'usr_${sha(fixture('restricted.ttf')).substring(0, 16)}');
      expect(w.libraryFiles(), isEmpty);
      final imported = await s.importFile(w.pick('r.ttf', fixture('restricted.ttf'))) as FontImported;
      final again = await s.inspectFile(w.pick('r2.ttf', fixture('restricted.ttf'))) as FontInspected;
      expect(again.existing, imported.font);
    });

    test('rejections match import', () async {
      final r = await w.store().inspectFile(w.pick('a.txt', [1, 2, 3]));
      expect((r as FontImportRejected).reason, FontImportFailure.unsupportedType);
    });
  });

  group('rename and delete', () {
    test('rename changes only the display name and persists', () async {
      final s = w.store();
      final font = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final renamed = await s.rename(font.id, ' House  Font ');
      expect(renamed.displayName, 'House Font');
      expect((renamed.id, renamed.sha256, renamed.info), (font.id, font.sha256, font.info));
      expect(await w.store().byId(font.id), renamed);
      expect(() => s.rename(font.id, '  '), throwsArgumentError);
      expect(() => s.rename(font.id, 'z' * 61), throwsArgumentError);
      await expectLater(s.rename('usr_0000000000000000', 'X'),
          throwsA(isA<StoreFailure>().having((f) => f.kind, 'kind', StoreFailureKind.notFound)));
    });

    test('delete removes the entry and the file; unknown ids are a no-op', () async {
      final s = w.store();
      final a = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final b = (await s.importFile(w.pick('b.ttf', fixture('arabic-latin.ttf'))) as FontImported).font;
      await s.delete(a.id);
      await s.delete('usr_0000000000000000');
      expect(await s.list(), [b]);
      expect(w.libraryFiles().where((f) => !f.startsWith('index.json')), [b.fileName]);
      expect(await w.store().list(), [b]);
      await expectLater(s.readFontBytes(a.id), throwsA(isA<StoreFailure>()));
    });

    test('readFontBytes returns the stored bytes', () async {
      final s = w.store();
      final a = (await s.importFile(w.pick('a.ttf', fixture('BebasNeue-Regular.ttf'))) as FontImported).font;
      expect(await w.store().readFontBytes(a.id), fixture('BebasNeue-Regular.ttf'));
    });
  });

  group('usage', () {
    test('counts projects per font from refs.json; old and broken files count nothing', () async {
      const f1 = 'usr_0123456789abcdef', f2 = 'usr_fedcba9876543210';
      w.refs('pr_a', {'v': 1, 'managed': <Object?>[], 'derived': <Object?>[], 'grants': <Object?>[], 'bookmarks': <Object?>[], 'fonts': [f1, f2]});
      w.refs('pr_b', {'v': 1, 'managed': <Object?>[], 'derived': <Object?>[], 'grants': <Object?>[], 'bookmarks': <Object?>[], 'fonts': [f1, 'inter', '../x']});
      w.refs('pr_c', {'v': 1, 'managed': <Object?>[], 'derived': <Object?>[], 'grants': <Object?>[], 'bookmarks': <Object?>[]}); // written by 1.1
      w.memory.putFile(p.join(roots.projectDir('pr_d'), 'refs.json'), utf8.encode('{not json'));
      w.memory.mkdirs(roots.projectDir('pr_e')); // no refs.json
      expect(await w.store().usage(), {f1: 2, f2: 1});
    });

    test('no projects directory: no usage', () async {
      expect(await w.store().usage(), isEmpty);
    });
  });

  group('index', () {
    test('holds ids, hashes and metadata but no paths', () async {
      await w.store().importFile(w.pick('Secret Name.ttf', fixture('minimal.ttf')));
      final text = utf8.decode(w.memory.peek(w.index)!);
      final j = jsonDecode(text) as Map<String, Object?>;
      expect((j['format'], j['schema']), ('danaview.editor.fontLibrary', 1));
      expect(text, isNot(contains('/mem/')));
      expect(text, isNot(contains('Secret Name')));
      expect(text, isNot(contains('picks')));
    });

    test('a newer schema is read best effort and never written', () async {
      final s = w.store();
      final font = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final j = jsonDecode(utf8.decode(w.memory.peek(w.index)!)) as Map<String, Object?>;
      w.memory.putFile(w.index, utf8.encode(jsonEncode({...j, 'schema': 2})));
      final n = w.store();
      expect(await n.list(), [font]);
      await expectLater(n.rename(font.id, 'X'), throwsA(isA<StoreFailure>().having((f) => f.kind, 'kind', StoreFailureKind.newerSchema)));
      await expectLater(n.importFile(w.pick('b.ttf', fixture('arabic-latin.ttf'))), throwsA(isA<StoreFailure>()));
    });
  });

  group('recovery', () {
    test('leftover .part files and unlisted font files are removed on load', () async {
      final s = w.store();
      final font = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final orphan = fixture('arabic-latin.ttf');
      w.memory.putFile(p.join(w.dir, '${sha(orphan)}.ttf'), orphan);
      w.memory.putFile(p.join(w.dir, '.part-0000abcd'), [1, 2, 3]);
      w.memory.putFile(p.join(w.dir, 'notes.txt'), [1]); // not ours to judge: left alone
      expect(await w.store().list(), [font]);
      expect(w.libraryFiles().where((f) => !f.startsWith('index.json')).toSet(), {font.fileName, 'notes.txt'});
    });

    test('entries whose file is gone are dropped (and the index rewritten)', () async {
      final s = w.store();
      final a = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final b = (await s.importFile(w.pick('b.ttf', fixture('arabic-latin.ttf'))) as FontImported).font;
      await w.fs.delete(p.join(w.dir, a.fileName));
      expect(await w.store().list(), [b]);
      final j = jsonDecode(utf8.decode(w.memory.peek(w.index)!)) as Map<String, Object?>;
      expect((j['fonts']! as List<Object?>), hasLength(1));
    });

    test('no valid index: rebuilt from the font files; files that fail their check are removed', () async {
      final s = w.store();
      final a = (await s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))) as FontImported).font;
      final b = (await s.importFile(w.pick('b.otf', fixture('minimal-bold-italic.otf'))) as FontImported).font;
      final bogus = Uint8List.fromList(fixture('restricted.ttf'))..[200] ^= 0xFF;
      w.memory.putFile(p.join(w.dir, '${sha(bogus)}.ttf'), bogus); // fails inspection
      final mislabelled = fixture('arabic-latin.ttf');
      w.memory.putFile(p.join(w.dir, '${'0' * 64}.ttf'), mislabelled); // name is not its hash
      w.memory.putFile(w.index, utf8.encode('garbage'));
      for (final f in w.memory.filePaths.where((f) => f.startsWith('${w.index}.'))) {
        w.memory.putFile(f, utf8.encode('garbage'));
      }
      final rebuilt = await w.store().list();
      expect(rebuilt.map((f) => f.id).toSet(), {a.id, b.id});
      expect(rebuilt.firstWhere((f) => f.id == b.id).displayName, 'Danaview Minimal Bold Italic');
      expect(w.libraryFiles().where((f) => f != 'index.json' && !f.startsWith('index.json.')).toSet(), {a.fileName, b.fileName});
      expect(await w.store().list(), hasLength(2), reason: 'the rebuilt index was written');
    });
  });

  group('crash at every step leaves a valid index', () {
    final ops = <String, Future<void> Function(FileFontLibraryStore s, World w)>{
      'first import': (s, w) => s.importFile(w.pick('a.ttf', fixture('minimal.ttf'))),
      'second import': (s, w) => s.importFile(w.pick('b.otf', fixture('minimal-bold-italic.otf'))),
      'rename': (s, w) async => s.rename(importedFontIdOf(sha(fixture('minimal.ttf'))), 'Renamed'),
      'third import': (s, w) => s.importFile(w.pick('c.ttf', fixture('arabic-latin.ttf'))),
      'delete': (s, w) => s.delete(importedFontIdOf(sha(fixture('minimal-bold-italic.otf')))),
    };
    final names = ops.keys.toList();

    List<(String, String)> summary(List<LibraryFont> fonts) => [for (final f in fonts) (f.id, f.displayName)];

    for (var o = 0; o < names.length; o++) {
      test(names[o], () async {
        var completedAt = 0;
        for (var step = 1; step < 24 && completedAt == 0; step++) {
          for (final torn in TornWrite.values) {
            final world = World();
            final s = world.store();
            for (var k = 0; k < o; k++) {
              await ops[names[k]]!(s, world);
            }
            final before = summary(await world.store().list());
            final twin = World();
            final ts = twin.store();
            for (var k = 0; k <= o; k++) {
              await ops[names[k]]!(ts, twin);
            }
            final after = summary(await ts.list());

            world.fs.reset();
            world.fs.crashAtStep(step, torn: torn);
            var crashed = false;
            try {
              await ops[names[o]]!(s, world);
            } on SimulatedCrash {
              crashed = true;
            }
            world.fs.restart();
            if (!crashed) {
              completedAt = step;
              break;
            }
            final fresh = world.store();
            final now = await fresh.list();
            expect(summary(now), anyOf(equals(before), equals(after)), reason: 'step $step ${torn.name}');
            // Exactly the listed fonts are on disk, each with its bytes.
            final fontFiles = world.libraryFiles().where((f) => f.endsWith('.ttf') || f.endsWith('.otf')).toSet();
            expect(fontFiles, {for (final f in now) f.fileName}, reason: 'step $step ${torn.name}');
            for (final f in now) {
              expect(sha(await fresh.readFontBytes(f.id)), f.sha256);
            }
            expect(world.libraryFiles().where((f) => f.startsWith('.part-')), isEmpty);
            if (now.isNotEmpty) {
              final read = await AtomicFile(fs: world.fs).read(world.index, isValid: (b) => utf8.decode(b, allowMalformed: true).startsWith('{"format"'));
              expect(read.bytes, isNotEmpty);
            }
            // And the library keeps working.
            final r = await fresh.importFile(world.pick('z.ttf', fontNamed('After crash')));
            expect(r, isA<FontImported>());
            expect(await world.store().list(), hasLength(now.length + 1));
          }
        }
        expect(completedAt, greaterThan(1), reason: 'the operation must take steps');
      });
    }
  });
}
