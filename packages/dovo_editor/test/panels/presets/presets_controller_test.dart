// OWNER: AIS-26
//
// The presets controller and helpers (AI_STUDIO_PLAN D-62, AIS-26), without widgets:
// * every built-in applies exactly (the track's values equal the preset's, with its reference);
// * a user preset saved while project A is open applies in project B (the presets file is
//   app-level; a fresh store instance, as after a restart, reads it);
// * deleting or updating a preset never changes a track that used it;
// * "Modified" / "Updated since applied" status, the missing-font check, and the controller's
//   statuses (invalid name, limit, newer file, unwired store).

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor/src/editor/state/presets_controller.dart';
import 'package:dovo_editor/src/editor/text/font_library_controller.dart' show FontLibraryState;
import 'package:dovo_editor_core/formats.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_core/store.dart';
import 'package:dovo_render/plan.dart';

import 'presets_rig.dart';

EditProject _project(String id) => transcriptProject(ProjectId(id));

LibraryFont _font(String sha) => LibraryFont(
      sha256: sha,
      info: SfntInfo(
        family: 'Imported Sans',
        style: 'Regular',
        weightClass: 400,
        italic: false,
        scripts: const {FontScript.latin},
        fsType: 0,
        glyphCount: 100,
        outlines: SfntOutlines.trueType,
      ),
      displayName: 'Imported Sans',
      sizeBytes: 1000,
      importedAt: DateTime.utc(2026, 11, 22),
    );

Future<({ProviderContainer container, PresetsController controller})> _ready(PresetStore? store) async {
  final container = ProviderContainer(
    overrides: [presetStoreOrNullProvider.overrideWithValue(store)],
  );
  addTearDown(container.dispose);
  final c = container.read(presetsControllerProvider.notifier);
  await c.refresh();
  return (container: container, controller: c);
}

void main() {
  group('applying', () {
    for (final preset in BuiltInSubtitlePresets.all) {
      test('built-in ${preset.id} applies exactly, as one command', () {
        final before = _project('pr_a');
        final command = applyPresetCommand(Tr.t, preset);
        expect(command, isA<ApplySubtitlePreset>());
        final after = applied(before, [command]);
        final data = laneData(after);
        expect(SubtitlePresetValues.of(data), preset.values);
        expect(data.presetRef, preset.ref);
        expect(data.presetRef!.builtIn, isTrue);
        expect(data.speakers, laneData(before).speakers, reason: 'only the preset values change');
        expect(after.tracks.firstWhere((t) => t.id == Tr.t).items, before.tracks.firstWhere((t) => t.id == Tr.t).items);
        final status = TrackPresetStatus.of(data, const []);
        expect(status.preset, preset);
        expect(status.modified, isFalse);
        expect(status.newerRevision, isFalse);
      });
    }

    test('a user preset saved in project A applies in project B (and after a restart)', () async {
      final world = PresetsWorld();
      final a = applied(_project('pr_a'), [
        applyPresetCommand(Tr.t, BuiltInSubtitlePresets.cinema),
        SetSubtitleStyle(Tr.t, BuiltInSubtitlePresets.cinema.values.style.copyWith(fontSizePt: 51, italic: true)),
        SetSubtitlePosition(Tr.t, const CustomSubtitlePosition(0.4)),
      ]);
      final values = SubtitlePresetValues.of(laneData(a));
      final mA = await _ready(world.store());
      final saved = await mA.controller.save('  Story   time ', values);
      expect(saved.status, PresetOpStatus.done);
      expect(saved.preset!.name, 'Story time');
      expect(mA.container.read(presetsControllerProvider).presets, [saved.preset]);
      expect(world.hasFile, isTrue);

      // Project B, after the app restarted: a new store instance reads the same file.
      final mB = await _ready(world.store());
      final preset = mB.container.read(presetsControllerProvider).byId(saved.preset!.id)!;
      final b = applied(_project('pr_b'), [applyPresetCommand(Tr.t, preset)]);
      final data = laneData(b);
      expect(SubtitlePresetValues.of(data), values);
      expect(data.presetRef, SubtitlePresetRef(id: preset.id, builtIn: false, revision: 1));
      expect(TrackPresetStatus.of(data, mB.container.read(presetsControllerProvider).presets).modified, isFalse);
    });

    test('deleting or updating a preset leaves tracks that used it unchanged', () async {
      final world = PresetsWorld();
      final m = await _ready(world.store());
      final c = m.controller;
      const values = SubtitlePresetValues(style: SubtitleStyle(fontSizePt: 64, bold: true), position: SubtitlePosition.top);
      final preset = (await c.save('Big top', values)).preset!;
      final project = applied(_project('pr_a'), [applyPresetCommand(Tr.t, preset)]);
      final before = laneData(project);

      final updated = await c.update(preset.id, const SubtitlePresetValues(style: SubtitleStyle(fontSizePt: 30)));
      expect(updated.preset!.revision, 2);
      expect(laneData(project), before, reason: 'the track copied the values');
      final stale = TrackPresetStatus.of(before, m.container.read(presetsControllerProvider).presets);
      expect(stale.newerRevision, isTrue);
      expect(stale.modified, isFalse, reason: 'older revisions are not compared');

      expect((await c.delete(preset.id)).status, PresetOpStatus.done);
      expect(m.container.read(presetsControllerProvider).presets, isEmpty);
      expect(laneData(project), before);
      expect(SubtitlePresetValues.of(laneData(project)), values);
      final gone = TrackPresetStatus.of(before, m.container.read(presetsControllerProvider).presets);
      expect(gone.ref, preset.ref);
      expect(gone.preset, isNull);
      expect(gone.modified, isFalse);
      // A fresh read agrees.
      expect(await world.store().list(), isEmpty);
    });
  });

  group('status', () {
    test('"Modified" when the track diverges from the revision it applied; not when it matches again', () {
      const p = BuiltInSubtitlePresets.youtubeClassic;
      final project = applied(_project('pr_a'), [applyPresetCommand(Tr.t, p)]);
      final changed = applied(project, [SetSubtitleStyle(Tr.t, p.values.style.copyWith(fontSizePt: 60))]);
      expect(TrackPresetStatus.of(laneData(changed), const []).modified, isTrue);
      expect(p.isModifiedOn(changed.tracks.firstWhere((t) => t.id == Tr.t).subtitle!), isTrue);
      final back = applied(changed, [SetSubtitleStyle(Tr.t, p.values.style)]);
      expect(TrackPresetStatus.of(laneData(back), const []).modified, isFalse);
      expect(TrackPresetStatus.of(const SubtitleTrackData(), const []), const TrackPresetStatus());
    });

    test('a track with no preset uses none', () {
      final s = TrackPresetStatus.of(laneData(_project('pr_a')), const []);
      expect(s.ref, isNull);
      expect(s.uses(BuiltInSubtitlePresets.karaoke.id), isFalse);
    });
  });

  group('missing fonts', () {
    const sha = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const fontId = 'usr_0123456789abcdef';
    const values = SubtitlePresetValues(style: SubtitleStyle(fontFamily: fontId));
    const highlightOnly = SubtitlePresetValues(
      karaoke: KaraokeSettings(mode: KaraokeMode.progressive, highlight: CueStyleOverride(fontFamily: fontId)),
    );

    test('bundled fonts are never missing', () {
      for (final p in BuiltInSubtitlePresets.all) {
        expect(missingPresetFonts(p.values, FontLibraryState.unavailable), isEmpty, reason: p.id);
      }
    });

    test('imported fonts: missing without a library, absent or failed; fine when present; unknown while reading', () {
      expect(presetFontIds(highlightOnly), contains(fontId));
      expect(missingPresetFonts(values, FontLibraryState.unavailable), {fontId});
      expect(missingPresetFonts(highlightOnly, FontLibraryState.unavailable), {fontId});
      expect(missingPresetFonts(values, const FontLibraryState(available: true)), isEmpty, reason: 'still reading');
      expect(missingPresetFonts(values, const FontLibraryState(available: true, ready: true)), {fontId});
      final has = FontLibraryState(available: true, ready: true, fonts: [_font(sha)]);
      expect(has.byId(fontId), isNotNull);
      expect(missingPresetFonts(values, has), isEmpty);
      expect(missingPresetFonts(values, has.copyWith(failed: {fontId})), {fontId});
      expect(missingPresetFonts(values, const FontLibraryState(available: true, ready: true, error: true)), {fontId});
    });
  });

  group('controller', () {
    test('without a store: built-ins only, every change is unavailable', () async {
      final m = await _ready(null);
      final c = m.controller;
      expect(m.container.read(presetsControllerProvider), PresetsState.unavailable);
      expect((await c.save('Name', const SubtitlePresetValues())).status, PresetOpStatus.unavailable);
      expect((await c.duplicate(BuiltInSubtitlePresets.cinema.id)).status, PresetOpStatus.unavailable);
    });

    test('names: trimmed, 1–60 characters', () async {
      final m = await _ready(PresetsWorld().store());
      final c = m.controller;
      expect((await c.save('   ', const SubtitlePresetValues())).status, PresetOpStatus.invalidName);
      expect((await c.save('x' * 61, const SubtitlePresetValues())).status, PresetOpStatus.invalidName);
      final ok = await c.save('Fine', const SubtitlePresetValues());
      expect((await c.rename(ok.preset!.id, '')).status, PresetOpStatus.invalidName);
      expect((await c.rename(ok.preset!.id, ' Better ')).preset!.name, 'Better');
      expect(m.container.read(presetsControllerProvider).presets.single.name, 'Better');
    });

    test('duplicating a built-in makes an editable copy', () async {
      final m = await _ready(PresetsWorld().store());
      final copy = (await m.controller.duplicate(BuiltInSubtitlePresets.tiktokBold.id)).preset!;
      expect(copy.builtIn, isFalse);
      expect(copy.name, 'TikTok bold copy');
      expect(copy.values, BuiltInSubtitlePresets.tiktokBold.values);
      expect(m.container.read(presetsControllerProvider).presets, [copy]);
    });

    test('the 100-preset limit', () async {
      final m = await _ready(PresetsWorld().store());
      final c = m.controller;
      for (var i = 0; i < maxUserSubtitlePresets; i++) {
        expect((await c.save('P$i', const SubtitlePresetValues())).status, PresetOpStatus.done);
      }
      expect((await c.save('One more', const SubtitlePresetValues())).status, PresetOpStatus.limitReached);
      expect((await c.duplicate(BuiltInSubtitlePresets.minimal.id)).status, PresetOpStatus.limitReached);
      expect(m.container.read(presetsControllerProvider).presets, hasLength(maxUserSubtitlePresets));
    });

    test('a file from a newer version is read but never written', () async {
      final world = PresetsWorld();
      final seed = world.store();
      final kept = (await seed.save('Kept', const SubtitlePresetValues())).toJson();
      world.memory.putFile(
        FilePresetStore.pathOf(presetRoots),
        utf8.encode(jsonEncode({'format': FilePresetStore.format, 'schema': 9, 'presets': [kept]})),
      );
      final m = await _ready(world.store());
      final c = m.controller;
      expect(m.container.read(presetsControllerProvider).presets.single.name, 'Kept');
      expect((await c.save('New', const SubtitlePresetValues())).status, PresetOpStatus.readOnly);
      expect((await c.delete(m.container.read(presetsControllerProvider).presets.single.id)).status, PresetOpStatus.readOnly);
    });

    test('a failing read reports an error state; retry recovers', () async {
      final store = _FlakyStore(PresetsWorld().store());
      final m = await _ready(store);
      expect(m.container.read(presetsControllerProvider).error, isTrue);
      expect(m.container.read(presetsControllerProvider).ready, isTrue);
      store.fail = false;
      await m.controller.refresh();
      expect(m.container.read(presetsControllerProvider).error, isFalse);
    });
  });
}

final class _FlakyStore implements PresetStore {
  _FlakyStore(this.inner);

  final PresetStore inner;
  bool fail = true;

  @override
  Future<List<SubtitlePreset>> list() => fail ? Future.error(const StoreFailure(StoreFailureKind.io, 'presets')) : inner.list();

  @override
  Future<SubtitlePreset?> byId(String id) => inner.byId(id);

  @override
  Future<SubtitlePreset> save(String name, SubtitlePresetValues values) => inner.save(name, values);

  @override
  Future<SubtitlePreset> update(String id, SubtitlePresetValues values) => inner.update(id, values);

  @override
  Future<SubtitlePreset> rename(String id, String name) => inner.rename(id, name);

  @override
  Future<SubtitlePreset> duplicate(String id, {String? name}) => inner.duplicate(id, name: name);

  @override
  Future<void> delete(String id) => inner.delete(id);
}
