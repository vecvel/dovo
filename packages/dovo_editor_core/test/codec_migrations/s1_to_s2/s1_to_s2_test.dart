// OWNER: AIS-04
//
// The production s1 → s2 migration (AI_STUDIO_PLAN D-53): v1 cue markup becomes spans over
// grapheme ranges, cues that already have `sp` are untouched, unknown keys are kept, the step is
// idempotent, every s1 fixture migrates, validates against `project.v2.schema.json`, re-encodes
// and round-trips, and the result is what v1's own parser (`parseCueMarkup`) meant.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:characters/characters.dart';
import 'package:collection/collection.dart';
import 'package:json_schema/json_schema.dart';
import 'package:test/test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/codec.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../support/random_project.dart';
import '../support/fixtures.dart';

const _eq = DeepCollectionEquality();

Map<String, Object?> _cue(String text, [Map<String, Object?> extra = const {}]) =>
    {'t': 'cue', 'id': 'it_c', 'start': 0, 'dur': 1000000, 'text': text, ...extra};

/// The migrated form of a cue with [markup]: its text and spans (absent when null).
(Object?, Object?) _migrate(String markup) {
  final out = migrateCueMarkup(_cue(markup));
  return (out['text'], out['sp']);
}

/// Expects [markup] to migrate to [text] with [spans] (a matcher or value).
void _expectMigrates(String markup, String text, Object? spans, {String? reason}) {
  final (t, sp) = _migrate(markup);
  expect(t, text, reason: reason ?? markup);
  expect(sp, spans, reason: reason ?? markup);
}

/// A body with one subtitle track holding [cues].
Map<String, Object?> _body(List<Map<String, Object?>> cues) => {
      'id': 'pr_x',
      'meta': {'name': 'x', 'created': '2026-01-01T00:00:00.000Z', 'updated': '2026-01-01T00:00:00.000Z'},
      'settings': <String, Object?>{},
      'tracks': [
        {'id': 'tr_s', 'kind': 'subtitle', 'sub': <String, Object?>{}, 'items': cues},
      ],
      'markers': <Object?>[],
      'pool': <String, Object?>{},
      'view': <String, Object?>{},
    };

/// Per grapheme of the plain text: (bold, italic) as v1's parser styled the cluster's first code
/// unit.
List<(bool, bool)> _styleByParser(String markup) {
  final runs = parseCueMarkup(markup);
  final perUnit = <(bool, bool)>[
    for (final r in runs)
      for (var k = 0; k < r.text.length; k++) (r.bold, r.italic),
  ];
  final plain = runs.map((r) => r.text).join();
  final out = <(bool, bool)>[];
  var offset = 0;
  for (final g in plain.characters) {
    out.add(perUnit[offset]);
    offset += g.length;
  }
  return out;
}

/// Per grapheme of [project]'s decoded cue: (bold, italic) from its spans.
List<(bool, bool)> _styleBySpans(SubtitleCue cue) {
  final n = cue.text.characters.length;
  final out = List<(bool, bool)>.filled(n, (false, false));
  for (final s in cue.spans) {
    for (var g = s.range.start; g < s.range.end; g++) {
      out[g] = (s.style.bold ?? false, s.style.italic ?? false);
    }
  }
  return out;
}

void main() {
  group('cue markup -> spans', () {
    test('bold and italic runs become spans and the tags are stripped', () {
      _expectMigrates('<i>Hello</i> there', 'Hello there', [
        {'s': 0, 'e': 5, 'i': true},
      ]);
      _expectMigrates('a <b>bold</b> and <B><I>both</I></B>!', 'a bold and both!', [
        {'s': 2, 'e': 6, 'b': true},
        {'s': 11, 'e': 15, 'b': true, 'i': true},
      ]);
    });

    test('v1 parser rules: unclosed tags run to the end, unmatched closers are dropped, unknown tags stay', () {
      _expectMigrates('<b>open to the end', 'open to the end', [
        {'s': 0, 'e': 15, 'b': true},
      ]);
      _expectMigrates('stray</i> close', 'stray close', isNull);
      _expectMigrates('<b>a<b>b</b>c</b>', 'abc', [
        {'s': 0, 'e': 3, 'b': true},
      ]);
    });

    test('ranges count grapheme clusters, not UTF-16 units', () {
      // family (1 cluster), space, flag (1 cluster), space, g, o.
      _expectMigrates('👨‍👩‍👧‍👦 <b>🇯🇵 go</b>', '👨‍👩‍👧‍👦 🇯🇵 go', [
        {'s': 2, 'e': 6, 'b': true},
      ]);
      final hindi = 'नमस्ते दुनिया'.characters.length;
      _expectMigrates('नमस्ते <i>दुनिया</i>', 'नमस्ते दुनिया', [
        {'s': 'नमस्ते '.characters.length, 'e': hindi, 'i': true},
      ]);
    });

    test('a tag inside a grapheme cluster cannot split it: the cluster goes to the run it starts in', () {
      // "e" + U+0301 is one cluster; the bold run starts on the combining mark.
      final (text, spans) = _migrate('e<b>́x</b>');
      expect(text, 'éx');
      expect(spans, [
        {'s': 1, 'e': 2, 'b': true},
      ]);
      // Two bold runs around a plain combining mark merge into one normalized span.
      expect(_migrate('<b>a</b>́<b>c</b>').$2, [
        {'s': 0, 'e': 2, 'b': true},
      ]);
    });

    test('literal-tag rule: text that still looks like markup after parsing gets "sp":[]', () {
      _expectMigrates('x <u>y</u>', 'x <u>y</u>', isEmpty, reason: 'v1 never parsed <u>');
      // A tag rebuilt from the leftovers of parsing.
      final (text, spans) = _migrate('<<b>b>');
      expect(text, '<b>');
      expect(spans, [
        {'s': 1, 'e': 3, 'b': true},
      ]);
      expect(_migrate('<<i></i>i>').$1, '<i>');
      expect(_migrate('<<i></i>i>').$2, isEmpty);
    });

    test('a cue without markup comes back as the same map; a cue with "sp" is never touched', () {
      final plain = _cue('Two\nlines 😍', {'origin': 'generated'});
      expect(identical(migrateCueMarkup(plain), plain), isTrue);
      final s2 = _cue('<b>literal</b>', {'sp': <Object?>[]});
      expect(identical(migrateCueMarkup(s2), s2), isTrue);
      final styled = _cue('<i>x</i>', {
        'sp': [
          {'s': 0, 'e': 3, 'u': true},
        ],
      });
      expect(identical(migrateCueMarkup(styled), styled), isTrue);
    });

    test('unknown keys and their order are kept; "sp" goes where the encoder writes it', () {
      final out = migrateCueMarkup(_cue('<b>x</b>', {'origin': 'imported', 'edited': true, 'future': 1, 'link': 'ln_1', 'label': 'L'}));
      expect(out.keys, ['t', 'id', 'start', 'dur', 'text', 'origin', 'edited', 'sp', 'future', 'link', 'label']);
      expect(out['future'], 1);
      final tail = migrateCueMarkup(_cue('<b>x</b>'));
      expect(tail.keys.last, 'sp');
    });

    test('the input map is never modified', () {
      final input = _cue('<b>x</b> y', {'label': 'L'});
      final before = jsonEncode(input);
      migrateCueMarkup(input);
      expect(jsonEncode(input), before);
    });
  });

  group('the step on bodies', () {
    test('only cue items are migrated; clips, text items and unknown keys are untouched', () {
      final body = _body([_cue('<b>x</b>')]);
      (body['tracks']! as List).add({
        'id': 'tr_t',
        'kind': 'text',
        'items': [
          {'t': 'text', 'id': 'it_t', 'start': 0, 'dur': 1, 'text': '<b>not a cue</b>'},
        ],
      });
      body['future'] = {'k': '<i>v</i>'};
      final out = projectMigrations.migrate(body, from: 1).body;
      final text = (((out['tracks']! as List)[1] as Map)['items'] as List).single as Map;
      expect(text['text'], '<b>not a cue</b>');
      expect(out['future'], {'k': '<i>v</i>'});
      expect(out.keys.last, 'future');
    });

    test('idempotent on every committed fixture and on 200 random s1 bodies', () {
      final step = projectMigrations.chain.single;
      final bodies = <(String, Map<String, Object?>)>[
        for (final spec in allFixtures.where((s) => s.schema >= 1))
          ('s${spec.schema}/${spec.name}', jsonDecode(File(spec.bodyPath).readAsStringSync()) as Map<String, Object?>),
      ];
      final codec = ProjectJsonCodec();
      for (var seed = 0; seed < 200; seed++) {
        // CORE-08 projects carry v1 markup in cue text ('<i>Whispering</i> now', …); written as a
        // schema-1 body, i.e. without any "sp".
        final s2 = jsonDecode(codec.encode(randomProject(seed, RandomProjectSpec(items: 30 + seed % 50)))) as Map<String, Object?>;
        bodies.add(('seed $seed', _stripSpans(s2)));
      }
      for (final (label, body) in bodies) {
        final once = step.apply(deepCopyJson(body));
        final twice = step.apply(deepCopyJson(once));
        expect(jsonEncode(twice), jsonEncode(once), reason: '$label: step(step(x)) == step(x), key order included');
        final again = projectMigrations.migrate(once, from: 1).body;
        expect(_eq.equals(again, once), isTrue, reason: '$label: re-running the chain changes nothing');
      }
    });

    test('random markup: the spans style exactly the graphemes v1 styled, and the result is valid (I10)', () {
      final rnd = Random(42);
      const pieces = ['<b>', '</b>', '<i>', '</i>', '<I>', '</B>', '<u>', 'a', 'é', 'é', ' ', '😍', '👨‍👩‍👧', '🇯🇵', '\n', 'text', '<', '>'];
      final codec = ProjectJsonCodec();
      for (var k = 0; k < 500; k++) {
        final markup = [for (var n = rnd.nextInt(12); n >= 0; n--) pieces[rnd.nextInt(pieces.length)]].join();
        final body = projectMigrations.migrate(_body([_cue(markup)]), from: 1).body;
        final cueJson = (((body['tracks']! as List).single as Map)['items'] as List).single as Map<String, Object?>;
        final project = codec.decodeJson(body).project;
        final cue = project.tracks.single.items.single as SubtitleCue;
        expect(cue.text, parseCueMarkup(markup).map((r) => r.text).join(), reason: markup);
        expect(_styleBySpans(cue), _styleByParser(markup), reason: markup);
        // Only I10 matters here (the one-track body has no main video track).
        expect(validate(project).where((v) => v.toString().contains('I10')), isEmpty, reason: '$markup -> ${jsonEncode(cueJson)}');
        // The migrated cue is already canonical: re-encoding writes the same cue.
        final reencoded = jsonDecode(codec.encode(project)) as Map<String, Object?>;
        expect(_eq.equals(reencoded['tracks'], body['tracks']), isTrue, reason: markup);
      }
    });
  });

  group('s1 fixtures', () {
    final v2 = JsonSchema.create(
      jsonDecode(File('schema/project.v2.schema.json').readAsStringSync()) as Object,
      schemaVersion: SchemaVersion.draft2020_12,
    );
    final codec = ProjectJsonCodec();
    for (final spec in allFixtures.where((s) => s.schema == 1)) {
      test('s1/${spec.name} migrates, validates, re-encodes and round-trips; idempotent', () {
        final body = jsonDecode(File(spec.bodyPath).readAsStringSync()) as Map<String, Object?>;
        final result = projectMigrations.migrate(body, from: 1);
        expect(result.applied, ['s1-to-s2']);
        expect(result.migratedFrom, 1);
        expect(result.preMigrationBackupName, 'pre-migration-s1.dnproj');
        final check = v2.validate(result.body);
        expect(check.isValid, isTrue, reason: check.errors.take(8).join('\n'));
        final decoded = codec.decodeJson(result.body);
        expect(decoded.warnings, isEmpty);
        final text = codec.encode(decoded.project);
        expect(text, jsonEncode(result.body), reason: 'the migrated body is canonical');
        expect(codec.decode(text).project, decoded.project);
        expect(_eq.equals(projectMigrations.migrate(result.body, from: 1).body, result.body), isTrue);
      });
    }

    test('s1/kitchen_sink: "<i>Hello</i> there" becomes italic "Hello" in plain "Hello there"', () {
      final body = jsonDecode(File('$projectFixtureRoot/s1/kitchen_sink.body.json').readAsStringSync()) as Map<String, Object?>;
      final project = codec.decodeJson(projectMigrations.migrate(body, from: 1).body).project;
      final cue = project.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.first as SubtitleCue;
      expect(cue.text, 'Hello there');
      expect(cue.spans, [const CueSpan(GraphemeRange(0, 5), CueStyleOverride(italic: true))]);
      expect(cue.origin, CueOrigin.generated);
      expect(cue.editedAfterGeneration, isTrue);
    });
  });
}

/// [body] without any cue "sp" key (a schema-1 shaped body).
Map<String, Object?> _stripSpans(Map<String, Object?> body) {
  for (final t in body['tracks']! as List<Object?>) {
    for (final i in ((t! as Map<String, Object?>)['items'] as List<Object?>?) ?? const []) {
      (i! as Map<String, Object?>).remove('sp');
    }
  }
  return body;
}
