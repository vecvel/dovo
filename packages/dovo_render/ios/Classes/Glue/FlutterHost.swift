// OWNER: ENG-07
//
// What the media engine's render layer borrows from Flutter, provided by the plugin (ARCH §12.6,
// §12.7):
// - preview textures: the engine's `TextureBridge` is the FlutterTexture itself (its
//   `copyPixelBuffer()` hands the composed CVPixelBuffer to Impeller, zero-copy), registered with
//   the Flutter engine's texture registry;
// - the event stream: `EngineEventsApi.engineEvents` attaches its sink to the engine's EventHub,
//   which delivers on the main thread; each event becomes its message on delivery;
// - the view drops land on: the FlutterViewController's view;
// - channel errors: an `EngineError` answers Dart as an `EnginePigeonError`; that error and a
//   `FlutterError` map back to the same `EngineError`.

import DovoMediaEngine
import Flutter
import UIKit

extension TextureBridge: @retroactive FlutterTexture {}

/// The Flutter engine's texture registry as the engine's `PreviewTextureRegistry` (main thread).
final class FlutterPreviewTextures: PreviewTextureRegistry {
    private let registry: FlutterTextureRegistry

    init(_ registry: FlutterTextureRegistry) {
        self.registry = registry
    }

    func register(_ texture: TextureBridge) -> Int64 { registry.register(texture) }
    func textureFrameAvailable(_ textureId: Int64) { registry.textureFrameAvailable(textureId) }
    func unregisterTexture(_ textureId: Int64) { registry.unregisterTexture(textureId) }
}

/// `EngineEventsApi.engineEvents`: Dart's listener is the EventHub's sink while it listens.
final class EngineEventStream: EngineEventsStreamHandler {
    private let hub: EventHub

    init(hub: EventHub) {
        self.hub = hub
        super.init()
    }

    override func onListen(withArguments arguments: Any?, sink: PigeonEventSink<EngineEventMsg>) {
        hub.listen { event in sink.success(EngineEventMsg(event)) }
    }

    override func onCancel(withArguments arguments: Any?) {
        hub.cancel()
    }
}

enum FlutterHostViews {
    /// The view of the app's FlutterViewController (the key window's root or one of its children).
    static func flutterView() -> UIView? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let ordered = windows.filter { $0.isKeyWindow } + windows.filter { !$0.isKeyWindow }
        for window in ordered {
            if let flutter = findFlutter(window.rootViewController) { return flutter.view }
        }
        return ordered.first?.rootViewController?.view
    }

    private static func findFlutter(_ controller: UIViewController?) -> FlutterViewController? {
        guard let controller = controller else { return nil }
        if let flutter = controller as? FlutterViewController { return flutter }
        for child in controller.children {
            if let flutter = findFlutter(child) { return flutter }
        }
        return nil
    }
}

extension EngineError {
    /// The error a host API reply carries (the generated `wrapError` sends code, message, details).
    var pigeonError: EnginePigeonError {
        EnginePigeonError(code: code.rawValue, message: message, details: details)
    }
}

extension EnginePigeonError: EngineErrorConvertible {
    var engineError: EngineError { EngineError.fromChannelError(code: code, message: message, details: details) }
}

extension FlutterError: @retroactive Error, @retroactive EngineErrorConvertible {
    public var engineError: EngineError { EngineError.fromChannelError(code: code, message: message, details: details) }
}
