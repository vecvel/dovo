// OWNER: AIS-14
//
// The `karaoke_cue.json` contract fixture (AI_STUDIO_PLAN AIS-14, D-68): CORE-29's corpus gains a
// plan with karaoke highlight sprites (`#k` at sub +1, `reveal: true` assets, stepped and ramped
// `reveal` channels offset by a speaker prefix) using only existing contract features, so the
// IOS-08 and AND-08 decode suites cover karaoke unchanged. The fixture is what the compiler
// produces for `karaokeFixtureProject()` (sprite assets renamed to readable ids); it validates
// against the JSON Schema, passes the validator and round-trips byte for byte in Dart.
//
// Regenerate after an intended change with `DANAVIEW_UPDATE_GOLDENS=1 dart test <this file>` and
// review the diff.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:json_schema/json_schema.dart';
import 'package:test/test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';

import 'support.dart';

const String fixturePath = 'test/fixtures/render_plans/contract/karaoke_cue.json';

void main() {
  final file = File(fixturePath);

  test('the fixture is the compiled karaoke project (readable sprite ids)', () {
    final compiled = compileStd(karaokeFixtureProject(), PlanTarget.export);
    expect(compiled.violations(), isEmpty);
    final text = canonical(withFixtureSpriteNames(compiled.plan));
    if (updateGoldens || !file.existsSync()) {
      file.writeAsStringSync(text);
      if (!updateGoldens) fail('fixture $fixturePath was missing and has been written; rerun');
    }
    expect(text, file.readAsStringSync(), reason: 'fixture differs (DANAVIEW_UPDATE_GOLDENS=1 to accept)');
  });

  test('validates against the JSON Schema', () {
    final schema = JsonSchema.create(
      jsonDecode(File('schema/render_plan.v1.schema.json').readAsStringSync()) as Object,
      schemaVersion: SchemaVersion.draft2020_12,
    );
    final result = schema.validate(jsonDecode(file.readAsStringSync()));
    expect(result.isValid, isTrue, reason: result.errors.join('\n'));
  });

  test('round-trips byte for byte, keeps v 1 and passes the validator', () {
    final bytes = Uint8List.fromList(utf8.encode(file.readAsStringSync().trimRight()));
    final plan = PlanJson.decodePlanBytes(bytes);
    expect(plan.v, 1);
    expect(PlanValidator.validate(plan), isEmpty);
    expect(utf8.decode(PlanJson.encodePlanBytes(plan)), utf8.decode(bytes));
    expect(PlanJson.decodePlanBytes(PlanJson.encodePlanBytes(plan)), plan);
  });

  test('covers karaoke: #c/#k pairs at sub 0 and +1, glyph-map assets, progressive steps and fill ramps', () {
    final plan = PlanJson.decodePlanBytes(Uint8List.fromList(utf8.encode(file.readAsStringSync().trimRight())));
    final byId = {for (final l in plan.layers) l.id: l};
    expect(plan.layers.map((l) => (l.id, l.z)), [
      ('it_main0000001#v', 10),
      ('it_kcue0000001#c', 30010),
      ('it_kcue0000001#k', 30011),
      ('it_kcue0000002#c', 30020),
      ('it_kcue0000002#k', 30021),
    ]);
    for (final n in ['1', '2']) {
      final c = byId['it_kcue000000$n#c']!;
      final k = byId['it_kcue000000$n#k']!;
      expect(plan.assets[c.asset]!.reveal, isNot(isTrue));
      expect(plan.assets[k.asset]!.reveal, isTrue);
      expect((k.t0, k.t1, k.xf, k.base), (c.t0, c.t1, c.xf, c.base));
    }
    final project = karaokeFixtureProject();
    for (final track in project.tracks.where((t) => t.kind == TrackKind.subtitle)) {
      final cue = track.items.single as SubtitleCue;
      expect(byId[PlanIds.karaoke(cue.id)]!.anim[PlanChannels.reveal],
          [for (final k in karaokeRevealKeys(cue, track.subtitle!)) AnimKey(cue.start + k.t, k.n)]);
    }
    final progressive = byId['it_kcue0000001#k']!.anim[PlanChannels.reveal]!;
    expect(progressive.first, const AnimKey(0, 10), reason: 'speaker prefix "ANNA: " (6) + "Sing" (4)');
    expect(progressive.any((k) => k.tUs == 599999), isTrue, reason: 'a step key at tw − 1 µs');
    final fill = byId['it_kcue0000002#k']!.anim[PlanChannels.reveal]!;
    expect(fill.first, AnimKey(fr(60), 0));
    expect(fill.last, AnimKey(fr(60) + 1900000, 14));
  });
}
