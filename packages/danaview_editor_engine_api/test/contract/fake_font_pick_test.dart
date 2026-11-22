// OWNER: AIS-24
//
// The font pick kind on the API (AI_STUDIO_PLAN AIS-24, D-61): `MediaPickKind.font` appended after
// the existing kinds (their order and indices unchanged), the font name check callers apply to
// picks, the fake's Files-only rule, and the contract kit's font case green on the fake and
// sensitive to a picker that breaks it.

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/model.dart' show MediaOrigin, PickedMedia;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';
import 'package:danaview_editor_engine_api/testing.dart';

FontPickContractProbe _probeOf(FakeEditorEngine e) => FontPickContractProbe(arrangeNextPick: (items) => e.picker.nextPicks = items);

/// An engine whose picker is [picker]; nothing else is used by the font case.
final class _PickerOnlyEngine implements EditorEngine {
  _PickerOnlyEngine(this.picker);

  @override
  final MediaPicker picker;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// A picker that ignores the Files-only rule and returns its picks in reverse order.
final class _ReversingPicker implements MediaPicker {
  List<PickedMedia> nextPicks = const [];

  @override
  Future<List<PickedMedia>> pick(MediaPickRequest request) async {
    final out = nextPicks.reversed.toList();
    nextPicks = const [];
    return out;
  }
}

/// A picker that throws the wrong failure for Photos and never reports a cancel.
final class _StickyPicker implements MediaPicker {
  @override
  Future<List<PickedMedia>> pick(MediaPickRequest request) async {
    if (request.source == MediaPickSource.photos) throw EngineFailure.of(EngineErrorCode.permissionDenied);
    return const [PickedMedia(uri: 'file:///c/danaview/editor/work/picks/u/notes.txt', displayName: 'notes.txt', origin: MediaOrigin.files)];
  }
}

void main() {
  group('MediaPickKind.font', () {
    test('is appended after the existing kinds, which keep their order and indices', () {
      expect(MediaPickKind.values, [
        MediaPickKind.video,
        MediaPickKind.audio,
        MediaPickKind.image,
        MediaPickKind.lut,
        MediaPickKind.subtitle,
        MediaPickKind.font,
      ]);
      expect(MediaPickKind.values.map((k) => k.index), [0, 1, 2, 3, 4, 5]);
    });

    test('isFontPickName accepts .ttf and .otf names in any case only', () {
      expect(fontPickExtensions, {'ttf', 'otf'});
      for (final name in ['Inter.ttf', 'Noto Sans.OTF', 'a.b.TtF', 'x.otf']) {
        expect(isFontPickName(name), isTrue, reason: name);
      }
      for (final name in ['.ttf', 'Inter', 'Inter.', 'fonts.ttc', 'Inter.woff2', 'font.dfont', 'Inter.ttf.zip', 'otf', '']) {
        expect(isFontPickName(name), isFalse, reason: name);
      }
    });
  });

  group('FakeMediaPicker', () {
    test('refuses a font pick from Photos as a caller bug, keeping the scripted picks', () async {
      final e = FakeEditorEngine();
      const pick = PickedMedia(uri: 'file:///c/danaview/editor/work/picks/u/a.ttf', displayName: 'a.ttf', origin: MediaOrigin.files, isTemporaryCopy: true);
      e.picker.nextPicks = const [pick];
      await expectLater(
        e.picker.pick(const MediaPickRequest(source: MediaPickSource.photos, kinds: {MediaPickKind.font, MediaPickKind.image})),
        throwsA(isA<EngineError>().having((f) => f.code, 'code', EngineErrorCode.internal)),
      );
      expect(e.picker.requests, hasLength(1));
      expect(e.calls, contains('picker.pick'));
      final picked = await e.picker.pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.font}, multiple: false));
      expect(picked, [pick]);
      expect(e.picker.requests.last.kinds, {MediaPickKind.font});
    });

    test('existing kinds keep their behaviour (Photos video and image, Files LUT and subtitle)', () async {
      final e = FakeEditorEngine();
      for (final request in const [
        MediaPickRequest(source: MediaPickSource.photos, kinds: {MediaPickKind.video, MediaPickKind.image}),
        MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.lut}),
        MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.subtitle}),
        MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.audio, MediaPickKind.video}),
      ]) {
        e.picker.nextPicks = const [PickedMedia(uri: 'file:///x/a', displayName: 'a', origin: MediaOrigin.files)];
        expect(await e.picker.pick(request), hasLength(1));
      }
    });

    test('an injected failure still wins', () async {
      final e = FakeEditorEngine();
      e.failNext['picker.pick'] = EngineFailure.of(EngineErrorCode.busy);
      await expectLater(
        e.picker.pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.font})),
        throwsA(isA<EngineError>().having((f) => f.code, 'code', EngineErrorCode.busy)),
      );
    });
  });

  group('contract kit font case', () {
    test('is green on the fake, alone and as part of checkEngineContract', () async {
      final e = FakeEditorEngine();
      expect(await checkFontPickContract(e, _probeOf(e)), isEmpty);
      final full = FakeEditorEngine();
      expect(await checkEngineContract(full, fontPick: _probeOf(full)), isEmpty);
      expect(full.picker.requests.where((r) => r.kinds.contains(MediaPickKind.font)), hasLength(3));
    });

    test('catches a picker that ignores the Files-only rule or reorders picks', () async {
      final picker = _ReversingPicker();
      final v = await checkFontPickContract(
        _PickerOnlyEngine(picker),
        FontPickContractProbe(arrangeNextPick: (items) => picker.nextPicks = items),
      );
      expect(v, contains('a font pick from Photos must throw EngineError(internal)'));
      expect(v.where((m) => m.contains('in order and unchanged')), isNotEmpty);
    });

    test('catches a wrong Photos failure, non-font names and a lost cancel', () async {
      final v = await checkFontPickContract(_PickerOnlyEngine(_StickyPicker()), FontPickContractProbe(arrangeNextPick: (_) {}));
      expect(v, contains('a font pick from Photos threw permissionDenied, expected internal'));
      expect(v, contains('a Files font pick returned 1 items, expected 2'));
      expect(v, contains('a cancelled font pick must be an empty list'));
    });
  });
}
