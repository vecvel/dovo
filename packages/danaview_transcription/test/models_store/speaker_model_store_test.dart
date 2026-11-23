// OWNER: AIS-45
//
// The speaker-model store (AIS-45 acceptance): zero network before consent (HttpOverrides spy),
// the consented two-file download through the AI-09 downloader against a loopback fake
// huggingface.co serving the owner's staged files (never downloaded again), SHA-256 verified after
// the download, a cancelled download leaves no file behind, corrupt and lost-manifest paths, delete,
// and the unpublished-repository guard. Synthetic ONNX-headed files cover the same paths when the
// staged folder is absent.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_transcription/danaview_transcription.dart';
import 'package:path/path.dart' as p;

import 'support/fake_model_server.dart';
import 'support/harness.dart';

final String _staged = Platform.environment['DANAVIEW_DIARIZATION_MODELS'] ?? '${Platform.environment['HOME']}/danaview-models/diarization';

/// Records every HttpClient created in its zone (they still work, so the loopback server answers).
final class _Spy extends HttpOverrides {
  int clients = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    return super.createHttpClient(context);
  }
}

Uint8List _onnxBytes(int length, int seed) {
  final rnd = math.Random(seed);
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rnd.nextInt(256);
  }
  out.setRange(0, 4, const [0x08, 0x07, 0x12, 0x0d]);
  return out;
}

SpeechModelSpec _spec(String id, Uint8List data) => SpeechModelSpec(
      id: id,
      tier: SpeechModelTier.fast,
      fileName: '$id.onnx',
      url: 'https://huggingface.co/test/speakers/resolve/rev/$id.onnx',
      bytes: data.length,
      sha256: sha256.convert(data).toString(),
      minDeviceRamBytes: 0,
      peakMemoryBudgetBytes: 0,
      format: SpeechModelFileFormat.onnx,
    );

SpeakerModelSpec _pack(String id, SpeechModelSpec seg, SpeechModelSpec emb) => SpeakerModelSpec(
      id: id,
      segmentation: seg,
      embedding: emb,
      clusteringThreshold: 0.7,
      numThreads: 2,
      minDeviceRamBytes: 0,
      peakMemoryBudgetBytes: 1,
    );

UserConsent _consent(SpeakerModelSpec pack) => UserConsent.accepted(ConsentDisclosure.ofSpeakers(pack), acceptedAt: DateTime.utc(2026, 11, 23));

final class _Rig {
  _Rig._(this.dir, this.server);

  final Directory dir;
  final FakeModelServer server;
  final FakePlatform platform = FakePlatform();
  final CountingWakelock wakelock = CountingWakelock();
  bool inUse = false;

  late SpeakerModelSpec pack;
  late SpeakerModelSpec pack2;
  late Map<String, Uint8List> data;

  static Future<_Rig> create({bool staged = false}) async {
    final dir = await Directory.systemTemp.createTemp('danaview_speakers_');
    final rig = _Rig._(dir, await FakeModelServer.start());
    if (staged) {
      final seg = File('$_staged/segmentation/sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx').readAsBytesSync();
      final emb = File('$_staged/nemo_en_titanet_small.onnx').readAsBytesSync();
      rig.pack = SpeakerModelCatalog.recommended;
      rig.data = {SpeakerModelCatalog.segmentation.id: seg, SpeakerModelCatalog.titanetSmall.id: emb};
      rig.pack2 = SpeakerModelCatalog.wespeakerFallback;
    } else {
      final seg = _onnxBytes(48 * 1024, 1);
      final emb = _onnxBytes(160 * 1024, 2);
      final emb2 = _onnxBytes(64 * 1024, 3);
      final segSpec = _spec('test-seg', seg);
      rig.pack = _pack('test-pack', segSpec, _spec('test-emb', emb));
      rig.pack2 = _pack('test-pack-2', segSpec, _spec('test-emb-2', emb2));
      rig.data = {'test-seg': seg, 'test-emb': emb, 'test-emb-2': emb2};
    }
    for (final f in [...rig.pack.files, if (!staged) rig.pack2.embedding]) {
      rig.server.serve(f, rig.data[f.id]!);
    }
    return rig;
  }

  ModelDownloaderConfig get loopback => ModelDownloaderConfig(
        appVersion: '1.0.0',
        urlFor: (spec) => server.resolveUrl(spec.fileName),
        isAllowedRedirect: (_) => true,
        delay: (_) async {},
        progressInterval: Duration.zero,
      );

  FileSpeakerModelStore store({ModelDownloaderConfig? config, bool published = true, List<SpeakerModelSpec>? packs}) => FileSpeakerModelStore(
        supportDirectory: dir.path,
        platform: platform,
        wakelock: wakelock,
        isModelInUse: () => inUse,
        config: config ?? loopback,
        packs: packs ?? [pack, pack2],
        catalogPublished: published,
      );

  String get modelsDir => p.join(dir.path, 'danaview', 'speech', 'models');

  /// Every file under the models folder except the store's own manifest.
  List<String> leftovers() {
    final d = Directory(modelsDir);
    if (!d.existsSync()) return const [];
    return [
      for (final e in d.listSync(recursive: true))
        if (e is File && p.basename(e.path) != 'speakers_manifest.json') p.basename(e.path),
    ];
  }

  Future<void> dispose() async {
    await server.close();
    if (dir.existsSync()) await dir.delete(recursive: true);
  }
}

void main() {
  late _Rig rig;

  tearDown(() => rig.dispose());

  group('before consent', () {
    setUp(() async => rig = await _Rig.create());

    test('nothing opens a connection: status, files, delete, corrupt, watch and refused downloads', () async {
      final spy = _Spy();
      await HttpOverrides.runZoned(() async {
        // The production configuration (catalog URLs), so any request would be a real one.
        final store = rig.store(config: const ModelDownloaderConfig());
        final sub = store.watch().listen((_) {});
        expect(await store.statusOf(rig.pack.id), isA<SpeechModelMissing>());
        expect(await store.filesFor(rig.pack.id), isNull);
        expect(await store.statusOf('unknown'), isA<SpeechModelMissing>());
        await store.delete(rig.pack.id);
        await store.markCorrupt(rig.pack2.id);
        // A consent that is not the pack's disclosure is refused before any request.
        final d = ConsentDisclosure.ofSpeakers(rig.pack);
        final tampered = UserConsent.accepted(
          ConsentDisclosure.forTesting(
            modelId: d.modelId,
            fileName: d.fileName,
            host: d.host,
            cdnHost: d.cdnHost,
            sha256: d.sha256,
            totalBytes: d.totalBytes + 1,
            includesVad: false,
          ),
          acceptedAt: DateTime.utc(2026, 11, 23),
        );
        await expectFailure(store.download(tampered).done, ModelDownloadFailureKind.consentMismatch);
        // A speech-model consent never downloads speaker files.
        await expectFailure(
          store.download(UserConsent.accepted(ConsentDisclosure.of(SpeechModelCatalog.fast, includesVad: true), acceptedAt: DateTime.utc(2026))).done,
          ModelDownloadFailureKind.consentMismatch,
        );
        await sub.cancel();
      }, createHttpClient: spy.createHttpClient);
      expect(spy.clients, 0);
      expect(rig.server.requests, isEmpty);
    });

    test('an unpublished catalog never downloads from its placeholder URLs, even with consent', () async {
      final spy = _Spy();
      await HttpOverrides.runZoned(() async {
        final store = FileSpeakerModelStore(supportDirectory: rig.dir.path, platform: rig.platform);
        expect(SpeakerModelCatalog.isPublished, isFalse);
        final consent = _consent(SpeakerModelCatalog.recommended);
        await expectFailure(store.download(consent).done, ModelDownloadFailureKind.server);
        expect(store.activeDownload, isNull);
      }, createHttpClient: spy.createHttpClient);
      expect(spy.clients, 0);
    });
  });

  group('synthetic pack over loopback', () {
    setUp(() async => rig = await _Rig.create());

    test('the consented download installs both files, verified, backup-excluded, and reports ready', () async {
      final store = rig.store();
      final changes = <void>[];
      final sub = store.watch().listen(changes.add);
      final download = store.download(_consent(rig.pack));
      expect(identical(store.download(_consent(rig.pack)), download), isTrue, reason: 'the same pack joins the running download');
      expect(() => store.download(_consent(rig.pack2)), throwsStateError);
      final samples = <ModelDownloadProgress>[];
      final progress = download.progress.listen(samples.add);
      final installed = await download.done;
      await progress.cancel();
      expect(installed.spec, rig.pack.embedding);
      expect(samples.last.received, rig.pack.totalBytes);
      expect(samples.map((s) => s.total).toSet(), {rig.pack.totalBytes});

      final status = await store.statusOf(rig.pack.id);
      expect(status, isA<SpeechModelReady>());
      final files = (await store.filesFor(rig.pack.id))!;
      expect(files.pack, rig.pack);
      expect(sha256.convert(File(files.segmentationPath).readAsBytesSync()).toString(), rig.pack.segmentation.sha256);
      expect(sha256.convert(File(files.embeddingPath).readAsBytesSync()).toString(), rig.pack.embedding.sha256);
      expect(rig.platform.excluded, containsAll([files.segmentationPath, files.embeddingPath, rig.modelsDir]));
      expect(rig.leftovers()..sort(), [rig.pack.embedding.fileName, rig.pack.segmentation.fileName]..sort());
      // Each request names only a pack file; the pinned resolve comes before its CDN fetch.
      expect(rig.server.requests.map((r) => r.file).toSet(), {rig.pack.segmentation.fileName, rig.pack.embedding.fileName});
      expect(rig.server.requests.first.isResolve, isTrue);
      expect(rig.server.requests.every((r) => r.headers['user-agent'] == 'Danaview/1.0.0'), isTrue);
      expect(rig.wakelock.acquired, 1);
      expect(rig.wakelock.released, 1);
      expect(store.activeDownload, isNull);
      await Future<void>.delayed(Duration.zero);
      expect(changes, isNotEmpty);
      await sub.cancel();

      // A restart finds the files through the manifest; the other pack still needs its embedding.
      final again = rig.store();
      expect(await again.statusOf(rig.pack.id), isA<SpeechModelReady>());
      expect(await again.statusOf(rig.pack2.id), isA<SpeechModelMissing>());
    });

    test('a cancelled download (keepPartial false) leaves no file behind', () async {
      rig.server
        ..chunkSize = 4 * 1024
        ..cdnScript.add(const Cdn.stallAfter(32 * 1024));
      final store = rig.store();
      final download = store.download(_consent(rig.pack));
      await waitFor(() => rig.leftovers().any((n) => n.endsWith('.part')), reason: 'a partial on disk');
      download.cancel(keepPartial: false);
      await expectFailure(download.done, ModelDownloadFailureKind.cancelled);
      expect(rig.leftovers(), isEmpty);
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelMissing>());
      expect(store.activeDownload, isNull);
    });

    test('deleting a pack while it downloads cancels it and leaves no file behind', () async {
      rig.server
        ..chunkSize = 4 * 1024
        ..cdnScript.add(const Cdn.stallAfter(16 * 1024));
      final store = rig.store();
      final download = store.download(_consent(rig.pack));
      await waitFor(() => rig.leftovers().isNotEmpty, reason: 'a partial on disk');
      await store.delete(rig.pack.id);
      await expectFailure(download.done, ModelDownloadFailureKind.cancelled);
      expect(rig.leftovers(), isEmpty);
    });

    test('a file whose bytes do not hash to the catalog is discarded and the pack reports corrupt', () async {
      final bad = Uint8List.fromList(rig.data['test-emb']!)..[1000] ^= 0xff;
      rig.server.bodies[rig.pack.embedding.fileName] = bad;
      final store = rig.store();
      await expectFailure(store.download(_consent(rig.pack)).done, ModelDownloadFailureKind.checksumMismatch);
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelCorrupt>());
      expect(rig.leftovers().where((n) => n.startsWith('test-emb')), isEmpty);
      // A new consented download repairs it.
      rig.server.bodies[rig.pack.embedding.fileName] = rig.data['test-emb']!;
      await store.download(_consent(rig.pack)).done;
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelReady>());
    });

    test('a lost manifest is rebuilt from verified files; damaged files are removed', () async {
      final store = rig.store();
      await store.download(_consent(rig.pack)).done;
      File(p.join(rig.modelsDir, 'speakers_manifest.json')).deleteSync();
      expect(await rig.store().statusOf(rig.pack.id), isA<SpeechModelReady>());

      File(p.join(rig.modelsDir, 'speakers_manifest.json')).deleteSync();
      File(p.join(rig.modelsDir, rig.pack.embedding.fileName)).writeAsBytesSync([0x08, 0x07, 0x12, 1, 2, 3]);
      expect(await rig.store().statusOf(rig.pack.id), isA<SpeechModelMissing>());
      expect(rig.leftovers(), [rig.pack.segmentation.fileName]);
    });

    test('markCorrupt deletes the files; delete keeps a file another installed pack shares', () async {
      final store = rig.store();
      await store.download(_consent(rig.pack)).done;
      await store.download(_consent(rig.pack2)).done;
      expect(await store.statusOf(rig.pack2.id), isA<SpeechModelReady>());
      // Only the second embedding was fetched for pack 2 (the shared segmentation was installed).
      expect(rig.server.cdnRequests.where((r) => r.file == rig.pack.segmentation.fileName), hasLength(1));

      await store.delete(rig.pack.id);
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelMissing>());
      expect(await store.statusOf(rig.pack2.id), isA<SpeechModelReady>());
      expect(rig.leftovers()..sort(), [rig.pack2.embedding.fileName, rig.pack.segmentation.fileName]..sort());

      await store.markCorrupt(rig.pack2.id);
      expect(await store.statusOf(rig.pack2.id), isA<SpeechModelCorrupt>());
      expect(rig.leftovers(), isEmpty);
    });

    test('delete is refused while a diarization job uses the models', () async {
      final store = rig.store();
      await store.download(_consent(rig.pack)).done;
      rig.inUse = true;
      expect(() => store.delete(rig.pack.id), throwsStateError);
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelReady>());
    });

    test('installFromFile verifies size, hash and the ONNX header', () async {
      final store = rig.store();
      final src = File(p.join(rig.dir.path, 'seg.onnx'))..writeAsBytesSync(rig.data['test-seg']!);
      await store.installFromFile(rig.pack.segmentation, src.path);
      final wrong = File(p.join(rig.dir.path, 'emb.onnx'))..writeAsBytesSync(Uint8List(rig.pack.embedding.bytes));
      await expectFailure(store.installFromFile(rig.pack.embedding, wrong.path), ModelDownloadFailureKind.checksumMismatch);
      expect(await store.statusOf(rig.pack.id), isA<SpeechModelMissing>());
      expect(rig.leftovers(), [rig.pack.segmentation.fileName]);
    });
  });

  group('the owner\'s staged files over a loopback huggingface.co', () {
    final present = File('$_staged/nemo_en_titanet_small.onnx').existsSync();

    setUp(() async {
      rig = present ? await _Rig.create(staged: true) : await _Rig.create();
    });

    test('the recommended pack downloads, hash-verified, with only the two file names requested', () async {
      if (!present) {
        markTestSkipped('staged models not present ($_staged)');
        return;
      }
      final spy = _Spy();
      late SpeakerModelFiles files;
      await HttpOverrides.runZoned(() async {
        final store = rig.store(packs: [SpeakerModelCatalog.recommended]);
        expect(spy.clients, 0);
        await store.download(_consent(SpeakerModelCatalog.recommended)).done;
        files = (await store.filesFor(SpeakerModelCatalog.recommended.id))!;
      }, createHttpClient: spy.createHttpClient);
      expect(spy.clients, greaterThan(0));
      expect(await sha256OfFile(files.segmentationPath), SpeakerModelCatalog.segmentation.sha256);
      expect(await sha256OfFile(files.embeddingPath), SpeakerModelCatalog.titanetSmall.sha256);
      expect(rig.server.requests.map((r) => r.file).toSet(),
          {SpeakerModelCatalog.segmentation.fileName, SpeakerModelCatalog.titanetSmall.fileName});
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
