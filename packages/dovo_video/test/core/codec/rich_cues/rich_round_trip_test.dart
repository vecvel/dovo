// OWNER: AIS-04
//
// Schema-2 codec properties (AI_STUDIO_PLAN D-52, D-53; ARCH §8.2 conventions):
// - decode(encode(p)) == p on 500 random rich projects, with no warnings and deterministic bytes
//   (cold, warm and tree encodes agree; re-encoding the decoded project is the identity);
// - their encodings validate against `project.v2.schema.json`;
// - the literal-tag case round-trips without becoming bold, through the codec, the s1 → s2 step
//   and a whole document;
// - unknown rich enum values decode to defaults with a warning; malformed rich values throw
//   `DocumentFormatException` with a path;
// - no persisted string holds a container path (the CORE-22 container test, extended to the
//   schema-2 strings).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:json_schema/json_schema.dart';
import 'package:test/test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_video/core/codec.dart';
import 'package:dovo_video/core/eval.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_video/core/store.dart';
import 'package:dovo_render/plan.dart';

import '../container_paths_test.dart' show containerProject, stringsOf;
import 'support/rich_projects.dart';

const int _projects = 500;

JsonSchema _v2() => JsonSchema.create(
      jsonDecode(File('schema/project.v2.schema.json').readAsStringSync()) as Object,
      schemaVersion: SchemaVersion.draft2020_12,
    );

int _richCues(EditProject p) => p.tracks.expand((t) => t.items).whereType<SubtitleCue>().where((c) => c.isRich).length;

void _expectRoundTrip(EditProject p, ProjectJsonCodec warm, String label) {
  final cold = ProjectJsonCodec();
  final text = cold.encode(p);
  final decoded = cold.decode(text);
  expect(decoded.warnings, isEmpty, reason: '$label: a body this build wrote decodes without warnings');
  expect(decoded.project, p, reason: '$label: decode(encode(p)) == p');
  expect(decoded.project.hashCode, p.hashCode, reason: label);
  expect(cold.encode(p), text, reason: '$label: encoding twice');
  expect(warm.encode(p), text, reason: '$label: encoding through a shared warm cache');
  expect(jsonEncode(cold.toJson(p)), text, reason: '$label: spliced fragments equal the plain tree');
  expect(ProjectJsonCodec().encode(decoded.project), text, reason: '$label: re-encoding the decoded project');
  expect(text.contains('\n'), isFalse, reason: label);
}

SubtitleCue _cueWith(String text, {List<CueSpan> spans = const []}) =>
    SubtitleCue(id: const ItemId('it_cue00000001'), start: 0, duration: 1000000, text: text, spans: spans);

EditProject _oneCue(SubtitleCue cue) {
  final p = richKitchenSinkProject();
  return p.copyWith(
    timeline: p.timeline.copyWith(tracks: [
      p.tracks.first,
      Track(id: const TrackId('tr_subs00000009'), kind: TrackKind.subtitle, subtitle: const SubtitleTrackData(), items: [cue]),
    ]),
  );
}

void main() {
  test('decode(encode(p)) == p and deterministic bytes on $_projects random rich projects', () {
    final warm = ProjectJsonCodec();
    var rich = 0;
    for (var seed = 0; seed < _projects; seed++) {
      final p = randomRichProject(seed, items: 20 + (seed * 37) % 100);
      _expectRoundTrip(p, warm, 'seed $seed');
      rich += _richCues(p);
    }
    expect(rich, greaterThan(_projects * 3), reason: 'the corpus really is rich');
  });

  test('the rich kitchen sink round-trips', () {
    _expectRoundTrip(richKitchenSinkProject(), ProjectJsonCodec(), 'rich kitchen sink');
  });

  test('encodings of 100 random rich projects and the s2 fixtures validate against project.v2.schema.json', () {
    final schema = _v2();
    final codec = ProjectJsonCodec();
    void expectValid(Object? json, String label) {
      final r = schema.validate(json);
      expect(r.isValid, isTrue, reason: '$label:\n${r.errors.take(8).join('\n')}');
    }

    for (var seed = 0; seed < 100; seed++) {
      final json = jsonDecode(codec.encode(randomRichProject(seed, items: 30))) as Map<String, Object?>;
      expectValid(json, 'seed $seed');
      expectValid(withReservedKeys(json), 'seed $seed with reserved keys');
    }
    for (final f in Directory('test/core/fixtures/projects/s2').listSync().whereType<File>().where((f) => f.path.endsWith('.body.json'))) {
      expectValid(jsonDecode(f.readAsStringSync()), f.path);
    }
  });

  test('the schema rejects misspelled or malformed rich keys', () {
    final schema = _v2();
    final base = jsonDecode(ProjectJsonCodec().encode(richKitchenSinkProject())) as Map<String, Object?>;
    Map<String, Object?> cue(Map<String, Object?> body) =>
        ((((body['tracks']! as List)[2] as Map)['items'] as List).first as Map).cast<String, Object?>();
    for (final (label, mutate) in <(String, void Function(Map<String, Object?>))>[
      ('unknown span key', (c) => ((c['sp']! as List).first as Map)['bold'] = true),
      ('span without e', (c) => ((c['sp']! as List).first as Map).remove('e')),
      ('lower-case colour', (c) => (c['ov']! as Map)['c'] = '#ffffffff'),
      ('highlight true', (c) => (c['ov']! as Map)['hl'] = true),
      ('word of 3', (c) => (c['w']! as List)[0] = [0, 1, 0]),
      ('estimated flag 2', (c) => (c['w']! as List)[0] = [0, 1, 0, 1, 2]),
      ('custom placement without y', (c) => (c['pl']! as Map).remove('y')),
      ('bad emotion label', (c) => (c['emo']! as Map)['l'] = 'glee'),
      ('speaker without prefix', (c) => c['spk'] = 'ana'),
    ]) {
      final body = jsonDecode(jsonEncode(base)) as Map<String, Object?>;
      mutate(cue(body));
      expect(schema.validate(body).isValid, isFalse, reason: label);
    }
  });

  group('literal-tag case', () {
    for (final text in literalTagTexts) {
      test('"$text" round-trips as plain text, never bold or italic', () {
        final p = _oneCue(_cueWith(text));
        final codec = ProjectJsonCodec();
        final body = codec.encode(p);
        final cueJson = (((jsonDecode(body) as Map)['tracks'] as List)[1] as Map)['items'][0] as Map;
        expect(cueJson['sp'], isEmpty, reason: 'the literal-tag rule writes "sp":[]');
        expect(cueJson['text'], text);
        expect(codec.decode(body).project, p);

        // Even if the s1 -> s2 step ran on this s2 body (a wrongly stamped document), it changes nothing.
        final again = projectMigrations.migrate(jsonDecode(body) as Map<String, Object?>, from: 1).body;
        expect(jsonEncode(again), body);
        final cue = codec.decodeJson(again).project.tracks[1].items.single as SubtitleCue;
        expect(cue.text, text);
        expect(cue.spans, isEmpty);

        // And through a whole document opened by this build.
        final doc = DnprojFormat.build(Uint8List.fromList(utf8.encode(body)), app: '1.2.0+1', savedAt: DateTime.utc(2026, 11), docRevision: 1, saveId: 'sv_lit');
        expect(projectMigrations.classifyDocument(doc), SchemaCompatibility.current);
        final opened = codec.decodeBytes(DnprojFormat.parse(doc).body).project.tracks[1].items.single as SubtitleCue;
        expect(opened.spans, isEmpty);
        expect(opened.text, text);
      });
    }

    test('a cue with spans and literal tags keeps exactly its spans', () {
      final spans = [const CueSpan(GraphemeRange(2, 3), CueStyleOverride(underline: true))];
      final p = _oneCue(_cueWith('a <b>b</b>', spans: spans));
      final out = ProjectJsonCodec().decode(ProjectJsonCodec().encode(p)).project.tracks[1].items.single as SubtitleCue;
      expect(out.text, 'a <b>b</b>');
      expect(out.spans, spans);
    });

    test('text without a tag-like pattern carries no "sp"', () {
      for (final text in ['a < b > c', '<br>', '<bi>', '< b>', 'plain']) {
        final body = ProjectJsonCodec().encode(_oneCue(_cueWith(text)));
        expect(body, isNot(contains('"sp"')), reason: text);
        expect(hasLiteralCueMarkup(text), isFalse, reason: text);
      }
      for (final text in literalTagTexts) {
        expect(hasLiteralCueMarkup(text), isTrue, reason: text);
      }
    });
  });

  group('unknown and malformed rich values', () {
    final codec = ProjectJsonCodec();
    final base = jsonDecode(codec.encode(richKitchenSinkProject())) as Map<String, Object?>;
    Map<String, Object?> copy() => jsonDecode(jsonEncode(base)) as Map<String, Object?>;
    Map<String, Object?> cueOf(Map<String, Object?> body, [int i = 0]) =>
        ((((body['tracks']! as List)[2] as Map)['items'] as List)[i] as Map).cast<String, Object?>();
    Map<String, Object?> subOf(Map<String, Object?> body) => (((body['tracks']! as List)[2] as Map)['sub'] as Map).cast<String, Object?>();

    test('unknown enum values fall back to defaults with one warning each; unknown keys are ignored', () {
      final body = copy();
      final c = cueOf(body);
      (c['emo']! as Map)['l'] = 'glee';
      (c['emo']! as Map)['src'] = 'telepathy';
      (c['pl']! as Map)['v'] = 'middle';
      (c['pl']! as Map)['al'] = 'justify';
      (c['ov']! as Map)['glow'] = true;
      ((c['sp']! as List).first as Map)['wave'] = 1;
      final sub = subOf(body);
      (sub['karaoke']! as Map)['mode'] = 'bounce';
      sub['dir'] = 'ttb';
      sub['spkDisplay'] = 'avatar';
      sub['future'] = {'x': 1};
      final result = codec.decodeJson(body);
      expect({for (final w in result.warnings) '${w.code} ${w.message}'}, {
        'unknownEnum cue.emo.l: "glee"',
        'unknownEnum cue.emo.src: "telepathy"',
        'unknownEnum cue.pl.v: "middle"',
        'unknownEnum cue.pl.al: "justify"',
        'unknownEnum subtitle.karaoke.mode: "bounce"',
        'unknownEnum subtitle.dir: "ttb"',
        'unknownEnum subtitle.spkDisplay: "avatar"',
      });
      final track = result.project.tracks[2];
      final cue = track.items.first as SubtitleCue;
      expect(cue.emotion!.label, EmotionLabel.neutral);
      expect(cue.emotion!.source, EmotionSource.manual);
      expect(cue.emotion!.intensity, 2, reason: 'known fields of the same object are kept');
      expect(cue.placement, const CuePlacement(x: 0.3));
      expect(cue.styleOverride, const CueStyleOverride(sizeScale: 1.2, bold: false));
      expect(track.subtitle!.karaoke.mode, KaraokeMode.off);
      expect(track.subtitle!.direction, SubtitleDirection.auto);
      expect(track.subtitle!.speakerDisplay, SpeakerDisplay.none);
    });

    test('malformed values throw DocumentFormatException with the path', () {
      for (final (label, path, mutate) in <(String, String, void Function(Map<String, Object?>))>[
        ('sp not a list', 'tracks[2].items[0].sp', (b) => cueOf(b)['sp'] = {'s': 0}),
        ('span start not an int', 'tracks[2].items[0].sp[0].s', (b) => ((cueOf(b)['sp']! as List).first as Map)['s'] = 'zero'),
        ('highlight true', 'tracks[2].items[0].ov.hl', (b) => (cueOf(b)['ov']! as Map)['hl'] = true),
        ('bold as string', 'tracks[2].items[0].ov.b', (b) => (cueOf(b)['ov']! as Map)['b'] = 'yes'),
        ('outline not an object', 'tracks[2].items[0].sp[1].ol', (b) => ((cueOf(b)['sp']! as List)[1] as Map)['ol'] = 3),
        ('bad colour', 'tracks[2].items[0].sp[0].c', (b) => ((cueOf(b)['sp']! as List).first as Map)['c'] = 'red'),
        ('word of 3', 'tracks[2].items[0].w[0]', (b) => (cueOf(b)['w']! as List)[0] = [0, 1, 2]),
        ('estimated flag 7', 'tracks[2].items[0].w[1][4]', (b) => (cueOf(b)['w']! as List)[1] = [2, 6, 0, 1, 7]),
        ('emoji mark of 1', 'tracks[2].items[0].em[0]', (b) => (cueOf(b)['em']! as List)[0] = [12]),
        ('emotion without label', 'tracks[2].items[0].emo.l', (b) => (cueOf(b)['emo']! as Map).remove('l')),
        ('placement v not a string', 'tracks[2].items[0].pl.v', (b) => (cueOf(b)['pl']! as Map)['v'] = 1),
        ('speaker without name', 'tracks[2].sub.speakers[1].name', (b) => ((subOf(b)['speakers']! as List)[1] as Map).remove('name')),
        ('preset without id', 'tracks[2].sub.preset.id', (b) => (subOf(b)['preset']! as Map).remove('id')),
        ('AI edit with a bad time', 'tracks[2].sub.prov.aiEdits[0].at', (b) => (((subOf(b)['prov']! as Map)['aiEdits'] as List).first as Map)['at'] = 'soon'),
        ('translation without target', 'tracks[2].sub.prov.translation.targetLanguage',
            (b) => ((subOf(b)['prov']! as Map)['translation'] as Map).remove('targetLanguage')),
      ]) {
        final body = copy();
        mutate(body);
        expect(
          () => codec.decodeJson(body),
          throwsA(isA<DocumentFormatException>().having((e) => e.path, 'path', path)),
          reason: label,
        );
      }
    });

    test('warning messages never carry cue text (rule 30)', () {
      final body = copy();
      (cueOf(body)['emo']! as Map)['l'] = 'I love this 😍';
      final w = codec.decodeJson(body).warnings.single;
      expect(w.message, 'cue.emo.l: "I love this 😍"', reason: 'the unknown value itself, clipped to 40 chars, as every enum warning');
      expect(w.message, isNot(contains('Literal')));
    });

    test('repair() makes a decoded, unknown-valued project valid', () {
      final body = copy();
      (cueOf(body)['pl']! as Map)['v'] = 'middle';
      final (repaired, _) = repair(codec.decodeJson(body).project, ids: SeededIdGenerator(3));
      expect(validate(repaired), isEmpty);
    });
  });

  group('no persisted string holds a container path (CORE-22 test, extended to schema 2)', () {
    const container = '/var/mobile/Containers/Data/Application/3F2504E0-4F89-41D3-9A0C-0305E82C3301';
    const android = '/data/user/0/com.vecvel.dovo';

    EditProject withRichPaths(String root) {
      final base = containerProject(root, documents: 'Documents', support: 'Library/Application Support', cache: 'Library/Caches');
      final rich = richKitchenSinkProject();
      final font = '$root/Library/Application Support/dovo/fonts/imported/Brand.ttf';
      final sub = rich.tracks[2];
      final cue = sub.items.first as SubtitleCue;
      final restyled = sub.copyWith(
        subtitle: sub.subtitle!.copyWith(
          style: sub.subtitle!.style.copyWith(fontFamily: font),
          karaoke: KaraokeSettings(mode: KaraokeMode.fill, highlight: CueStyleOverride(fontFamily: font)),
        ),
        items: [
          cue.copyWith(
            styleOverride: CueStyleOverride(fontFamily: font),
            spans: [CueSpan(const GraphemeRange(0, 1), CueStyleOverride(fontFamily: font))],
          ),
          ...sub.items.skip(1),
        ],
      );
      return base.copyWith(
        timeline: base.timeline.copyWith(tracks: [...base.tracks, restyled, rich.tracks[3]]),
      );
    }

    for (final root in [container, android]) {
      test(root, () {
        final body = ProjectJsonCodec().encode(withRichPaths(root));
        final leaks = [
          for (final (path, s) in stringsOf(jsonDecode(body)))
            if ((s.contains(root) || AppContainerPaths.contains(s)) && !RegExp(r'\.loc\.hint$').hasMatch(path)) '$path = $s',
        ];
        expect(leaks, isEmpty, reason: 'only BookmarkLocator.lastKnownPath (loc.hint) may hold a container path');
        expect(body, contains('"f":"Brand.ttf"'), reason: 'a font id that is a container path keeps only its last segment');
        expect(body, contains('"font":"Brand.ttf"'));
      });
    }

    test('random rich projects hold no container path anywhere', () {
      for (var seed = 0; seed < 50; seed++) {
        final body = ProjectJsonCodec().encode(randomRichProject(seed, items: 30));
        for (final (path, s) in stringsOf(jsonDecode(body))) {
          if (path.endsWith('.loc.hint')) continue;
          expect(AppContainerPaths.contains(s), isFalse, reason: 'seed $seed $path');
        }
      }
    });
  });
}
