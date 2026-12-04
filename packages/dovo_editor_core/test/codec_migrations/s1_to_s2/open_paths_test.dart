// OWNER: AIS-04
//
// Opening across the schema-2 bump (AI_STUDIO_PLAN D-53, ARCH v1.2 V2-03 and V2-V17):
// - this build classifies s1 documents `needsMigration` and s2 documents `current`;
// - a 1.1.x build (writes and reads schema 1, `supportedMinReader` 1) classifies a schema-2 header
//   `readOnlyNewer` from the header alone, and its frozen decoder (support/v11_decoder.dart) opens
//   every s2 fixture, including the reserved `ph`, `bt`, `e` and `lane` keys, without failing:
//   plain cue text, no styling, nothing in the document touched;
// - the repository opens a v1.1 document with `migratedFrom: 1`, never writes on open, and the
//   first save keeps `backups/pre-migration-s1.dnproj` and writes schema 2.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/codec.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_core/testing.dart';
import 'package:dovo_render/plan.dart';

import '../../codec/rich_cues/support/rich_projects.dart';
import '../../store/repository/support/repo_support.dart';
import '../support/fixtures.dart';
import 'support/v11_decoder.dart';

/// What a 1.1.x build knows: schema 1, no migrations, minReader 1.
final Migrations _v11 = Migrations(const [], target: 1, supportedMinReader: 1);

Uint8List _header({required int schema, required int minReader, List<int> tail = const []}) => Uint8List.fromList([
      ...utf8.encode(jsonEncode({'format': projectFormatName, 'schema': schema, 'minReader': minReader})),
      0x0A,
      ...tail,
    ]);

void main() {
  test('this build writes schema 2 with minReader 1', () {
    expect(currentProjectSchema, 2);
    expect(currentProjectMinReader, 1);
    expect(projectMigrations.target, 2);
    expect(projectMigrations.supportedMinReader, 2);
  });

  group('classification from the header alone', () {
    test('a schema-2 header classified with supported = 1 gives readOnlyNewer (header only)', () {
      final garbage = [0xFF, 0xFE, ...utf8.encode('{"tracks":[{"oops'), ...List.filled(1 << 16, 0xC3)];
      expect(_v11.classifyDocument(_header(schema: 2, minReader: 1, tail: garbage)), SchemaCompatibility.readOnlyNewer);
      expect(_v11.classify(schema: currentProjectSchema, minReader: currentProjectMinReader), SchemaCompatibility.readOnlyNewer);
      for (final spec in allFixtures.where((s) => s.schema == 2)) {
        expect(_v11.classifyDocument(readDocument(spec)), SchemaCompatibility.readOnlyNewer, reason: spec.name);
      }
    });

    test('this build: s1 needs migration, s2 is current, a later schema is read-only or blocked', () {
      expect(projectMigrations.classifyDocument(_header(schema: 1, minReader: 1, tail: [0xFF])), SchemaCompatibility.needsMigration);
      expect(projectMigrations.classifyDocument(_header(schema: 2, minReader: 1, tail: [0xFF])), SchemaCompatibility.current);
      expect(projectMigrations.classifyDocument(_header(schema: 3, minReader: 2, tail: [0xFF])), SchemaCompatibility.readOnlyNewer);
      expect(projectMigrations.classifyDocument(_header(schema: 3, minReader: 3, tail: [0xFF])), SchemaCompatibility.needsNewerApp);
      for (final spec in allFixtures) {
        final expected = switch (spec.schema) {
          0 => SchemaCompatibility.unsupportedOld,
          1 => SchemaCompatibility.needsMigration,
          _ => SchemaCompatibility.current,
        };
        expect(projectMigrations.classifyDocument(readDocument(spec)), expected, reason: 's${spec.schema}/${spec.name}');
      }
    });
  });

  group('a 1.1.x decoder opens schema 2 read-only (V2-V17)', () {
    for (final spec in allFixtures.where((s) => s.schema == 2)) {
      test('s2/${spec.name}', () {
        final doc = DnprojFormat.parse(readDocument(spec));
        expect(doc.header.minReader, 1);
        final body = jsonDecode(utf8.decode(doc.body)) as Map<String, Object?>;
        final snapshot = jsonEncode(body);
        final old = decodeAsV11(body);
        final now = ProjectJsonCodec().decodeJson(body);
        expect(jsonEncode(body), snapshot, reason: 'decoding never touches the document');

        // Same structure, plain text, no styling; only enum values 1.1.x lacks are reported.
        expect(old.project.tracks.map((t) => t.id), now.project.tracks.map((t) => t.id));
        expect(old.project.pool.assets.keys, now.project.pool.assets.keys);
        for (final (t, track) in old.project.tracks.indexed) {
          final current = now.project.tracks[t];
          expect(track.items.map((i) => i.id), current.items.map((i) => i.id));
          for (final (k, item) in track.items.indexed) {
            if (item is! SubtitleCue) continue;
            final c = current.items[k] as SubtitleCue;
            expect(item.text, c.text, reason: 'the 1.1.x app shows the plain text');
            expect(item.isRich, isFalse);
            expect(item.origin, c.origin == CueOrigin.translated ? CueOrigin.manual : c.origin);
          }
          if (track.subtitle != null) {
            expect(track.subtitle!.speakers, isEmpty);
            expect(track.subtitle!.karaoke, KaraokeSettings.off);
          }
        }
        for (final w in old.warnings) {
          expect(w.code, ProjectCodecWarnings.unknownEnum, reason: '$w: only new enum values, never a failure');
        }
      });
    }

    test('the reserved keys are where a 1.1.x reader ignores them (object keys, never inside [t, v] pairs)', () {
      final spec = allFixtures.firstWhere((s) => s.schema == 2 && s.name == 'reserved_keys');
      final body = jsonDecode(utf8.decode(DnprojFormat.parse(readDocument(spec)).body)) as Map<String, Object?>;
      final tracks = (body['tracks']! as List<Object?>).cast<Map<String, Object?>>();
      final clip = (tracks.first['items']! as List<Object?>).first! as Map<String, Object?>;
      expect(clip.keys, containsAll(['kf', 'e', 'ph', 'bt']));
      for (final keys in (clip['kf']! as Map<String, Object?>).values) {
        for (final k in keys! as List<Object?>) {
          expect(k, hasLength(2));
        }
      }
      expect((tracks.firstWhere((t) => t['kind'] == 'subtitle')['sub']! as Map<String, Object?>)['lane'], isNotNull);
      final old = decodeAsV11(body).project;
      final kept = (old.tracks.first.items.first as MediaClip).keyframes;
      expect(kept.byChannel.keys, ['transform.scale'], reason: 'the keyframes themselves still open in 1.1.x');
    });

    test('100 random rich projects open in 1.1.x without failing', () {
      final codec = ProjectJsonCodec();
      for (var seed = 0; seed < 100; seed++) {
        final project = randomRichProject(seed, items: 40);
        final body = withReservedKeys(jsonDecode(codec.encode(project)) as Map<String, Object?>);
        final old = decodeAsV11(body);
        for (final w in old.warnings) {
          expect(w.code, ProjectCodecWarnings.unknownEnum, reason: 'seed $seed: $w');
        }
        expect(old.project.index.itemCount, project.index.itemCount, reason: 'seed $seed');
      }
    });
  });

  group('repository: opening a v1.1 project', () {
    test('migratedFrom 1, opening never writes, first save backs up the s1 original and writes schema 2', () async {
      final timers = FakeTimers();
      final fixture = File('$projectFixtureRoot/s1/kitchen_sink.dnproj').readAsBytesSync();
      final id = jsonDecode(utf8.decode(DnprojFormat.parse(fixture).body))['id'] as String;
      final r = InMemoryProjectRepository(ids: SeededIdGenerator(8), clock: timers.clock, timer: timers.call);
      final repo = FileProjectRepository(
        roots: r.inner.roots,
        fs: r.fs,
        deleter: r.inner.deleter,
        useIsolates: false,
        ids: SeededIdGenerator(9),
        clock: timers.clock,
        timer: timers.call,
      );
      r.memory.putFile(mainOf(r.inner.roots, id), fixture);
      final before = r.fs.log.length;
      final loaded = await repo.open(ProjectId(id));
      expect(loaded.migratedFrom, 1);
      expect(loaded.readOnly, isFalse);
      expect(r.fs.log.skip(before), isEmpty, reason: 'opening never writes');
      final cue = loaded.project.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.first as SubtitleCue;
      expect(cue.text, 'Hello there');
      expect(cue.spans.single.style.italic, isTrue);

      final s = EditSession(loaded.project, clock: timers.clock);
      edit(s);
      await repo.save(s, reason: SaveReason.manual);
      final backup = p.join(r.inner.roots.projectDir(id), 'backups', 'pre-migration-s1.dnproj');
      expect(r.memory.peek(backup), fixture);
      final header = await DnprojFiles(fs: r.fs).readHeader(mainOf(r.inner.roots, id));
      expect(header.schema, 2);
      expect(header.minReader, 1);
      await repo.close(ProjectId(id));

      final again = await repo.open(ProjectId(id));
      expect(again.migratedFrom, isNull);
      expect((again.project.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.first as SubtitleCue).spans, cue.spans);
    });
  });
}
