// OWNER: ENG-07 (frozen by ENG-06; amended by INT-06)
//
// The service instances one Flutter engine's glue delegates to. `make(context:)` builds the ARCH
// §4.4 service classes through `init(context:)`; service tickets replace the placeholder bodies of
// those classes and keep the initializer. RunnerTests/Glue injects fakes through the memberwise
// initializer. The D-45 render-preview services (INT-06) default to `NotSupportedRenderPreview`,
// so memberwise initializers written before INT-06 keep compiling; `make` uses IOS-19's classes.

import Foundation

/// Services behind the host APIs (ServiceProtocols.swift).
public struct EngineServices {
    public var capabilities: CapabilitiesProviding
    public var compatibility: CompatibilityChecking
    public var probe: MediaProbing
    public var caches: CacheMaintaining
    public var thumbnails: ThumbnailProviding
    public var jobs: JobScheduling
    public var proxies: ProxyStatusProviding
    public var previews: PreviewSessionManaging
    public var exports: ExportCoordinating
    public var recorder: VoiceRecording
    public var picker: MediaPicking
    public var photos: PhotosSaving
    public var files: FileHandingOff
    public var access: MediaAccessing
    public var permissions: PermissionRequesting
    public var background: BackgroundLeasing
    public var drops: DropTargeting
    public var renderPreviews: RenderPreviewStarting = NotSupportedRenderPreview()
    public var renderedRanges: RenderedRangeSetting = NotSupportedRenderPreview()
    public var power: PowerStateProviding = NotSupportedRenderPreview()

    /// The production services of [context].
    public static func make(context: EngineContext) -> EngineServices {
        EngineServices(
            capabilities: Capabilities(context: context),
            compatibility: Compatibility(context: context),
            probe: Probe(context: context),
            caches: DiskCache(context: context),
            thumbnails: ThumbnailService(context: context),
            jobs: JobRegistry(context: context),
            proxies: ProxyRegistry(context: context),
            previews: PreviewSessionManager(context: context),
            exports: ExportCoordinator(context: context),
            recorder: VoiceRecorder(context: context),
            picker: MediaPicker(context: context),
            photos: PhotosSaver(context: context),
            files: FileHandoff(context: context),
            access: MediaAccess(context: context),
            permissions: Permissions(context: context),
            background: BackgroundGuard(context: context),
            drops: DropTarget(context: context),
            renderPreviews: RenderPreviewJobService(context: context),
            renderedRanges: RenderedRangeHandler(context: context),
            power: PowerStateMonitor(context: context))
    }
}

/// The D-45 render-preview services of an `EngineServices` built without them (glue tests):
/// every call fails with `notSupportedOnDevice` (INT-06).
public final class NotSupportedRenderPreview: RenderPreviewStarting, RenderedRangeSetting, PowerStateProviding {
    public init() {}

    public func start(_ request: JobRequest, plan: Data, outputURL: URL, reply: @escaping EngineReply<String>) {
        reply(.failure(EngineError.notSupportedOnDevice("render preview")))
    }

    public func setRenderedRanges(sessionId: String, ranges: [RenderedRangeSpec], fileURLs: [URL], reply: @escaping EngineReply<Void>) {
        reply(.failure(EngineError.notSupportedOnDevice("rendered ranges")))
    }

    public func powerState(reply: @escaping EngineReply<PowerState>) {
        reply(.failure(EngineError.notSupportedOnDevice("power state")))
    }
}
