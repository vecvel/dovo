// OWNER: HYB-01
//
// The iOS glue of dovo_avplayer (docs/v1.2/player/HYBRID_PLAYER.md): registers the host API of
// the fixed Pigeon surface (pigeons/avplayer_api.dart), the flutter API the players push their
// states through, and the two platform views:
//
//   AvPlayerHostApi            → AvPlayerHostApiImpl (one Player/AvPlayerSession per id)
//   AvPlayerFlutterApi         ← every session's AvStateMsg
//   `dovo/avplayer_surface`    → Views/AvPlayerSurfaceFactory
//   `dovo/airplay_button`      → Views/AirPlayButtonFactory
//
// Every call runs on the main thread (sync calls arrive there; async ones are @MainActor) and
// replies there. Calls on an unknown id are no-ops that reply successfully. The plugin never
// touches MPNowPlayingInfoCenter (the app's Now Playing channel owns the lock-screen card) and
// logs nothing.

import AVFoundation
import AVKit
import Flutter

/// The dovo_avplayer plugin entry point.
public final class DovoAvPlayerPlugin: NSObject, FlutterPlugin {
  private let messenger: FlutterBinaryMessenger
  private let host: AvPlayerHostApiImpl

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    host = AvPlayerHostApiImpl(flutterApi: AvPlayerFlutterApi(binaryMessenger: messenger))
    super.init()
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    let plugin = DovoAvPlayerPlugin(messenger: messenger)
    AvPlayerHostApiSetup.setUp(binaryMessenger: messenger, api: plugin.host)
    let host = plugin.host
    registrar.register(AvPlayerSurfaceFactory { [weak host] id in host?.session(id) },
                       withId: AvPlayerSurfaceFactory.viewType)
    registrar.register(AirPlayButtonFactory(), withId: AirPlayButtonFactory.viewType)
    registrar.publish(plugin)
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    AvPlayerHostApiSetup.setUp(binaryMessenger: messenger, api: nil)
    host.disposeAll()
  }
}

/// The host API: the native players by id.
final class AvPlayerHostApiImpl: NSObject, AvPlayerHostApi, AvStateSink {
  private let flutterApi: AvPlayerFlutterApi
  private var sessions: [Int64: AvPlayerSession] = [:]
  private var nextId: Int64 = 1

  init(flutterApi: AvPlayerFlutterApi) {
    self.flutterApi = flutterApi
    super.init()
  }

  func session(_ id: Int64) -> AvPlayerSession? { sessions[id] }

  func disposeAll() {
    for session in sessions.values { session.dispose() }
    sessions.removeAll()
  }

  // MARK: AvStateSink

  func send(_ state: AvStateMsg) {
    let api = flutterApi
    // Nobody listening (no player screen yet, a hot restart) is not an error worth surfacing.
    Task { @MainActor in try? await api.onState(state: state) }
  }

  // MARK: AvPlayerHostApi

  @MainActor
  func canPlay(url: String, nativeFallback: Bool) async throws -> AvCanPlayResult {
    await AvCanPlayProbe.probe(url, nativeFallback: nativeFallback)
  }

  func create() throws -> Int64 {
    let id = nextId
    nextId += 1
    sessions[id] = AvPlayerSession(playerId: id, sink: self)
    return id
  }

  @MainActor
  func open(playerId: Int64, request: AvOpenRequest) async throws {
    await sessions[playerId]?.open(request)
  }

  func play(playerId: Int64) throws { sessions[playerId]?.play() }

  func pause(playerId: Int64) throws { sessions[playerId]?.pause() }

  @MainActor
  func seek(playerId: Int64, positionMs: Int64, exact: Bool) async throws {
    await sessions[playerId]?.seek(positionMs: positionMs, exact: exact)
  }

  func setRate(playerId: Int64, rate: Double) throws { sessions[playerId]?.setRate(rate) }

  func setVolume(playerId: Int64, volume: Double) throws { sessions[playerId]?.setVolume(volume) }

  func setMuted(playerId: Int64, muted: Bool) throws { sessions[playerId]?.setMuted(muted) }

  func setGravity(playerId: Int64, gravity: String) throws { sessions[playerId]?.setGravity(gravity) }

  func selectTrack(playerId: Int64, kind: String, trackId: String?) throws {
    sessions[playerId]?.selectTrack(kind: kind, trackId: trackId)
  }

  func stepFrames(playerId: Int64, count: Int64) throws { sessions[playerId]?.stepFrames(count) }

  @MainActor
  func snapshot(playerId: Int64) async throws -> FlutterStandardTypedData? {
    guard let data = await sessions[playerId]?.snapshot() else { return nil }
    return FlutterStandardTypedData(bytes: data)
  }

  func isPipSupported() throws -> Bool { AVPictureInPictureController.isPictureInPictureSupported() }

  func startPip(playerId: Int64) throws { sessions[playerId]?.startPip() }

  func stopPip(playerId: Int64) throws { sessions[playerId]?.stopPip() }

  func setAutoPip(playerId: Int64, enabled: Bool) throws { sessions[playerId]?.setAutoPip(enabled) }

  func setAllowsExternalPlayback(playerId: Int64, allowed: Bool) throws {
    sessions[playerId]?.setAllowsExternalPlayback(allowed)
  }

  func stop(playerId: Int64) throws { sessions[playerId]?.stop() }

  func dispose(playerId: Int64) throws { sessions.removeValue(forKey: playerId)?.dispose() }

  // MARK: Rewrap (MKV, WebM, TS, AVI, FLV, ASF → MP4, the native engine's writer)

  private var rewraps: [String: NativeRewrapper] = [:]

  @MainActor
  func canRewrap(path: String) async throws -> Bool {
    guard let url = AvCanPlayProbe.url(from: path), url.isFileURL else { return false }
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: NativeRewrapper.canRewrap(url)) }
    }
  }

  @MainActor
  func rewrap(request: RewrapRequest) async throws -> RewrapResult {
    guard let input = AvCanPlayProbe.url(from: request.inputPath), input.isFileURL,
          let output = AvCanPlayProbe.url(from: request.outputPath), output.isFileURL else {
      return RewrapResult(ok: false, errorCode: "unsupported", durationMs: 0, width: 0, height: 0)
    }
    let api = flutterApi
    let job = request.jobId
    let rewrapper = NativeRewrapper(input: input, output: output) { fraction in
      Task { @MainActor in try? await api.onRewrapProgress(jobId: job, fraction: fraction) }
    }
    rewraps[job] = rewrapper
    let outcome = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: rewrapper.run()) }
    }
    rewraps.removeValue(forKey: job)
    return RewrapResult(ok: outcome.ok, errorCode: outcome.error, durationMs: outcome.durationMs,
                        width: Int64(outcome.width), height: Int64(outcome.height))
  }

  func cancelRewrap(jobId: String) throws { rewraps[jobId]?.cancel() }
}
