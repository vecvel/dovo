// OWNER: AIS-45
//
// Whether the sherpa-onnx C API the Dart isolate binds to (`DynamicLibrary.process()` on iOS) is
// present in this process, and the device facts the diarization speed gate needs. Flutter-free, so
// the example host's RunnerTests drive it on the simulator.

import Foundation

/// Looks up the sherpa-onnx diarization entry points with `dlsym(RTLD_DEFAULT, …)`, the same
/// lookup Dart's `DynamicLibrary.process()` performs.
enum SherpaRuntimeProbe {
  /// The C functions the Dart engine calls for diarization and speaker embeddings.
  static let requiredSymbols = [
    "SherpaOnnxCreateOfflineSpeakerDiarization",
    "SherpaOnnxOfflineSpeakerDiarizationProcessWithCallbackNoArg",
    "SherpaOnnxOfflineSpeakerDiarizationGetSampleRate",
    "SherpaOnnxDestroyOfflineSpeakerDiarization",
    "SherpaOnnxCreateSpeakerEmbeddingExtractor",
    "SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding",
  ]

  /// Whether every symbol of [requiredSymbols] resolves.
  static func isLinked() -> Bool {
    let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    return requiredSymbols.allSatisfy { dlsym(handle, $0) != nil }
  }
}

/// Device facts for the speed gate (D-70c: tiers below 0.3x real time hide "Detect speakers").
struct DiarizationDeviceFacts {
  let activeProcessorCount: Int
  let physicalMemoryBytes: UInt64
  let lowPowerMode: Bool
  /// 0 nominal, 1 fair, 2 serious, 3 critical.
  let thermalState: Int

  static func current(_ info: ProcessInfo = .processInfo) -> DiarizationDeviceFacts {
    let thermal: Int
    switch info.thermalState {
    case .nominal: thermal = 0
    case .fair: thermal = 1
    case .serious: thermal = 2
    case .critical: thermal = 3
    @unknown default: thermal = 0
    }
    return DiarizationDeviceFacts(
      activeProcessorCount: info.activeProcessorCount,
      physicalMemoryBytes: info.physicalMemory,
      lowPowerMode: info.isLowPowerModeEnabled,
      thermalState: thermal
    )
  }
}
