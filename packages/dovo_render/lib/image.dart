// Public barrel of the image engine (ENGINE_TODO §3D): the contract, what it says about picture
// files, and the chains of operations it runs, written in the core's recipe format. Pure Dart; no
// dart:io, no Flutter. The device engine is in bridge.dart (the app root makes it), the fake in
// testing.dart.

library;

export 'src/image/image_chain.dart';
export 'src/image/image_engine.dart';
