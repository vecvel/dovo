// OWNER: AIS-45
//
// The danaview_diarization plugin entry point on iOS: registers the runtime host API. Inference is
// FFI from Dart (the stock sherpa_onnx package's SherpaOnnxC framework, linked into the app).

import Flutter
import Foundation

/// Registers `DiarizationHostApi` on the engine.
public final class DanaviewDiarizationPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    DiarizationHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: DiarizationHostApiImpl())
    registrar.publish(DanaviewDiarizationPlugin())
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    DiarizationHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: nil)
  }
}
