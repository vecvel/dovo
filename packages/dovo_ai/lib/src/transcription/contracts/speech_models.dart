// OWNER: AI-08
//
// The speech-model side of the Auto captions contract: device support, model offers, install and
// download state, pause reasons and resumable job records. The job contract that reads the video
// timeline lives with the editor (package:dovo_editor/captions.dart).

import 'package:meta/meta.dart';
import 'package:dovo_render/plan.dart';

import '../catalog/speech_model_catalog.dart';

/// Whether Auto captions can run on this device.
@immutable
sealed class TranscriptionSupport {
  const TranscriptionSupport();
}

/// Supported with the listed tiers available.
final class TranscriptionSupported extends TranscriptionSupport {
  /// Creates the state.
  const TranscriptionSupported(this.tiers);

  /// Tiers this device may use.
  final List<SpeechModelTier> tiers;
}

/// Not supported ("Auto captions aren't available on this device").
final class TranscriptionUnsupported extends TranscriptionSupport {
  /// Creates the state.
  const TranscriptionUnsupported(this.reason);

  /// `platform`, `abi`, `osVersion`, `insufficientMemory`, `libraryUnavailable`.
  final String reason;
}

/// One tier as offered on this device.
@immutable
final class SpeechModelOffer {
  /// Creates an offer.
  const SpeechModelOffer({required this.spec, required this.available, this.recommended = false, this.unavailableReason});

  /// The model.
  final SpeechModelSpec spec;

  /// Whether the device qualifies.
  final bool available;

  /// The recommended tier.
  final bool recommended;

  /// Why not ("Needs a device with more memory").
  final String? unavailableReason;
}

/// A verified installed model.
@immutable
final class InstalledSpeechModel {
  /// Creates the record.
  const InstalledSpeechModel({required this.spec, required this.installedAt, this.lastUsedAt});

  /// The model.
  final SpeechModelSpec spec;

  /// Install time.
  final DateTime installedAt;

  /// Last use.
  final DateTime? lastUsedAt;
}

/// Model download phases.
enum ModelDownloadPhase {
  /// Preflight and redirect check.
  preparing,

  /// Receiving bytes.
  downloading,

  /// SHA-256 and magic check.
  verifying,

  /// Atomic rename and manifest update.
  finishing,
}

/// Download progress (≤ 4 Hz).
@immutable
final class ModelDownloadProgress {
  /// Creates a sample.
  const ModelDownloadProgress({required this.phase, required this.received, required this.total, this.bytesPerSecond = 0});

  /// Phase.
  final ModelDownloadPhase phase;

  /// Bytes received.
  final int received;

  /// Bytes in total (model + VAD).
  final int total;

  /// Current rate.
  final double bytesPerSecond;
}

/// State of one model.
@immutable
sealed class SpeechModelStatus {
  const SpeechModelStatus();
}

/// Not installed (consent needed to download).
final class SpeechModelMissing extends SpeechModelStatus {
  /// Creates the state.
  const SpeechModelMissing();
}

/// Downloading.
final class SpeechModelDownloading extends SpeechModelStatus {
  /// Creates the state.
  const SpeechModelDownloading(this.progress);

  /// Latest progress.
  final ModelDownloadProgress progress;
}

/// Installed and verified.
final class SpeechModelReady extends SpeechModelStatus {
  /// Creates the state.
  const SpeechModelReady(this.model);

  /// The model.
  final InstalledSpeechModel model;
}

/// Installed but failed to load or verify ("download again").
final class SpeechModelCorrupt extends SpeechModelStatus {
  /// Creates the state.
  const SpeechModelCorrupt();
}

/// Why a job is paused.
enum PauseReason {
  /// App in the background (iOS).
  background,

  /// Thermal state critical.
  thermal,

  /// An export started (paused at a chunk boundary).
  exportRunning,

  /// Waiting for a running export to finish.
  waitingForExport,
}

/// A job that can be resumed after the app was killed (7-day expiry).
@immutable
final class ResumableTranscription {
  /// Creates the record.
  const ResumableTranscription({required this.jobId, required this.project, required this.doneFraction, required this.createdAt});

  /// Job id.
  final String jobId;

  /// Project.
  final ProjectId project;

  /// Fraction done.
  final double doneFraction;

  /// Start time.
  final DateTime createdAt;
}

/// Storage used by Auto captions (Settings › Storage "Speech model" contributor).
@immutable
final class SpeechStorageUsage {
  /// Creates the record.
  const SpeechStorageUsage({this.modelBytes = 0, this.transcriptBytes = 0, this.partialBytes = 0});

  /// Installed models + VAD.
  final int modelBytes;

  /// Cached transcripts.
  final int transcriptBytes;

  /// Partial downloads and work files.
  final int partialBytes;
}
