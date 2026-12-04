// OWNER: AIS-04
//
// Schema-2 golden bodies (AI_STUDIO_PLAN D-53): the committed `test/core/fixtures/projects/s2/` bodies
// are exactly what this build writes, the pinned keys and their order, and the literal-tag rule.
// Regenerate the bodies with DOVO_UPDATE_GOLDENS=1 (then rebuild the `.dnproj` files with
// REGENERATE_FIXTURES=1 on `test/core/codec_migrations/fixtures_test.dart`); an intended format change
// needs a schema bump.

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:dovo_video/core/codec.dart';
import 'package:dovo_video/core/model.dart';
import 'package:dovo_render/plan.dart';

import 'support/rich_projects.dart';

const String _s1 = 'test/core/fixtures/projects/s1';
const String _s2 = 'test/core/fixtures/projects/s2';

final bool _update = Platform.environment['DOVO_UPDATE_GOLDENS'] == '1';

void _expectBody(String name, String body) {
  final file = File('$_s2/$name');
  if (_update) {
    file
      ..createSync(recursive: true)
      ..writeAsStringSync('$body\n');
  }
  expect(file.existsSync(), isTrue, reason: '$name is missing; run with DOVO_UPDATE_GOLDENS=1 once');
  expect(file.readAsStringSync(), '$body\n', reason: '$name: the encoder must reproduce the golden bytes');
}

Map<String, Object?> _cueById(Map<String, Object?> body, String id) {
  for (final t in body['tracks']! as List<Object?>) {
    for (final i in ((t! as Map<String, Object?>)['items'] as List<Object?>?) ?? const []) {
      final m = i! as Map<String, Object?>;
      if (m['id'] == id) return m;
    }
  }
  throw StateError('no item $id');
}

void main() {
  final codec = ProjectJsonCodec();

  group('s2 golden bodies', () {
    test('rich_cues: every schema-2 field', () {
      _expectBody('rich_cues.body.json', codec.encode(richKitchenSinkProject()));
    });

    test('kitchen_sink: s1/kitchen_sink after s1 -> s2, in canonical form', () {
      final s1 = jsonDecode(File('$_s1/kitchen_sink.body.json').readAsStringSync()) as Map<String, Object?>;
      final migrated = jsonEncode(projectMigrations.migrate(s1, from: 1).body);
      expect(codec.encode(codec.decode(migrated).project), migrated, reason: 'the migration writes the canonical s2 form');
      _expectBody('kitchen_sink.body.json', migrated);
    });

    test('reserved_keys: rich_cues plus ph, bt and e (VED-15) and lane (AIS-47)', () {
      final body = withReservedKeys(jsonDecode(codec.encode(richKitchenSinkProject())) as Map<String, Object?>);
      _expectBody('reserved_keys.body.json', jsonEncode(body));
    });
  });

  group('pinned keys (project.v2.schema.json)', () {
    final json = jsonDecode(codec.encode(richKitchenSinkProject())) as Map<String, Object?>;

    test('cue keys and their order', () {
      final c = _cueById(json, 'it_cue000000001');
      expect(c.keys, ['t', 'id', 'start', 'dur', 'text', 'origin', 'edited', 'sp', 'em', 'ov', 'pl', 'w', 'emo', 'spk', 'label']);
      expect(c['sp'], [
        {'s': 0, 'e': 1, 'b': true, 'c': '#FFD400FF'},
        {
          's': 2,
          'e': 6,
          'f': 'lora',
          'sz': 1.5,
          'b': false,
          'i': true,
          'u': true,
          'st': true,
          'c': '#112233CC',
          'hl': false,
          'ol': {'color': '#0000FFFF', 'width': 3.5},
          'sh': <String, Object?>{},
        },
        {'s': 7, 'e': 11, 'hl': '#00000080', 'ol': false, 'sh': false},
      ]);
      expect(c['em'], [
        [12, 13],
      ]);
      expect(c['ov'], {'sz': 1.2, 'b': false});
      expect(c['pl'], {'v': 'custom', 'y': 0.5, 'x': 0.3, 'al': 'center'});
      expect(c['w'], [
        [0, 1, 0, 180000],
        [2, 6, 200000, 600000, 1],
      ]);
      expect(c['emo'], {'l': 'joy', 'i': 2, 'c': 0.82, 'src': 'voice'});
      expect(c['spk'], 'sp_ana000000001');
      expect(c['origin'], 'translated');
    });

    test('defaults are omitted; empty override and placement are {}', () {
      final c = _cueById(json, 'it_cue000000002');
      expect(c['ov'], <String, Object?>{});
      expect(c['pl'], {'v': 'top'});
      expect(c['emo'], {'l': 'neutral'});
      expect(c.containsKey('em'), isFalse);
      expect(c.containsKey('w'), isFalse);
      expect(c.containsKey('spk'), isFalse);
      expect(_cueById(json, 'it_cue000000004')['pl'], <String, Object?>{});
      expect(_cueById(json, 'it_cue000000005').keys, ['t', 'id', 'start', 'dur', 'text'], reason: 'a plain cue is a schema-1 cue');
    });

    test('literal-tag rule: "sp":[] only for span-less cues with a literal <b>, <i> or <u>', () {
      expect(_cueById(json, 'it_cue000000002')['sp'], isEmpty);
      expect(_cueById(json, 'it_cue000000003')['sp'], hasLength(1));
      expect(_cueById(json, 'it_cue000000004')['sp'], hasLength(1), reason: 'real spans are written as they are');
      expect(_cueById(json, 'it_cue000000005').containsKey('sp'), isFalse);
    });

    test('subtitle track keys and their order', () {
      final tracks = (json['tracks']! as List<Object?>).cast<Map<String, Object?>>();
      final sub = tracks[2]['sub']! as Map<String, Object?>;
      expect(sub.keys, ['lang', 'style', 'prov', 'speakers', 'karaoke', 'dir', 'spkDisplay', 'emoStyles', 'preset']);
      expect(sub['style'], {'font': 'montserrat', 'underline': true, 'spacing': 4.5, 'lineHeight': 1.35});
      expect(sub['speakers'], [
        {'id': 'sp_ana000000001', 'name': 'Ana', 'c': 2},
        {'id': 'sp_ben000000001', 'name': 'Ben'},
      ]);
      expect(sub['karaoke'], {
        'mode': 'fill',
        'hl': {'b': true, 'c': '#00FFAAFF', 'hl': '#00000080'},
      });
      expect(sub['dir'], 'ltr');
      expect(sub['spkDisplay'], 'prefixAndColor');
      expect(sub['emoStyles'], true);
      expect(sub['preset'], {'id': 'ps_user01', 'rev': 3});
      final prov = sub['prov']! as Map<String, Object?>;
      expect(prov['translation'], {
        'sourceTrack': 'tr_subs00000002',
        'sourceLanguage': 'en',
        'targetLanguage': 'fr',
        'provider': 'gemini',
        'model': 'gemini-2.5-flash',
        'contract': 'dv.translate.v1',
      });
      expect(prov['aiEdits'], [
        {'action': 'cleanup', 'provider': 'gemini', 'model': 'gemini-2.5-flash', 'contract': 'dv.cleanup.v1', 'at': '2026-10-16T12:00:00.000Z', 'accepted': 12, 'rejected': 2},
        {'action': 'emoji', 'provider': 'openai', 'model': 'gpt-x', 'contract': 'dv.emoji.v1', 'at': '2026-10-16T12:05:00.000Z'},
      ]);
      expect(tracks[3]['sub'], {
        'lang': 'he',
        'karaoke': {'mode': 'progressive'},
        'dir': 'rtl',
        'spkDisplay': 'color',
        'preset': {'id': 'karaoke', 'builtIn': true},
      });
      expect(tracks[4]['sub'], {
        'karaoke': {'hl': <String, Object?>{}},
      }, reason: 'karaoke off with a non-default highlight keeps the highlight');
    });

    test('a default rich track writes nothing new', () {
      final t = Track(id: const TrackId('tr_x'), kind: TrackKind.subtitle, subtitle: const SubtitleTrackData());
      final p = richKitchenSinkProject();
      final body = jsonDecode(codec.encode(p.copyWith(timeline: p.timeline.copyWith(tracks: [t])))) as Map<String, Object?>;
      expect((body['tracks']! as List<Object?>).single, {'id': 'tr_x', 'kind': 'subtitle', 'sub': <String, Object?>{}});
    });
  });

  test('the golden bodies decode back to the project they were made from, with no warnings', () {
    final decoded = codec.decode(File('$_s2/rich_cues.body.json').readAsStringSync().trimRight());
    expect(decoded.warnings, isEmpty);
    expect(decoded.project, richKitchenSinkProject());
    final reserved = codec.decode(File('$_s2/reserved_keys.body.json').readAsStringSync().trimRight());
    expect(reserved.warnings, isEmpty, reason: 'reserved keys are unknown keys: ignored silently');
    expect(reserved.project, richKitchenSinkProject());
  });
}
