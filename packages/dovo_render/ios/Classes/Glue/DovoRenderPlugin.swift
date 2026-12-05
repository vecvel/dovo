// OWNER: ENG-07 (frozen by ENG-06)
//
// iOS entry point of the dovo_render plugin (ARCH §4.4, §12.6). Registration builds the media
// engine's render context for this Flutter engine (DovoMediaEngine's EngineContext: queues, EventHub,
// Dart-supplied roots, with Flutter's texture registry, view controller and view behind the engine's
// seams, FlutterHost.swift), the engine's services (EngineServices.make) and installs the glue: the
// six Pigeon host APIs and the multiplexed `EngineEventsApi.engineEvents` stream.

import DovoMediaEngine
import Flutter
import UIKit

public final class DovoRenderPlugin: NSObject, FlutterPlugin {
    private let glue: EngineGlue

    init(glue: EngineGlue) {
        self.glue = glue
        super.init()
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        // The image engine's HEIC, subject and text functions (the Dart layer calls the core).
        ImagePlatform.install()
        let context = EngineContext(
            textures: FlutterPreviewTextures(registrar.textures()),
            presentingViewController: { [weak registrar] in
                registrar?.viewController ?? EngineContext.keyWindowRootViewController()
            },
            dropView: FlutterHostViews.flutterView)
        let glue = EngineGlue(
            messenger: registrar.messenger(), context: context, services: EngineServices.make(context: context))
        glue.install()
        let instance = DovoRenderPlugin(glue: glue)
        // Keeps the instance alive for the engine's lifetime and delivers detachFromEngine(for:).
        registrar.publish(instance)
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        glue.uninstall()
    }
}
