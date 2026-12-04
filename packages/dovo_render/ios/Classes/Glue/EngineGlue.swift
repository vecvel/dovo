// OWNER: ENG-07 (frozen by ENG-06)
//
// Installs the glue of one Flutter engine (ARCH §12.6): the six host APIs generated in
// EngineApi.g.swift, the `EngineEventsApi.engineEvents` stream handler (the engine's EventHub, through
// EngineEventStream) and the engine's system signal observers. `uninstall` clears every handler (plugin detach). INT-07 adds the
// recording bridge (`recordingChanged` events and the preview mute while recording).

import DovoMediaEngine
import Flutter
import Foundation

final class EngineGlue {
    let messenger: FlutterBinaryMessenger
    let context: EngineContext
    let services: EngineServices
    let engineApi: EngineHostApiImpl
    let previewApi: PreviewHostApiImpl
    let jobsApi: JobsHostApiImpl
    let exportApi: ExportHostApiImpl
    let recorderApi: RecorderHostApiImpl
    let platformApi: PlatformHostApiImpl
    let signals: SystemSignals
    let recordingMute: RecordingMuteBridge
    let eventStream: EngineEventStream

    init(messenger: FlutterBinaryMessenger, context: EngineContext, services: EngineServices) {
        self.messenger = messenger
        self.context = context
        self.services = services
        engineApi = EngineHostApiImpl(context: context, services: services)
        previewApi = PreviewHostApiImpl(context: context, services: services)
        jobsApi = JobsHostApiImpl(context: context, services: services)
        exportApi = ExportHostApiImpl(context: context, services: services)
        recorderApi = RecorderHostApiImpl(context: context, services: services)
        platformApi = PlatformHostApiImpl(context: context, services: services)
        signals = SystemSignals(context: context, services: services)
        recordingMute = RecordingMuteBridge(context: context, services: services)
        eventStream = EngineEventStream(hub: context.events)
    }

    /// Registers every host API and the event stream on the messenger (main thread).
    func install() {
        EngineHostApiSetup.setUp(binaryMessenger: messenger, api: engineApi)
        PreviewHostApiSetup.setUp(binaryMessenger: messenger, api: previewApi)
        JobsHostApiSetup.setUp(binaryMessenger: messenger, api: jobsApi)
        ExportHostApiSetup.setUp(binaryMessenger: messenger, api: exportApi)
        RecorderHostApiSetup.setUp(binaryMessenger: messenger, api: recorderApi)
        PlatformHostApiSetup.setUp(binaryMessenger: messenger, api: platformApi)
        EngineEventsStreamHandler.register(with: messenger, streamHandler: eventStream)
        signals.start()
        recordingMute.start()
        Log.debug(.glue, "installed")
    }

    /// Removes every handler (main thread).
    func uninstall() {
        EngineHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        PreviewHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        JobsHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        ExportHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        RecorderHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        PlatformHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
        // The generated register() keeps no channel object, and FlutterEventChannel.setStreamHandler(nil)
        // only cleans up its own connection, so the handler is removed on the messenger directly.
        _ = messenger.setMessageHandlerOnChannel(EngineGlue.eventChannelName, binaryMessageHandler: nil)
        context.events.cancel()
        signals.stop()
        recordingMute.stop()
        Log.debug(.glue, "uninstalled")
    }

    /// Channel of `EngineEventsApi.engineEvents` (generated name, no instance suffix).
    static let eventChannelName = "dev.flutter.pigeon.dovo_render.EngineEventsApi.engineEvents"
}
