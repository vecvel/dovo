// OWNER: AIS-23
//
// `refs.json` lists the imported fonts a project uses (D-61) on every write path of the
// repository (new bundle, main save, autosave, duplicate, the Projects-scan rebuild), contains no
// container paths, stays readable by the GC's `ProjectRefs.decode`, and feeds
// `FontLibraryStore.usage()`.

import 'dart:convert';
import 'dart:math';

import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_editor_core/testing.dart';
import 'package:dovo_render/plan.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../repository/support/repo_support.dart';

const String fontA = 'usr_0123456789abcdef';
const String fontB = 'usr_fedcba9876543210';
const String fontC = 'usr_00000000000000c0';

/// A project whose subtitle track uses [trackFont] and whose text item uses [textFont].
EditProject fontProject({String id = 'pr_fonts0000001', String trackFont = fontA, String textFont = fontB}) => EditProject(
      id: ProjectId(id),
      meta: ProjectMeta(name: 'Fonts $id', createdAt: when, updatedAt: when),
      timeline: Timeline(tracks: [
        lane('tr_main', TrackKind.video, [vclip('it_a', 0, 30, media: 'md_video')], main: true),
        Track(
          id: const TrackId('tr_txt'),
          kind: TrackKind.text,
          items: [
            TextItem(id: const ItemId('it_t'), start: 0, duration: rate.timeOfFrame(30), text: 'Title', style: TextStyleSpec(fontFamily: textFont)),
          ],
        ),
        Track(
          id: const TrackId('tr_sub'),
          kind: TrackKind.subtitle,
          subtitle: SubtitleTrackData(style: SubtitleStyle(fontFamily: trackFont)),
          items: [cue('it_s', 0, 30)],
        ),
      ]),
      pool: basePool,
    );

Map<String, Object?> refsOf(InMemoryProjectRepository repo, ProjectId id) =>
    jsonDecode(utf8.decode(repo.memory.peek(p.join(repo.inner.roots.projectDir(id), 'refs.json'))!)) as Map<String, Object?>;

void main() {
  late FakeTimers timers;
  late InMemoryProjectRepository repo;
  setUp(() {
    timers = FakeTimers();
    repo = memRepo(timers);
  });

  group('importedFontIdsOf', () {
    test('collects usr_ ids from track styles, karaoke, cue overrides, spans and text items', () {
      final base = fontProject();
      final sub = base.tracks.firstWhere((t) => t.kind == TrackKind.subtitle);
      final richCue = SubtitleCue(
        id: const ItemId('it_r'),
        start: rate.timeOfFrame(40),
        duration: rate.timeOfFrame(10),
        text: 'Hello there',
        styleOverride: const CueStyleOverride(fontFamily: fontC),
        spans: const [CueSpan(GraphemeRange(0, 5), CueStyleOverride(fontFamily: 'usr_00000000000000d0'))],
      );
      final project = base.copyWith(
        timeline: base.timeline.copyWith(tracks: [
          for (final t in base.tracks)
            if (t.id == sub.id)
              t.copyWith(
                items: [...t.items, richCue],
                subtitle: t.subtitle!.copyWith(
                  karaoke: const KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(fontFamily: 'usr_00000000000000e0')),
                ),
              )
            else
              t,
        ]),
      );
      expect(importedFontIdsOf(project), {fontA, fontB, fontC, 'usr_00000000000000d0', 'usr_00000000000000e0'});
      expect(importedFontIdsOf(fontProject(trackFont: 'figtree', textFont: 'usr_NOT_HEX_0000')), isEmpty,
          reason: 'bundled ids and malformed ids are not imported fonts');
    });

    test('encode/decode keep the GC fields and add a sorted fonts list', () {
      final bytes = encodeProjectRefs(ProjectRefs(derived: {'abc'}), {fontB, fontA});
      expect(jsonDecode(utf8.decode(bytes))['fonts'], [fontA, fontB]);
      expect(ProjectRefs.decode(bytes), ProjectRefs(derived: {'abc'}));
      expect(decodeProjectRefsFonts(bytes), {fontA, fontB});
      expect(decodeProjectRefsFonts(ProjectRefs.empty.encode()), isEmpty, reason: 'a 1.1 refs.json');
      expect(() => decodeProjectRefsFonts(utf8.encode('{"v":2}')), throwsFormatException);
      expect(() => decodeProjectRefsFonts(utf8.encode('{"v":1,"fonts":"x"}')), throwsFormatException);
      expect(() => decodeProjectRefsFonts([0xFF, 0xFE]), throwsFormatException);
    });
  });

  group('repository writes', () {
    test('a new bundle lists its fonts and holds no container paths', () async {
      final id = await repo.seed(fontProject());
      final refs = refsOf(repo, id);
      expect(refs['fonts'], [fontA, fontB]);
      final text = utf8.decode(repo.memory.peek(p.join(repo.inner.roots.projectDir(id), 'refs.json'))!);
      for (final root in [repo.inner.roots.support, repo.inner.roots.cache, repo.inner.roots.documents, '/mem/']) {
        expect(text, isNot(contains(root)));
      }
      expect(ProjectRefs.decode(utf8.encode(text)), isA<ProjectRefs>(), reason: 'the GC still reads it');
    });

    test('a project without imported fonts writes an empty list', () async {
      final id = await repo.seed(smallProject());
      expect(refsOf(repo, id)['fonts'], isEmpty);
    });

    test('main save and autosave follow the session', () async {
      final id = await repo.seed(fontProject());
      final (_, s) = await openSession(repo, id, timers);
      expect(s.apply(SetSubtitleStyle(const TrackId('tr_sub'), const SubtitleStyle(fontFamily: fontC))).changed, isTrue);
      repo.requestAutosave(s);
      await timers.elapse(const Duration(seconds: 5));
      expect(refsOf(repo, id)['fonts'], [fontC, fontA, fontB], reason: 'autosave: session fonts plus the saved ones (sorted)');
      await repo.save(s, reason: SaveReason.manual);
      expect(refsOf(repo, id)['fonts'], [fontC, fontB], reason: 'after the main save only what the project uses');
      await repo.close(id);
    });

    test('duplicate and the Projects-scan rebuild keep the fonts', () async {
      final id = await repo.seed(fontProject());
      final copy = await repo.duplicate(id);
      expect(refsOf(repo, copy)['fonts'], [fontA, fontB]);
      await repo.fs.delete(p.join(repo.inner.roots.projectDir(id), 'refs.json'));
      final fresh = memRepoOver(repo);
      await fresh.summaries();
      expect(refsOf(repo, id)['fonts'], [fontA, fontB], reason: 'rebuilt from the document');
    });
  });

  test('FontLibraryStore.usage counts projects through refs.json', () async {
    await repo.seed(fontProject(id: 'pr_fonts0000001'));
    await repo.seed(fontProject(id: 'pr_fonts0000002', trackFont: fontA, textFont: 'inter'));
    await repo.seed(smallProject(id: 'pr_plain0000001'));
    final store = FileFontLibraryStore(
      roots: repo.inner.roots,
      fs: repo.fs,
      deleter: OwnedFileDeleter(repo.inner.roots, fs: repo.fs, assertOnViolation: false),
      random: Random(1),
    );
    expect(await store.usage(), {fontA: 2, fontB: 1});
  });
}

/// A second repository over the same files (as after a restart).
FileProjectRepository memRepoOver(InMemoryProjectRepository repo) => FileProjectRepository(
      roots: repo.inner.roots,
      fs: repo.fs,
      deleter: OwnedFileDeleter(repo.inner.roots, fs: repo.fs, assertOnViolation: false),
      useIsolates: false,
    );
