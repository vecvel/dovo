// OWNER: AIS-45
//
// The pinned speaker-model catalog (AIS-44 §7, owner decisions 2026-11-23): the recommended pair,
// its clustering settings, the hosts the privacy policy names (huggingface.co only), the owner's
// staged SHA-256 values, the unpublished-repository guard and the speaker consent disclosure.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_transcription/danaview_transcription.dart';

/// The owner's staged copies (never downloaded again; AIS-45 note).
final String _staged = Platform.environment['DANAVIEW_DIARIZATION_MODELS'] ?? '${Platform.environment['HOME']}/danaview-models/diarization';

void main() {
  const pack = SpeakerModelCatalog.recommended;

  test('the recommended pack is pyannote segmentation 3.0 int8 + TitaNet-small, threshold 0.7, 2 threads', () {
    expect(pack.segmentation, SpeakerModelCatalog.segmentation);
    expect(pack.embedding, SpeakerModelCatalog.titanetSmall);
    expect(pack.clusteringThreshold, 0.7);
    expect(pack.numThreads, 2);
    expect(pack.files, [SpeakerModelCatalog.segmentation, SpeakerModelCatalog.titanetSmall]);
    expect(pack.totalBytes, 1540506 + 40257283);
    // ≈ 41.8 MB: the N of the privacy-policy sentence (AIS-44 §3).
    expect((pack.totalBytes / 1e6).toStringAsFixed(1), '41.8');
    expect(SpeakerModelCatalog.packs, [pack]);
    expect(SpeakerModelCatalog.byId(pack.id), pack);
    expect(SpeakerModelCatalog.byId(SpeakerModelCatalog.wespeakerFallback.id), isNull, reason: 'the fallback is not offered');
    expect(SpeakerModelCatalog.maxSpeakers, 8);
  });

  test('the WeSpeaker fallback stays documented with a threshold below 0.6', () {
    const fallback = SpeakerModelCatalog.wespeakerFallback;
    expect(fallback.embedding, SpeakerModelCatalog.wespeakerResnet34);
    expect(fallback.clusteringThreshold, lessThan(0.6));
  });

  test('every file is an ONNX model from the pinned huggingface.co repository, with a unique name', () {
    final files = [SpeakerModelCatalog.segmentation, SpeakerModelCatalog.titanetSmall, SpeakerModelCatalog.wespeakerResnet34];
    for (final f in files) {
      final url = Uri.parse(f.url);
      expect(url.scheme, 'https', reason: f.id);
      expect(url.host, SpeechModelCatalog.host, reason: f.id);
      expect(f.host, 'huggingface.co', reason: f.id);
      expect(url.path, '/${SpeakerModelCatalog.repository}/resolve/${SpeakerModelCatalog.modelRevision}/${f.fileName}', reason: f.id);
      expect(f.format, SpeechModelFileFormat.onnx, reason: f.id);
      expect(f.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: f.id);
      expect(SpeechModelCatalog.byId(f.id), isNull, reason: 'speaker files never enter the whisper catalog');
    }
    expect(files.map((f) => f.fileName).toSet(), hasLength(files.length));
    expect(SpeakerModelCatalog.host, SpeechModelCatalog.host);
    expect(SpeakerModelCatalog.cdnHost, SpeechModelCatalog.cdnHost);
    // The whisper files keep the ggml container.
    for (final m in [...SpeechModelCatalog.models, SpeechModelCatalog.vad]) {
      expect(m.format, SpeechModelFileFormat.ggml);
    }
  });

  test('the repository is unpublished until the owner pins a 40-hex revision', () {
    expect(SpeakerModelCatalog.modelRevision, SpeakerModelCatalog.pendingRevision);
    expect(SpeakerModelCatalog.isPublished, isFalse);
  });

  test('sizes and SHA-256 values equal the owner\'s staged SHA256SUMS', () {
    final sums = File('$_staged/SHA256SUMS');
    if (!sums.existsSync()) {
      markTestSkipped('staged models not present ($_staged)');
      return;
    }
    final byName = <String, String>{};
    for (final line in sums.readAsLinesSync()) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length == 2) byName[parts[1]] = parts[0];
    }
    const staged = {
      'pyannote-segmentation-3.0-int8': 'segmentation/sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx',
      'nemo-titanet-small': 'nemo_en_titanet_small.onnx',
      'wespeaker-resnet34-lm': 'wespeaker_en_voxceleb_resnet34_LM.onnx',
    };
    for (final f in [SpeakerModelCatalog.segmentation, SpeakerModelCatalog.titanetSmall, SpeakerModelCatalog.wespeakerResnet34]) {
      final name = staged[f.id]!;
      expect(f.sha256, byName[name], reason: f.id);
      expect(File('$_staged/$name').lengthSync(), f.bytes, reason: f.id);
    }
  });

  test('the speaker consent discloses both files, both hashes, the total and the catalog hosts', () {
    final d = ConsentDisclosure.ofSpeakers(pack);
    expect(d.modelId, pack.id);
    expect(d.fileName, '${SpeakerModelCatalog.segmentation.fileName}, ${SpeakerModelCatalog.titanetSmall.fileName}');
    expect(d.sha256, '${SpeakerModelCatalog.segmentation.sha256}, ${SpeakerModelCatalog.titanetSmall.sha256}');
    expect(d.totalBytes, pack.totalBytes);
    expect(d.host, 'huggingface.co');
    expect(d.cdnHost, 'hf.co');
    expect(d.includesVad, isFalse);
    expect(d.matchesCatalog, isTrue);
    expect(d.isSpeakerPack, isTrue);
    expect(ConsentDisclosure.of(SpeechModelCatalog.balanced, includesVad: true).isSpeakerPack, isFalse);
    // A tampered total no longer matches.
    final tampered = ConsentDisclosure.forTesting(
      modelId: d.modelId,
      fileName: d.fileName,
      host: d.host,
      cdnHost: d.cdnHost,
      sha256: d.sha256,
      totalBytes: d.totalBytes - 1,
      includesVad: false,
    );
    expect(tampered.matchesCatalog, isFalse);
  });

  test('the ONNX header check accepts the model protobuf start and rejects ggml and junk', () async {
    final dir = await Directory.systemTemp.createTemp('danaview_onnx_');
    addTearDown(() => dir.delete(recursive: true));
    Future<String> write(String name, List<int> bytes) async {
      final f = File('${dir.path}/$name');
      await f.writeAsBytes(bytes);
      return f.path;
    }

    final onnx = await write('a.onnx', [0x08, 0x07, 0x12, 0x0d, 0x6f, 0x6e]);
    final ggml = await write('b.bin', [...ggmlMagicBytes, 0, 0]);
    final short = await write('c.onnx', [0x08]);
    expect(await hasOnnxHeader(onnx), isTrue);
    expect(await hasModelMagic(onnx, SpeechModelFileFormat.onnx), isTrue);
    expect(await hasModelMagic(onnx, SpeechModelFileFormat.ggml), isFalse);
    expect(await hasOnnxHeader(ggml), isFalse);
    expect(await hasModelMagic(ggml, SpeechModelFileFormat.ggml), isTrue);
    expect(await hasOnnxHeader(short), isFalse);
    expect(await hasOnnxHeader('${dir.path}/missing.onnx'), isFalse);
  });
}
