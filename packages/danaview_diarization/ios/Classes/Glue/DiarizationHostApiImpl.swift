// OWNER: AIS-45
//
// The iOS host API: the runtime is linked into the app (owner decision 2026-11-23, option A), so
// `runtimeInfo` and `prepareRuntime` both report `ready` when the sherpa-onnx C symbols resolve in
// the process and `unsupported` otherwise, with the device facts the speed gate reads. Nothing is
// downloaded or installed here and nothing is logged (rules 18, 21, 30).

import Foundation

final class DiarizationHostApiImpl: DiarizationHostApi {
  func runtimeInfo(completion: @escaping (Result<DiarizationRuntimeInfoMsg, Error>) -> Void) {
    completion(.success(Self.currentInfo()))
  }

  func prepareRuntime(completion: @escaping (Result<DiarizationRuntimeInfoMsg, Error>) -> Void) {
    completion(.success(Self.currentInfo()))
  }

  static func currentInfo() -> DiarizationRuntimeInfoMsg {
    let facts = DiarizationDeviceFacts.current()
    return DiarizationRuntimeInfoMsg(
      state: SherpaRuntimeProbe.isLinked() ? .ready : .unsupported,
      downloadedBytes: 0,
      totalBytes: 0,
      activeProcessorCount: Int64(facts.activeProcessorCount),
      physicalMemoryBytes: Int64(clamping: facts.physicalMemoryBytes),
      lowPowerMode: facts.lowPowerMode,
      thermalState: Int64(facts.thermalState),
      failureCode: nil
    )
  }
}
