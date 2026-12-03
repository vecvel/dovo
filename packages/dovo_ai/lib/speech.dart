// OWNER: AI-02
//
// On-device whisper.cpp for Dovo Auto captions (ARCH §16.1). Public API only; the generated FFI
// bindings stay private to the package.

library;

export 'src/speech/device/device.dart';
export 'src/speech/runtime/runtime.dart';
export 'src/speech/support.dart';

/// The C ABI version this Dart package was generated against (`DV_ABI_VERSION`).
const int dvAbiVersion = 1;
