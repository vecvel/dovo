// OWNER: AIS-45
//
// Pinned speaker-diarization models (AIS plan D-70c, §7.3; ARCH v1.2 §7.5, V2-229), next to the
// whisper specs. They download on demand, only after the v1.1 model consent, through the AI-09
// downloader (SpeakerModelStore), and live with the speech models in
// `<support>/danaview/speech/models/` (backup-excluded, ARCH v1.2 §400).
//
// Owner decisions 2026-11-23 on the AIS-44 open items (spike §8):
// * model pair: pyannote segmentation 3.0 int8 + NeMo TitaNet-small, clustering threshold 0.7,
//   2 threads; WeSpeaker ResNet34-LM stays the documented fallback (threshold 0.5, never 0.7);
// * the files come from the owner's own pinned Hugging Face repository, so the privacy policy keeps
//   naming only huggingface.co (delivered through hf.co). The repository is not created yet:
//   [repository] and [modelRevision] are placeholders, [isPublished] stays false until the owner
//   pins a revision, and SpeakerModelStore refuses to download from an unpublished catalog. The
//   bytes and SHA-256 values are those of the owner's staged copies
//   (`~/danaview-models/diarization/SHA256SUMS`), which the repository must hold unchanged.
// * TitaNet-small's licence (NVIDIA NGC terms) is [VERIFY: owner].

import 'package:meta/meta.dart';

import 'speech_model_catalog.dart';

const int _gib = 1024 * 1024 * 1024;
const int _mib = 1024 * 1024;

/// One downloadable speaker-model pack: a segmentation model and an embedding model, downloaded
/// together under one consent, plus the clustering settings measured for that pair.
@immutable
final class SpeakerModelSpec {
  /// Creates a pack.
  const SpeakerModelSpec({
    required this.id,
    required this.segmentation,
    required this.embedding,
    required this.clusteringThreshold,
    required this.numThreads,
    required this.minDeviceRamBytes,
    required this.peakMemoryBudgetBytes,
  });

  /// Pack id (`speakers-pyannote3-titanet-small-v1`); also the consent's `modelId`.
  final String id;

  /// pyannote segmentation 3.0 (overlap-aware, 10 s windows).
  final SpeechModelSpec segmentation;

  /// Speaker-embedding model.
  final SpeechModelSpec embedding;

  /// sherpa-onnx fast-clustering threshold used when the speaker count is unknown.
  final double clusteringThreshold;

  /// Inference threads for segmentation and embeddings (AIS-44 §7: 4 threads gave only ~20%).
  final int numThreads;

  /// Marketed device RAM that offers diarization (the minimal tier ran 10-minute blocks in ~330 MB).
  final int minDeviceRamBytes;

  /// Peak memory budget of one 10-minute block (AIS-44 §6.2, §10.4).
  final int peakMemoryBudgetBytes;

  /// Both files, segmentation first (the download order).
  List<SpeechModelSpec> get files => [segmentation, embedding];

  /// Bytes downloaded in total.
  int get totalBytes => segmentation.bytes + embedding.bytes;

  /// Download host shown in the consent view (`huggingface.co`).
  String get host => embedding.host;

  /// The file of this pack with [id], or null.
  SpeechModelSpec? fileById(String id) => switch (id) {
        _ when id == segmentation.id => segmentation,
        _ when id == embedding.id => embedding,
        _ => null,
      };

  @override
  bool operator ==(Object other) =>
      other is SpeakerModelSpec && other.id == id && other.segmentation == segmentation && other.embedding == embedding;

  @override
  int get hashCode => Object.hash(id, segmentation, embedding);

  @override
  String toString() => 'SpeakerModelSpec($id)';
}

/// The pinned speaker-model catalog.
abstract final class SpeakerModelCatalog {
  /// Bump when entries change.
  static const int revision = 1;

  /// Download host (the same as the speech models'; INT-04 / INT-106 privacy tests).
  static const String host = SpeechModelCatalog.host;

  /// CDN host the downloads redirect to.
  static const String cdnHost = SpeechModelCatalog.cdnHost;

  /// The owner's own model repository on huggingface.co. **[VERIFY: owner]** not created yet; it
  /// must hold the two files below at the repository root, stored with Git LFS (so the resolve
  /// answer carries `x-linked-size` and an `x-linked-etag` equal to the SHA-256).
  static const String repository = 'vecvel/danaview-speaker-models';

  /// The placeholder [modelRevision] holds until the owner pins a commit.
  static const String pendingRevision = 'PENDING-OWNER-PINNED-REVISION';

  /// Pinned commit of [repository]. **[VERIFY: owner]** replace with the 40-hex commit id.
  static const String modelRevision = pendingRevision;

  /// Whether [modelRevision] is a real pinned commit (the store refuses to download otherwise).
  static bool get isPublished => RegExp(r'^[0-9a-f]{40}$').hasMatch(modelRevision);

  static const String _base = 'https://huggingface.co/$repository/resolve/$modelRevision/';

  /// pyannote segmentation 3.0, int8 ONNX export for sherpa-onnx (MIT, © 2022 CNRS).
  static const SpeechModelSpec segmentation = SpeechModelSpec(
    id: 'pyannote-segmentation-3.0-int8',
    tier: SpeechModelTier.fast,
    fileName: 'speaker-segmentation-pyannote-3.0-int8.onnx',
    url: '${_base}speaker-segmentation-pyannote-3.0-int8.onnx',
    bytes: 1540506,
    sha256: 'd582f4b4c6b48205de7e0643c57df0df5615a3c176189be3fc461e9d18827b5d',
    minDeviceRamBytes: 0,
    peakMemoryBudgetBytes: 0,
    format: SpeechModelFileFormat.onnx,
  );

  /// NeMo TitaNet-small speaker embeddings, 192-d (licence **[VERIFY: owner]**: NVIDIA NGC terms).
  static const SpeechModelSpec titanetSmall = SpeechModelSpec(
    id: 'nemo-titanet-small',
    tier: SpeechModelTier.fast,
    fileName: 'speaker-embedding-nemo-titanet-small.onnx',
    url: '${_base}speaker-embedding-nemo-titanet-small.onnx',
    bytes: 40257283,
    sha256: 'ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e',
    minDeviceRamBytes: 0,
    peakMemoryBudgetBytes: 0,
    format: SpeechModelFileFormat.onnx,
  );

  /// WeSpeaker ResNet34-LM (VoxCeleb), 256-d: the documented fallback if TitaNet-small's licence
  /// fails review (weaker on similar voices, ~2.8× slower). Not offered.
  static const SpeechModelSpec wespeakerResnet34 = SpeechModelSpec(
    id: 'wespeaker-resnet34-lm',
    tier: SpeechModelTier.fast,
    fileName: 'speaker-embedding-wespeaker-resnet34-lm.onnx',
    url: '${_base}speaker-embedding-wespeaker-resnet34-lm.onnx',
    bytes: 26530550,
    sha256: 'e9848563da86f263117134dfd7ad63c92355b37de492b55e325400c9d9c39012',
    minDeviceRamBytes: 0,
    peakMemoryBudgetBytes: 0,
    format: SpeechModelFileFormat.onnx,
  );

  /// The recommended pack (AIS-44 §7, owner 2026-11-23): ≈ 41.8 MB.
  static const SpeakerModelSpec recommended = SpeakerModelSpec(
    id: 'speakers-pyannote3-titanet-small-v1',
    segmentation: segmentation,
    embedding: titanetSmall,
    clusteringThreshold: 0.7,
    numThreads: 2,
    minDeviceRamBytes: 2 * _gib,
    peakMemoryBudgetBytes: 400 * _mib,
  );

  /// The fallback pack (threshold 0.4-0.5 only: WeSpeaker falls to one speaker at 0.6 and above).
  static const SpeakerModelSpec wespeakerFallback = SpeakerModelSpec(
    id: 'speakers-pyannote3-wespeaker-resnet34-v1',
    segmentation: segmentation,
    embedding: wespeakerResnet34,
    clusteringThreshold: 0.5,
    numThreads: 2,
    minDeviceRamBytes: 2 * _gib,
    peakMemoryBudgetBytes: 300 * _mib,
  );

  /// The packs the app offers (the fallback is documented, not offered).
  static const List<SpeakerModelSpec> packs = [recommended];

  /// Most speakers a timeline may hold (D-70c).
  static const int maxSpeakers = 8;

  /// The offered pack with [id], or null.
  static SpeakerModelSpec? byId(String id) {
    for (final pack in packs) {
      if (pack.id == id) return pack;
    }
    return null;
  }
}
