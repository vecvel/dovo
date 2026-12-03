// OWNER: ST-03
//
// What a running speed test has measured so far, and how it reports that as a [SpeedTestUpdate].
// Shared by the single-server run and the coordinated run.

import 'dart:async';

import '../speed_test.dart' show NetworkCancelToken, SpeedTestPhase, SpeedTestResult, SpeedTestUpdate;

/// Share of the whole test each phase takes: latency first, then download and upload.
const double _latencyWeight = 0.1;
const double _transferWeight = 0.45;

mixin SpeedRunProgress {
  StreamController<SpeedTestUpdate> get controller;
  NetworkCancelToken get token;
  Stopwatch get clock;
  int get downloaded;
  int get uploaded;

  double? latencyMs;
  double? jitterMs;
  double? downloadMbps;
  double? uploadMbps;
  String? colo;
  String? city;

  /// Sends the progress of [phase]; nothing once the run is cancelled or closed.
  void emitProgress(SpeedTestPhase phase,
      {required double phaseProgress, double current = 0, SpeedTestResult? result}) {
    if (controller.isClosed || token.isCancelled) return;
    final p = phaseProgress.clamp(0.0, 1.0);
    final progress = switch (phase) {
      SpeedTestPhase.latency => _latencyWeight * p,
      SpeedTestPhase.download => _latencyWeight + _transferWeight * p,
      SpeedTestPhase.upload => _latencyWeight + _transferWeight * (1 + p),
      SpeedTestPhase.done => 1.0,
    };
    controller.add(SpeedTestUpdate(
      phase: phase,
      progress: progress,
      phaseProgress: p,
      elapsed: clock.elapsed,
      currentMbps: current,
      latencyMs: latencyMs,
      jitterMs: jitterMs,
      downloadMbps: downloadMbps,
      uploadMbps: uploadMbps,
      bytesTransferred: downloaded + uploaded,
      colo: colo,
      city: city,
      result: result,
    ));
  }
}
