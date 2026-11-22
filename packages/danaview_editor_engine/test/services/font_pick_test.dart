// OWNER: AIS-24
//
// The font pick kind through the mobile engine (AI_STUDIO_PLAN AIS-24, D-61): `MediaPickKind.font`
// maps to `MediaPickKindMsg.font` through the real Pigeon codec, the existing kinds keep their
// wire indices, a Photos font request is refused in Dart before any channel call, and the
// contract kit's font case is green on MobileMediaPicker over mocked channels and on the fake.

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/model.dart' show MediaOrigin, PickedMedia;
import 'package:danaview_editor_engine/src/mobile_platform_services.dart';
import 'package:danaview_editor_engine/src/pigeon/conversions.dart';
import 'package:danaview_editor_engine/src/pigeon/engine_api.g.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';
import 'package:danaview_editor_engine_api/testing.dart';

import 'support/services_harness.dart';

/// An engine whose picker is [picker]; the font case uses nothing else.
final class _PickerOnlyEngine implements EditorEngine {
  _PickerOnlyEngine(this.picker);

  @override
  final MediaPicker picker;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

PickedMediaMsg _msgOf(PickedMedia p) => PickedMediaMsg(
      uri: p.uri,
      displayName: p.displayName,
      origin: switch (p.origin) {
        MediaOrigin.photos => PickOriginMsg.photos,
        MediaOrigin.drop => PickOriginMsg.drop,
        _ => PickOriginMsg.files,
      },
      isTemporaryCopy: p.isTemporaryCopy,
      sizeBytes: p.sizeBytes,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ServicesHarness h;
  setUp(() => h = ServicesHarness());
  tearDown(() => h.dispose());

  test('every pick kind maps to the message of the same name; existing wire indices are unchanged', () {
    expect(MediaPickKindMsg.values.map((k) => k.name), ['video', 'audio', 'image', 'lut', 'subtitle', 'font']);
    for (final kind in MediaPickKind.values) {
      final msg = mediaPickRequestToMsg(MediaPickRequest(source: MediaPickSource.files, kinds: {kind}));
      expect(msg.kinds.single.name, kind.name);
      expect(msg.kinds.single.index, kind.index, reason: 'wire index of ${kind.name}');
    }
    final all = mediaPickRequestToMsg(MediaPickRequest(source: MediaPickSource.files, kinds: MediaPickKind.values.toSet()));
    expect(all.kinds, MediaPickKindMsg.values, reason: 'kinds are sent in enum order');
  });

  test('a Files font pick sends kind font through the codec and maps the temporary copies back', () async {
    h.host.on(
      'PlatformHostApi',
      'pick',
      (_) => [
        PickedMediaMsg(
            uri: 'file:///c/danaview/editor/work/picks/u1/Inter.ttf',
            displayName: 'Inter.ttf',
            origin: PickOriginMsg.files,
            isTemporaryCopy: true,
            sizeBytes: 4096),
      ],
    );
    final picked = await MobileMediaPicker(h.channels)
        .pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.font}, multiple: false));
    final sent = h.argsOf('PlatformHostApi', 'pick').single.single! as MediaPickRequestMsg;
    expect((sent.source, sent.multiple), (MediaPickSourceMsg.files, false));
    expect(sent.kinds, [MediaPickKindMsg.font]);
    expect(picked, const [
      PickedMedia(
          uri: 'file:///c/danaview/editor/work/picks/u1/Inter.ttf',
          displayName: 'Inter.ttf',
          origin: MediaOrigin.files,
          isTemporaryCopy: true,
          sizeBytes: 4096),
    ]);
    expect(picked.where((p) => isFontPickName(p.displayName)), hasLength(1));
  });

  test('a font pick from Photos is refused before any channel call', () async {
    h.host.on('PlatformHostApi', 'pick', (_) => <PickedMediaMsg>[]);
    await expectLater(
      MobileMediaPicker(h.channels)
          .pick(const MediaPickRequest(source: MediaPickSource.photos, kinds: {MediaPickKind.image, MediaPickKind.font})),
      throwsEngineError(EngineErrorCode.internal),
    );
    expect(h.argsOf('PlatformHostApi', 'pick'), isEmpty);
  });

  test('existing kinds still go to native unchanged (Photos video and image, Files LUT and subtitle)', () async {
    h.host.on('PlatformHostApi', 'pick', (_) => <PickedMediaMsg>[]);
    final picker = MobileMediaPicker(h.channels);
    await picker.pick(const MediaPickRequest(source: MediaPickSource.photos, kinds: {MediaPickKind.video, MediaPickKind.image}));
    await picker.pick(const MediaPickRequest(source: MediaPickSource.files, kinds: {MediaPickKind.subtitle, MediaPickKind.lut}));
    final sent = h.argsOf('PlatformHostApi', 'pick').map((a) => a.single! as MediaPickRequestMsg).toList();
    expect(sent.map((m) => m.source), [MediaPickSourceMsg.photos, MediaPickSourceMsg.files]);
    expect(sent[0].kinds, [MediaPickKindMsg.video, MediaPickKindMsg.image]);
    expect(sent[1].kinds, [MediaPickKindMsg.lut, MediaPickKindMsg.subtitle]);
  });

  test('the contract kit font case is green on the mobile picker and on the fake', () async {
    var next = const <PickedMedia>[];
    h.host.on('PlatformHostApi', 'pick', (_) => next.map(_msgOf).toList());
    final mobile = _PickerOnlyEngine(MobileMediaPicker(h.channels));
    expect(
      await checkFontPickContract(mobile, FontPickContractProbe(arrangeNextPick: (items) => next = items, workDirectory: '/c/danaview/editor/work')),
      isEmpty,
    );
    final fake = FakeEditorEngine();
    expect(await checkFontPickContract(fake, FontPickContractProbe(arrangeNextPick: (items) => fake.picker.nextPicks = items)), isEmpty);
  });
}
