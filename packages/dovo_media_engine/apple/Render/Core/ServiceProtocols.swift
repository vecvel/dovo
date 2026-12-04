// OWNER: ENG-07 (frozen by ENG-06; amended by INT-06 for the D-45 render-preview services)
//
// The engine's service protocols, the render API the host glue delegates to (ARCH §4.4, §12.6). Each
// protocol is implemented by one service class of ARCH §4.4, created by `EngineServices.make` with
// `init(context:)`. Requests and replies are the engine's values (EngineValues.swift); the host
// converts its messages to and from them.
//
// Contract for every method:
// - The glue already validated the arguments (ArgumentValidation.swift) and converted paths and
//   URIs to standardized file URLs; Dart-supplied output paths lie inside the editor roots.
// - The glue calls the method on the queue named in its comment (EngineContext.swift) and never
//   waits for it. Long media work must move to the service's own queue.
// - `reply` must be called exactly once, from any thread; the glue maps the error with
//   `EngineError.from` and answers Dart on the main thread. Never put paths in error messages.
// - Methods without `reply` are fire-and-forget (synchronous Pigeon methods); they must not throw
//   and must return quickly.

import Foundation

/// A service reply: a value or an error (`EngineError` preferred).
public typealias EngineReply<T> = (Result<T, Error>) -> Void

// MARK: Engine root (EngineHostApi)

/// Core/Capabilities.swift (IOS-02). Queue: engine.
public protocol CapabilitiesProviding: AnyObject {
    func capabilities(reply: @escaping EngineReply<EngineCapabilities>)
}

/// Media/Compatibility.swift (IOS-02). Queue: engine. Must answer within 300 ms.
public protocol CompatibilityChecking: AnyObject {
    func compatibility(of url: URL, reply: @escaping EngineReply<MediaCompatibility>)
}

/// Media/Probe.swift (IOS-02). Queue: engine.
public protocol MediaProbing: AnyObject {
    func probe(_ media: ResolvedMedia, url: URL, reply: @escaping EngineReply<MediaProbe>)
}

/// Media/DiskCache.swift (IOS-03). Queue: engine.
public protocol CacheMaintaining: AnyObject {
    /// Called once per new set of roots after `initialize` (launch wipe of work/, ARCH §15).
    func engineDidInitialize(paths: Paths)
    /// Drops caches per [level] (fire-and-forget; also on memory warnings).
    func trim(_ level: CacheTrimLevel)
}

// MARK: Jobs (JobsHostApi)

/// Media/ThumbnailService.swift (IOS-03). Queue: jobs.
public protocol ThumbnailProviding: AnyObject {
    func tile(
        requestId: String, request: ThumbnailRequest, mediaURL: URL, priority: ThumbPriority,
        reply: @escaping EngineReply<ThumbnailTile>)
    /// The pending `tile` call for [requestId] fails with `cancelled`.
    func cancel(requestId: String)
}

/// Core/JobRegistry.swift (IOS-05). Queue: jobs. Progress, results and failures are events keyed
/// by the returned job id (`EventHub.emitProgress/emitJobDone/emitJobFailure`).
public protocol JobScheduling: AnyObject {
    /// [outputURL] is the validated `outputPath` (reverse, freeze, speechAudio) or nil.
    func start(_ request: JobRequest, mediaURL: URL, outputURL: URL?, reply: @escaping EngineReply<String>)
    /// The job ends with a `cancelled` failure event and deletes partial output.
    func cancel(jobId: String)
    func setPriority(jobId: String, priority: JobPriority)
}

/// Media/ProxyRegistry.swift (IOS-05). Queue: jobs.
public protocol ProxyStatusProviding: AnyObject {
    func status(fingerprint: String, reply: @escaping EngineReply<ProxyStatus>)
}

// MARK: Preview (PreviewHostApi)

/// Preview/PreviewSessionManager.swift (IOS-11). Queue: previewControl for every method. Texture
/// registration hops to the main thread inside the manager (ARCH §12.7).
public protocol PreviewSessionManaging: AnyObject {
    func open(_ config: PreviewConfig, reply: @escaping EngineReply<PreviewOpened>)
    func setPlan(sessionId: String, plan: Data, reply: @escaping EngineReply<PlanAck>)
    func applyPatch(sessionId: String, patch: Data, reply: @escaping EngineReply<PlanAck>)
    func setTransient(sessionId: String, itemId: String, params: Data)
    func clearTransient(sessionId: String, itemId: String)
    func play(sessionId: String, loop: LoopRange?, reply: @escaping EngineReply<Int64>)
    func pause(sessionId: String, reply: @escaping EngineReply<Int64>)
    func seek(sessionId: String, timeUs: Int64, exact: Bool, reply: @escaping EngineReply<SeekAck>)
    func setQuality(sessionId: String, quality: PreviewQuality, reply: @escaping EngineReply<Void>)
    func setUseProxies(sessionId: String, on: Bool, reply: @escaping EngineReply<Void>)
    func setEditingMode(sessionId: String, mode: EditingMode, reply: @escaping EngineReply<Void>)
    func showSourceFrame(
        sessionId: String, media: ResolvedMedia, mediaURL: URL, sourceTimeUs: Int64,
        reply: @escaping EngineReply<Void>)
    func sampleColor(sessionId: String, itemId: String, x: Double, y: Double, reply: @escaping EngineReply<RgbaColor?>)
    func renderLookStills(
        sessionId: String, itemId: String, looks: [LookSpec], lutURLs: [URL], heightPx: Int64,
        reply: @escaping EngineReply<[Data]>)
    func refresh(sessionId: String, reply: @escaping EngineReply<Void>)
    func debugCaptureFrame(sessionId: String, reply: @escaping EngineReply<Data>)
    /// Idempotent: unknown or disposed sessions succeed.
    func dispose(sessionId: String, reply: @escaping EngineReply<Void>)
}

// MARK: Export (ExportHostApi)

/// Export/ExportCoordinator.swift (IOS-12). Queue: export.
public protocol ExportCoordinating: AnyObject {
    func preflight(plan: Data, settings: EncodeSettings, reply: @escaping EngineReply<ExportPreflight>)
    func start(
        plan: Data, settings: EncodeSettings, outputURL: URL, title: String, whenDetached: DetachedHandoff,
        reply: @escaping EngineReply<String>)
    func resume(jobId: String, reply: @escaping EngineReply<String>)
    func cancel(jobId: String, reply: @escaping EngineReply<Void>)
    func activeJobs(reply: @escaping EngineReply<[ExportJobRecord]>)
    func consumeJobRecord(jobId: String)
}

// MARK: Recording (RecorderHostApi)

/// Recording/VoiceRecorder.swift (IOS-14). Queues: main for permission/requestPermission/
/// openSettings, recorder for start/stop/cancel.
public protocol VoiceRecording: AnyObject {
    func permission(reply: @escaping EngineReply<MicPermission>)
    func requestPermission(reply: @escaping EngineReply<MicPermission>)
    func openSettings(reply: @escaping EngineReply<Void>)
    func start(outputURL: URL, reply: @escaping EngineReply<String>)
    func stop(recordingId: String, reply: @escaping EngineReply<RecordedAsset>)
    func cancel(recordingId: String, reply: @escaping EngineReply<Void>)
}

// MARK: Platform (PlatformHostApi)

/// Platform/MediaPicker.swift (IOS-15). Queue: main.
public protocol MediaPicking: AnyObject {
    /// An empty list means cancelled.
    func pick(_ request: MediaPickRequest, reply: @escaping EngineReply<[PickedMedia]>)
}

/// Platform/PhotosSaver.swift (IOS-13). Queue: io.
public protocol PhotosSaving: AnyObject {
    func saveToPhotos(fileURL: URL, reply: @escaping EngineReply<FileHandoffResult>)
}

/// Platform/FileHandoff.swift (IOS-13). Queue: main.
public protocol FileHandingOff: AnyObject {
    func saveToFiles(fileURL: URL, suggestedName: String, reply: @escaping EngineReply<FileHandoffResult>)
    func share(fileURL: URL, reply: @escaping EngineReply<FileHandoffResult>)
}

/// Platform/MediaAccess.swift (IOS-15). Queue: io.
public protocol MediaAccessing: AnyObject {
    func createBookmark(fileURL: URL, reply: @escaping EngineReply<Data>)
    func resolveBookmark(_ bookmark: Data, reply: @escaping EngineReply<ResolvedBookmark>)
    /// Android-only grants: iOS answers without doing anything.
    func persistUriGrant(uri: String, reply: @escaping EngineReply<Void>)
    func releaseUriGrant(uri: String, reply: @escaping EngineReply<Void>)
    func remainingGrantBudget(reply: @escaping EngineReply<Int64>)
    /// Null when the file is missing; `permissionDenied` when access was lost.
    func stat(_ media: MediaRef, fileURL: URL, reply: @escaping EngineReply<MediaStat?>)
    func quickHash(_ media: MediaRef, fileURL: URL, reply: @escaping EngineReply<String>)
    /// [directoryURL] is inside the editor or speech roots (checked by the glue, D-44).
    func excludeFromBackup(directoryURL: URL, reply: @escaping EngineReply<Void>)
}

/// Platform/Permissions.swift (IOS-15). Queue: main.
public protocol PermissionRequesting: AnyObject {
    func requestNotificationPermission(reply: @escaping EngineReply<Bool>)
}

/// Platform/BackgroundGuard.swift (IOS-15). Queue: main. `leaseExpiring` events are keyed by the
/// lease id.
public protocol BackgroundLeasing: AnyObject {
    /// The lease id, or nil when no lease is available.
    func acquire(title: String, reply: @escaping EngineReply<String?>)
    func update(leaseId: String, progress: Double, reply: @escaping EngineReply<Void>)
    func release(leaseId: String, reply: @escaping EngineReply<Void>)
}

/// Platform/DropTarget.swift (IOS-16). Queue: main. Drops are `drop` events.
public protocol DropTargeting: AnyObject {
    func setEnabled(_ enabled: Bool, reply: @escaping EngineReply<Void>)
}

// MARK: Render preview (D-45; INT-06 placeholders in RenderPreview/, implemented by IOS-19)

/// RenderPreview/RenderPreviewJobService.swift (IOS-19). Queue: jobs. Starts a `renderPreview`
/// job (registered with IOS-05's JobRegistry, so `cancelJob` / `setJobPriority` and the job
/// events work as for every job) and replies with its job id. [plan] is the range plan's UTF-8
/// JSON; [outputURL] lies inside `<cache>/dovo/editor/renders/` (checked by the glue).
public protocol RenderPreviewStarting: AnyObject {
    func start(_ request: JobRequest, plan: Data, outputURL: URL, reply: @escaping EngineReply<String>)
}

/// RenderPreview/RenderedRangeHandler.swift (IOS-19). Queue: previewControl. Replaces the rendered
/// ranges of a session (validated by the glue: sorted, non-overlapping, files inside the renders
/// directory). The session drops a range when an applied patch touches it and every range on
/// `setPlan`, until the next call (ARCH §12.2).
public protocol RenderedRangeSetting: AnyObject {
    func setRenderedRanges(sessionId: String, ranges: [RenderedRangeSpec], fileURLs: [URL], reply: @escaping EngineReply<Void>)
}

/// RenderPreview/PowerStateMonitor.swift (IOS-19). Queue: main. Answers the current charging and
/// Low Power Mode state; changes are `signal(powerStateChanged)` events (`EventHub.emitSignal`).
public protocol PowerStateProviding: AnyObject {
    func powerState(reply: @escaping EngineReply<PowerState>)
}
