// The plugin side of dovo_render: the iOS + Android engine over the
// Pigeon bridge to the render layer of Dovo's media engine. Only the app root
// constructs [MobileRenderEngine]; everything else talks to `RenderEngine` from
// `dovo_render.dart`. The pure barrels (plan, photo, beauty, image) and the contract never import
// this one. [FfiImageEngine] is the image engine over the core's C interface.

library;

export 'src/bridge/error_mapper.dart' show guardEngineCall, mapEngineError;
export 'src/bridge/image/ffi_image_engine.dart';
export 'src/bridge/mobile_render_engine.dart';
