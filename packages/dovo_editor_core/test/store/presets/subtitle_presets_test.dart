// OWNER: AIS-23
//
// The subtitle preset model (D-62): the five built-ins with their values and revisions, applying
// and "Modified", names, ids and the JSON form of preset entries.

import 'dart:convert';

import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:test/test.dart';

SubtitlePresetValues roundTrip(SubtitlePresetValues v) => SubtitlePresetValues.tryFromJson(jsonDecode(jsonEncode(v.toJson())))!;

void main() {
  group('built-ins', () {
    test('five presets in display order with unique, well-formed refs', () {
      expect(BuiltInSubtitlePresets.all.map((p) => p.name), ['YouTube classic', 'TikTok bold', 'Karaoke', 'Cinema', 'Minimal']);
      expect(BuiltInSubtitlePresets.all.map((p) => p.id).toSet(), hasLength(5));
      for (final p in BuiltInSubtitlePresets.all) {
        expect(p.builtIn, isTrue);
        expect(p.revision, greaterThanOrEqualTo(1));
        expect(p.ref.isWellFormed, isTrue, reason: p.id);
        expect(p.ref, SubtitlePresetRef(id: p.id, builtIn: true, revision: p.revision));
        expect(BuiltInSubtitlePresets.byId(p.id), same(p));
        expect(isUserSubtitlePresetId(p.id), isFalse);
      }
      expect(BuiltInSubtitlePresets.byId('builtin.nope'), isNull);
    });

    test('values follow the D-62 table', () {
      final yt = BuiltInSubtitlePresets.youtubeClassic.values;
      expect((yt.style.fontFamily, yt.style.fontSizePt, yt.style.color), ('figtree', 42, 0xFFFFFFFF));
      expect(yt.style.background, isNotNull);
      expect((yt.style.background!.color, yt.style.background!.opacity), (0xFF000000, 0.75));
      expect(yt.position, SubtitlePosition.bottom);

      final tt = BuiltInSubtitlePresets.tiktokBold.values;
      expect((tt.style.fontFamily, tt.style.fontSizePt, tt.style.bold), ('montserrat', 56, true));
      expect(tt.style.outline, const StrokeStyle(color: 0xFF000000, widthPt: 6));
      expect(tt.style.background, isNull);
      expect((tt.style.maxLines, tt.style.maxWidth), (1, 0.8));
      expect(tt.position, const CustomSubtitlePosition(0.62));

      final k = BuiltInSubtitlePresets.karaoke.values;
      expect((k.style.fontFamily, k.style.fontSizePt, k.style.bold), ('figtree', 48, true));
      expect(k.style.outline, isNotNull);
      expect(k.karaoke.mode, KaraokeMode.progressive);
      expect(k.karaoke.highlight.color, 0xFFFFD400, reason: 'yellow');
      expect(k.position, SubtitlePosition.bottom);

      final c = BuiltInSubtitlePresets.cinema.values;
      expect((c.style.fontFamily, c.style.fontSizePt), ('lora', 40));
      expect(c.style.color, isNot(0xFFFFFFFF), reason: 'off-white');
      expect(c.style.shadow, isNotNull);
      expect(c.style.background, isNull);

      final m = BuiltInSubtitlePresets.minimal.values;
      expect((m.style.fontFamily, m.style.fontSizePt), ('inter', 38));
      expect(m.style.shadow!.opacity, 0.3);
      expect(m.style.background, isNull);

      for (final p in BuiltInSubtitlePresets.all) {
        expect(p.values.speakerDisplay, SpeakerDisplay.none);
        expect(p.values.emotionStyles, isFalse);
      }
    });

    test('built-in values are within the model ranges (they survive a JSON round trip unchanged)', () {
      for (final p in BuiltInSubtitlePresets.all) {
        expect(roundTrip(p.values), p.values, reason: p.id);
        final s = p.values.style;
        expect(s.fontSizePt, inInclusiveRange(8, 200));
        expect(s.maxLines, inInclusiveRange(1, 3));
        expect(s.maxWidth, inInclusiveRange(0.1, 1));
      }
    });
  });

  group('applying', () {
    test('applyTo copies the values and records the ref; other fields stay', () {
      const track = SubtitleTrackData(language: 'en', burnIn: false, direction: SubtitleDirection.rtl);
      final preset = BuiltInSubtitlePresets.tiktokBold;
      final applied = preset.values.applyTo(track, presetRef: preset.ref);
      expect(applied.style, preset.values.style);
      expect(applied.position, preset.values.position);
      expect(applied.presetRef, preset.ref);
      expect((applied.language, applied.burnIn, applied.direction), ('en', false, SubtitleDirection.rtl));
      expect(preset.values.matches(applied), isTrue);
      expect(preset.isModifiedOn(applied), isFalse);
      final edited = applied.copyWith(style: applied.style.copyWith(fontSizePt: 60));
      expect(preset.isModifiedOn(edited), isTrue);
      expect(BuiltInSubtitlePresets.cinema.isModifiedOn(edited), isFalse, reason: 'not the referenced preset');
    });

    test('SubtitlePresetValues.of reads a track', () {
      const track = SubtitleTrackData(speakerDisplay: SpeakerDisplay.prefixAndColor, emotionStyles: true);
      final v = SubtitlePresetValues.of(track);
      expect((v.speakerDisplay, v.emotionStyles), (SpeakerDisplay.prefixAndColor, true));
      expect(const SubtitlePresetValues(), SubtitlePresetValues.of(const SubtitleTrackData()));
    });
  });

  group('names and ids', () {
    test('normalizeSubtitlePresetName', () {
      expect(normalizeSubtitlePresetName('  My   style \n'), 'My style');
      expect(normalizeSubtitlePresetName('   '), isNull);
      expect(normalizeSubtitlePresetName('a' * 60), 'a' * 60);
      expect(normalizeSubtitlePresetName('a' * 61), isNull);
      expect(normalizeSubtitlePresetName('👩‍👩‍👧' * 60), isNotNull, reason: 'graphemes, not code units');
    });

    test('user ids', () {
      expect(isUserSubtitlePresetId('up_A1b2C3d4E5f6'), isTrue);
      expect(isUserSubtitlePresetId('up_A1b2C3d4E5f'), isFalse);
      expect(isUserSubtitlePresetId('builtin.cinema'), isFalse);
      expect(isUserSubtitlePresetId('up_A1b2C3d4E5f!'), isFalse);
    });
  });

  group('JSON', () {
    test('a fully loaded value set round-trips', () {
      const v = SubtitlePresetValues(
        style: SubtitleStyle(
          fontFamily: 'usr_0123456789abcdef',
          fontSizePt: 51.5,
          bold: true,
          italic: true,
          color: 0x80FF0010,
          background: BoxStyle(color: 0xFF112233, opacity: 0.4, paddingPt: 10, cornerRadiusPt: 3),
          outline: StrokeStyle(color: 0xFFABCDEF, widthPt: 2.5),
          shadow: ShadowStyle(color: 0xFF010203, opacity: 0.2, blurPt: 4, distancePt: 1, angleDeg: 45),
          maxLines: 3,
          maxWidth: 0.7,
          align: TextAlignH.left,
          underline: true,
          letterSpacing: 5,
          lineHeight: 1.5,
        ),
        karaoke: KaraokeSettings(
          mode: KaraokeMode.fill,
          highlight: CueStyleOverride(
            fontFamily: 'inter',
            sizeScale: 1.2,
            bold: false,
            italic: true,
            underline: true,
            strike: false,
            color: 0xFF00FF00,
            highlight: Opt.value(0x7F000000),
            outline: Opt.off(),
            shadow: Opt.value(ShadowStyle(opacity: 0.9)),
          ),
        ),
        position: SubtitlePosition.top,
        speakerDisplay: SpeakerDisplay.color,
        emotionStyles: true,
      );
      expect(roundTrip(v), v);
      expect(roundTrip(const SubtitlePresetValues(position: CustomSubtitlePosition(0.25))).position,
          const CustomSubtitlePosition(0.25));
      final json = jsonEncode(v.toJson());
      expect(json, contains('"color":"#FF001080"'), reason: 'colours as #RRGGBBAA');
    });

    test('malformed values are null; out-of-range numbers are clamped', () {
      final good = BuiltInSubtitlePresets.youtubeClassic.values.toJson();
      expect(SubtitlePresetValues.tryFromJson(null), isNull);
      expect(SubtitlePresetValues.tryFromJson({...good, 'speakerDisplay': 'loud'}), isNull);
      expect(SubtitlePresetValues.tryFromJson({...good, 'position': 'middle'}), isNull);
      final style = Map<String, Object?>.of(good['style']! as Map<String, Object?>);
      expect(SubtitlePresetValues.tryFromJson({...good, 'style': {...style, 'color': 'red'}}), isNull);
      expect(SubtitlePresetValues.tryFromJson({...good, 'style': {...style, 'font': ''}}), isNull);
      expect(SubtitlePresetValues.tryFromJson({...good, 'style': {...style, 'size': 'big'}}), isNull);
      final clamped = SubtitlePresetValues.tryFromJson({
        ...good,
        'style': {...style, 'size': 999, 'maxLines': 9, 'lineHeight': 0},
      })!;
      expect((clamped.style.fontSizePt, clamped.style.maxLines, clamped.style.lineHeight), (200, 3, SubtitleStyle.minLineHeight));
    });

    test('preset entries round-trip and reject bad ids, names and revisions', () {
      final preset = SubtitlePreset(
        id: 'up_A1b2C3d4E5f6',
        name: 'Bold yellow',
        values: BuiltInSubtitlePresets.karaoke.values,
        revision: 3,
        updatedAt: DateTime.utc(2026, 11, 22, 10),
      );
      expect(SubtitlePreset.tryFromJson(jsonDecode(jsonEncode(preset.toJson()))), preset);
      final j = preset.toJson();
      expect(SubtitlePreset.tryFromJson({...j, 'id': 'builtin.karaoke'}), isNull);
      expect(SubtitlePreset.tryFromJson({...j, 'name': '  '}), isNull);
      expect(SubtitlePreset.tryFromJson({...j, 'rev': 0}), isNull);
      expect(SubtitlePreset.tryFromJson({...j, 'updated': 'yesterday'}), isNull);
      expect(SubtitlePreset.tryFromJson({...j, 'values': <String, Object?>{}}), isNull);
    });
  });
}
