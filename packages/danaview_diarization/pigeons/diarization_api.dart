// OWNER: AIS-45
//
// The host surface of danaview_diarization (AIS-45; ARCH v1.2 V2-25). Inference itself is FFI
// (sherpa-onnx through the stock `sherpa_onnx` package, on a Dart isolate); this small host API
// only answers whether that runtime is present on the device and, on Android, installs it.
// Regenerate from the package root (Mac only; Windows never runs Pigeon) with
//
//   dart run pigeon --input pigeons/diarization_api.dart
//
// and commit the generated Dart, Swift and Kotlin files (test/pigeon_regeneration_test.dart fails
// when they drift). Conventions:
//
// - Every method replies asynchronously (`@asyncCallback`: completion-handler / callback style,
//   no Swift concurrency and no Kotlin coroutines, as in the other plugins), on the main thread.
// - iOS: the sherpa-onnx framework is linked into the app (owner decision 2026-11-23, option A),
//   so the runtime is `ready` when its C symbols resolve in the process, else `unsupported`;
//   `prepareRuntime` installs nothing and answers like `runtimeInfo`.
// - Android (Windows lane): the sherpa-onnx and ONNX Runtime `.so` files ship in an on-demand Play
//   Feature Delivery module (AIS-44 §10.6). `runtimeInfo` reports `notInstalled`, `installing`
//   (with byte counts), `ready` (after SplitInstallHelper.loadLibrary of onnxruntime, then
//   sherpa-onnx-c-api) or `failed`; `prepareRuntime` starts the module install and returns the
//   state at once (Dart polls `runtimeInfo`). Play delivers the module; this plugin opens no
//   connection itself (rules 18, 21).
// - Errors are `FlutterError(code: "internal", message: debug text without paths, details: nil)`.
//   A host API that is not registered answers Pigeon's `channel-error`, which the Dart wrapper
//   maps to `unsupported`.

import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/pigeon/diarization_api.g.dart',
    dartOptions: DartOptions(),
    dartPackageName: 'danaview_diarization',
    swiftOut: 'ios/Classes/Glue/DiarizationApi.g.swift',
    swiftOptions: SwiftOptions(errorClassName: 'DiarizationPigeonError'),
    kotlinOut: 'android/src/main/kotlin/com/vecvel/danaview/diarization/pigeon/DiarizationApi.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'com.vecvel.danaview.diarization.pigeon',
      errorClassName: 'DiarizationPigeonError',
    ),
  ),
)
/// Whether the sherpa-onnx runtime can be used on this device.
enum DiarizationRuntimeStateMsg {
  /// Loaded and usable.
  ready,

  /// Android: the feature module is not installed yet (`prepareRuntime` installs it).
  notInstalled,

  /// Android: the feature module is downloading or installing.
  installing,

  /// Android: the last install failed (`failureCode` says why); `prepareRuntime` retries.
  failed,

  /// This device cannot run it (missing symbols, unsupported ABI).
  unsupported,
}

/// The runtime state and the device facts the speed gate needs.
class DiarizationRuntimeInfoMsg {
  DiarizationRuntimeInfoMsg({
    required this.state,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.activeProcessorCount,
    required this.physicalMemoryBytes,
    required this.lowPowerMode,
    required this.thermalState,
    this.failureCode,
  });

  /// Runtime state.
  DiarizationRuntimeStateMsg state;

  /// Android while installing: bytes downloaded so far (0 otherwise).
  int downloadedBytes;

  /// Android while installing: bytes to download (0 when unknown or not installing).
  int totalBytes;

  /// Processors the OS currently offers the app.
  int activeProcessorCount;

  /// Physical memory in bytes.
  int physicalMemoryBytes;

  /// iOS Low Power Mode / Android battery saver.
  bool lowPowerMode;

  /// 0 nominal, 1 fair, 2 serious, 3 critical (ProcessInfo.ThermalState; Android PowerManager
  /// thermal status mapped onto the same four steps).
  int thermalState;

  /// Android `failed`: the SplitInstallErrorCode name (`NETWORK_ERROR`, `INSUFFICIENT_STORAGE`, …).
  String? failureCode;
}

/// The diarization runtime host API.
@HostApi()
abstract class DiarizationHostApi {
  /// The current runtime state and device facts.
  @asyncCallback
  DiarizationRuntimeInfoMsg runtimeInfo();

  /// Makes the runtime available: iOS answers like [runtimeInfo]; Android starts the feature
  /// module install (when not installed or failed) and returns the state at once.
  @asyncCallback
  DiarizationRuntimeInfoMsg prepareRuntime();
}
