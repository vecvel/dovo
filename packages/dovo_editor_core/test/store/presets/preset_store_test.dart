// OWNER: AIS-23
//
// FilePresetStore (D-62) over FaultInjectingFs(MemoryStoreFs): save, update, rename, duplicate,
// delete, the 100-preset limit, tolerant reads, read-only newer files, and a crash at every step
// of every operation leaving a valid presets file whose content is the state before or after.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_core/testing.dart';
import 'package:test/test.dart';

const StoreRoots roots = StoreRoots(support: '/mem/support', cache: '/mem/cache', documents: '/mem/documents');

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

  /// A fresh store instance (as after an app restart).
  FilePresetStore store() => FilePresetStore(
        roots: roots,
        fs: fs,
        deleter: deleter,
        clock: () => DateTime.utc(2026, 11, 22, 9, _seed),
        random: Random(_seed++),
      );

  String get path => FilePresetStore.pathOf(roots);

  Map<String, Object?> file() => jsonDecode(utf8.decode(memory.peek(path)!)) as Map<String, Object?>;

  void put(Object json) => memory.putFile(path, utf8.encode(jsonEncode(json)));
}

const SubtitlePresetValues big = SubtitlePresetValues(style: SubtitleStyle(fontSizePt: 64));
const SubtitlePresetValues top = SubtitlePresetValues(position: SubtitlePosition.top);

void main() {
  late World w;
  setUp(() => w = World());

  group('operations', () {
    test('empty at first; save writes the file under presets/ and a new instance reads it', () async {
      final s = w.store();
      expect(await s.list(), isEmpty);
      expect(w.memory.peek(w.path), isNull, reason: 'reading writes nothing');
      final a = await s.save('  Big  text ', big);
      expect(a.name, 'Big text');
      expect(isUserSubtitlePresetId(a.id), isTrue);
      expect((a.builtIn, a.revision, a.values), (false, 1, big));
      expect(w.path, '/mem/support/dovo/editor/presets/subtitle_presets.json');
      final f = w.file();
      expect((f['format'], f['schema']), ('dovo.editor.subtitlePresets', 1));
      expect(await w.store().list(), [a]);
    });

    test('update bumps the revision only when values change; rename keeps it', () async {
      final s = w.store();
      final a = await s.save('A', big);
      expect(await s.update(a.id, big), a);
      final b = await s.update(a.id, top);
      expect((b.revision, b.values), (2, top));
      final c = await s.rename(a.id, 'Renamed');
      expect((c.name, c.revision), ('Renamed', 2));
      expect(await w.store().byId(a.id), c);
    });

    test('duplicate a built-in or a user preset', () async {
      final s = w.store();
      final k = await s.duplicate(BuiltInSubtitlePresets.karaoke.id);
      expect((k.name, k.builtIn, k.values), ('Karaoke copy', false, BuiltInSubtitlePresets.karaoke.values));
      expect(isUserSubtitlePresetId(k.id), isTrue);
      final k2 = await s.duplicate(k.id, name: 'Mine');
      expect((k2.name, k2.values), ('Mine', k.values));
      expect(k2.id, isNot(k.id));
      final long = await s.save('x' * 60, big);
      final longCopy = await s.duplicate(long.id);
      expect(longCopy.name, '${'x' * 55} copy');
      expect((await s.list()).map((p) => p.id), [k.id, k2.id, long.id, longCopy.id]);
    });

    test('delete removes a user preset; unknown ids are a no-op', () async {
      final s = w.store();
      final a = await s.save('A', big);
      final b = await s.save('B', top);
      await s.delete(a.id);
      await s.delete('up_000000000000');
      expect(await s.list(), [b]);
      expect(await w.store().list(), [b]);
    });

    test('byId resolves built-ins and user presets', () async {
      final s = w.store();
      final a = await s.save('A', big);
      expect(await s.byId(BuiltInSubtitlePresets.cinema.id), BuiltInSubtitlePresets.cinema);
      expect(await s.byId(a.id), a);
      expect(await s.byId('up_nope00000000'), isNull);
    });

    test('built-ins are read-only; unknown ids are notFound; names are validated', () async {
      final s = w.store();
      final id = BuiltInSubtitlePresets.minimal.id;
      expect(() => s.update(id, big), throwsArgumentError);
      expect(() => s.rename(id, 'X'), throwsArgumentError);
      expect(() => s.delete(id), throwsArgumentError);
      await expectLater(s.update('up_nope00000000', big), throwsA(isA<StoreFailure>().having((f) => f.kind, 'kind', StoreFailureKind.notFound)));
      await expectLater(s.duplicate('builtin.nope'), throwsA(isA<StoreFailure>()));
      expect(() => s.save(' ', big), throwsArgumentError);
      expect(() => s.save('y' * 61, big), throwsArgumentError);
    });

    test('at most 100 presets', () async {
      final s = w.store();
      for (var i = 0; i < maxUserSubtitlePresets; i++) {
        await s.save('P$i', big);
      }
      await expectLater(s.save('one more', big), throwsA(isA<PresetLimitReached>()));
      await expectLater(s.duplicate(BuiltInSubtitlePresets.cinema.id), throwsA(isA<PresetLimitReached>()));
      expect(await w.store().list(), hasLength(maxUserSubtitlePresets));
    });

    test('concurrent calls are serialized', () async {
      final s = w.store();
      final saved = await Future.wait([for (var i = 0; i < 8; i++) s.save('P$i', big)]);
      expect((await w.store().list()).map((p) => p.id), saved.map((p) => p.id));
    });
  });

  group('reading', () {
    test('bad entries are dropped, good ones kept (duplicates keep the first)', () async {
      final good = SubtitlePreset(id: 'up_A1b2C3d4E5f6', name: 'Good', values: big, updatedAt: DateTime.utc(2026));
      w.put({
        'format': FilePresetStore.format,
        'schema': 1,
        'presets': [
          good.toJson(),
          {'id': 'up_bad', 'name': 'x', 'rev': 1, 'values': big.toJson()},
          {...good.toJson(), 'name': 'Duplicate'},
          42,
        ],
      });
      expect(await w.store().list(), [good]);
    });

    test('a corrupt file reads as empty and the next save replaces it', () async {
      w.memory.putFile(w.path, utf8.encode('{"format":"dovo.editor.subtitlePresets","sch'));
      final s = w.store();
      expect(await s.list(), isEmpty);
      final a = await s.save('A', big);
      expect(await w.store().list(), [a]);
    });

    test('a file of another format is not read', () async {
      w.put({'format': 'something.else', 'schema': 1, 'presets': <Object?>[]});
      expect(await w.store().list(), isEmpty);
    });

    test('a newer schema is read best effort and never written', () async {
      final good = SubtitlePreset(id: 'up_A1b2C3d4E5f6', name: 'Good', values: big, updatedAt: DateTime.utc(2026));
      w.put({'format': FilePresetStore.format, 'schema': 2, 'presets': [good.toJson()], 'future': true});
      final s = w.store();
      expect(await s.list(), [good]);
      await expectLater(s.save('B', big), throwsA(isA<StoreFailure>().having((f) => f.kind, 'kind', StoreFailureKind.newerSchema)));
      await expectLater(s.delete(good.id), throwsA(isA<StoreFailure>()));
      expect(w.file()['future'], isTrue);
    });

    test('the file holds no paths', () async {
      await w.store().save('A', big);
      expect(utf8.decode(w.memory.peek(w.path)!), isNot(contains('/mem/')));
    });
  });

  group('crash at every step leaves a valid presets file', () {
    // Each operation gets the store that ran the previous ones and the ids they produced.
    final ops = <String, Future<void> Function(FilePresetStore s, List<String> ids)>{
      'save first': (s, ids) async => ids.add((await s.save('A', big)).id),
      'save second': (s, ids) async => ids.add((await s.save('B', top)).id),
      'update': (s, ids) async => s.update(ids[0], top),
      'rename': (s, ids) async => s.rename(ids[1], 'B2'),
      'duplicate': (s, ids) async => ids.add((await s.duplicate(BuiltInSubtitlePresets.tiktokBold.id)).id),
      'delete': (s, ids) async => s.delete(ids[0]),
    };
    final names = ops.keys.toList();

    for (var o = 0; o < names.length; o++) {
      test(names[o], () async {
        var completedAt = 0;
        for (var step = 1; step < 20 && completedAt == 0; step++) {
          for (final torn in TornWrite.values) {
            final world = World();
            final ids = <String>[];
            final s = world.store();
            for (var k = 0; k < o; k++) {
              await ops[names[k]]!(s, ids);
            }
            final before = await world.store().list();
            final idsBefore = [...ids];
            // The "after" state, computed on a twin world without faults.
            final twin = World();
            final twinIds = <String>[];
            final ts = twin.store();
            for (var k = 0; k <= o; k++) {
              await ops[names[k]]!(ts, twinIds);
            }

            world.fs.reset();
            world.fs.crashAtStep(step, torn: torn);
            var crashed = false;
            try {
              await ops[names[o]]!(s, ids);
            } on SimulatedCrash {
              crashed = true;
            }
            world.fs.restart();
            if (!crashed) {
              completedAt = step;
              break;
            }
            final after = await world.store().list();
            final summary = after.map((p) => (p.name, p.revision, p.values)).toList();
            final beforeSummary = before.map((p) => (p.name, p.revision, p.values)).toList();
            final twinSummary = (await ts.list()).map((p) => (p.name, p.revision, p.values)).toList();
            expect(summary, anyOf(equals(beforeSummary), equals(twinSummary)), reason: 'step $step ${torn.name}');
            // Presets that existed before keep their ids whichever state survived.
            final afterIds = after.map((p) => p.id).toSet();
            expect(afterIds, containsAll(before.map((p) => p.id).where((id) => names[o] != 'delete' || id != idsBefore[0])));
            // The file itself is readable through AtomicFile whenever any preset exists.
            if (after.isNotEmpty) {
              final read = await AtomicFile(fs: world.fs).read(world.path, isValid: (b) => _valid(b));
              expect(read.bytes, isNotEmpty);
            }
            // And the store keeps working.
            final next = await world.store().save('after crash', big);
            expect((await world.store().list()).last, next);
          }
        }
        expect(completedAt, greaterThan(1), reason: 'the operation must take steps');
      });
    }
  });
}

bool _valid(Uint8List b) {
  try {
    final j = jsonDecode(utf8.decode(b));
    return j is Map<String, Object?> && j['format'] == FilePresetStore.format;
  } on Object {
    return false;
  }
}
