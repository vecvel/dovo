import AVFoundation
import Flutter
import UIKit

/// Speaker Care's sound (`dovo/speaker_care`). Dart runs the steps of a clean or a test; this side
/// plays one generated sound at a time (a tone, a sweep, a wobble, a pulse or pink noise) through
/// the built-in speaker, the earpiece or the current route, records the microphone for the mic
/// test, measures the speaker through the mic for Auto Check, and keeps the screen awake. `play`,
/// `playRecording`, `record` and `measure` answer when they end, or with false / nil when stopped.
final class SpeakerCareBridge: NSObject, AVAudioPlayerDelegate {
  static let shared = SpeakerCareBridge()

  /// The loudest sample any sound may reach and the longest one sound may last, whatever Dart asks.
  static let maxLevel: Float = 0.9
  static let maxSeconds: Double = 65

  private var channel: FlutterMethodChannel?
  private var engine: AVAudioEngine?
  private var recorder: AVAudioRecorder?
  private var player: AVAudioPlayer?
  private var meterTimer: Timer?
  private var finish: DispatchWorkItem?
  private var tapped = false
  private var pending: FlutterResult?
  private var pendingStopped: Any?
  private var observers: [NSObjectProtocol] = []

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dovo/speaker_care", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = channel
    let center = NotificationCenter.default
    observers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            AVAudioSession.InterruptionType(rawValue: raw) == .began,
            let self, self.pending != nil else { return }
      self.stopAll()
      self.channel?.invokeMethod("interrupted", arguments: nil)
    })
    observers.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.channel?.invokeMethod("routeChanged", arguments: self?.routeInfo())
    })
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "play":
      play(args, result: result)
    case "stop":
      stopAll()
      result(nil)
    case "route":
      result(routeInfo())
    case "microphones":
      result(microphones())
    case "micPermission":
      requestMicPermission { result($0) }
    case "record":
      record(args, result: result)
    case "playRecording":
      playRecording(args, result: result)
    case "measure":
      measure(args, result: result)
    case "keepAwake":
      UIApplication.shared.isIdleTimerDisabled = (args["on"] as? Bool) ?? false
      result(nil)
    case "release":
      stopAll()
      try? FileManager.default.removeItem(at: recordingURL)
      UIApplication.shared.isIdleTimerDisabled = false
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Routes

  /// Sets up the audio session for [route]: "speaker" forces the built-in speaker (even with
  /// headphones in), "earpiece" plays through the receiver, "current" follows the phone's route.
  private func configure(route: String, recording: Bool = false) throws {
    let session = AVAudioSession.sharedInstance()
    switch route {
    case "earpiece":
      try session.setCategory(.playAndRecord, mode: .default, options: [])
      try session.setActive(true)
      try session.overrideOutputAudioPort(.none)
    case "current":
      try session.setCategory(.playback, mode: .default, options: [])
      try session.setActive(true)
    default:
      try session.setCategory(.playAndRecord, mode: recording ? .measurement : .default, options: [.defaultToSpeaker])
      try session.setActive(true)
      try session.overrideOutputAudioPort(.speaker)
    }
  }

  private func routeInfo() -> [String: Any] {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    let headphoneTypes: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio]
    return [
      "headphones": outputs.contains { headphoneTypes.contains($0.portType) },
      "earpiece": UIDevice.current.userInterfaceIdiom == .phone,
    ]
  }

  // MARK: Generated sound

  private func play(_ args: [String: Any], result: @escaping FlutterResult) {
    stopAll()
    let voice = CareVoice(args)
    do {
      try configure(route: args["route"] as? String ?? "speaker")
      let engine = try makeEngine(voice)
      try engine.start()
      self.engine = engine
    } catch {
      result(false)
      return
    }
    hold(result, stopped: false)
    schedule(after: voice.remainingSeconds + 0.05)
  }

  /// An engine, not yet started, whose only source renders [voice] in stereo at the session's rate.
  private func makeEngine(_ voice: CareVoice) throws -> AVAudioEngine {
    let engine = AVAudioEngine()
    let rate = AVAudioSession.sharedInstance().sampleRate
    guard let format = AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48000, channels: 2) else {
      throw NSError(domain: "SpeakerCare", code: 1)
    }
    voice.prepare(sampleRate: format.sampleRate)
    let source = AVAudioSourceNode(format: format) { _, _, frameCount, list -> OSStatus in
      let buffers = UnsafeMutableAudioBufferListPointer(list)
      guard buffers.count >= 2,
            let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
            let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
      voice.render(left: left, right: right, count: Int(frameCount))
      return noErr
    }
    engine.attach(source)
    engine.connect(source, to: engine.mainMixerNode, format: format)
    return engine
  }

  // MARK: Microphone

  private func microphones() -> [String] {
    let session = AVAudioSession.sharedInstance()
    guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return [] }
    let sources = mic.dataSources ?? []
    var found: [String] = []
    for (orientation, name) in [(AVAudioSession.Orientation.bottom, "bottom"), (.front, "front"), (.back, "back")]
      where sources.contains(where: { $0.orientation == orientation }) {
      found.append(name)
    }
    return found.isEmpty ? ["bottom"] : found
  }

  private func requestMicPermission(_ done: @escaping (Bool) -> Void) {
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
    }
  }

  /// Picks the built-in mic at [position] ("bottom", "front" or "back").
  private func selectMic(_ position: String) {
    let session = AVAudioSession.sharedInstance()
    guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
    try? session.setPreferredInput(mic)
    let orientation: AVAudioSession.Orientation = position == "front" ? .front : position == "back" ? .back : .bottom
    if let source = mic.dataSources?.first(where: { $0.orientation == orientation }) {
      try? mic.setPreferredDataSource(source)
    }
  }

  private var recordingURL: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("speaker-care-mic.m4a")
  }

  /// Records [durationMs] from one mic, sending `micLevel` (0–1) as it goes; answers the file path.
  private func record(_ args: [String: Any], result: @escaping FlutterResult) {
    stopAll()
    let seconds = min(Double(args["durationMs"] as? Int ?? 4000) / 1000, 10)
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: 44100,
      AVNumberOfChannelsKey: 1,
      AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
    ]
    do {
      try configure(route: "speaker", recording: true)
      selectMic(args["mic"] as? String ?? "bottom")
      try? FileManager.default.removeItem(at: recordingURL)
      let recorder = try AVAudioRecorder(url: recordingURL, settings: settings)
      recorder.isMeteringEnabled = true
      guard recorder.record(forDuration: seconds) else { throw NSError(domain: "SpeakerCare", code: 2) }
      self.recorder = recorder
    } catch {
      result(nil)
      return
    }
    hold(result, stopped: nil)
    meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
      guard let self, let recorder = self.recorder else { return }
      recorder.updateMeters()
      let level = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 60) / 60))
      self.channel?.invokeMethod("micLevel", arguments: level)
    }
    finish = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.recorder?.stop()
      self.recorder = nil
      self.complete(self.recordingURL.path)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.1, execute: finish!)
  }

  private func playRecording(_ args: [String: Any], result: @escaping FlutterResult) {
    stopAll()
    guard let path = args["path"] as? String else { result(false); return }
    do {
      try configure(route: "speaker")
      let player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
      player.delegate = self
      player.volume = 1
      guard player.play() else { throw NSError(domain: "SpeakerCare", code: 3) }
      self.player = player
    } catch {
      result(false)
      return
    }
    hold(result, stopped: false)
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    guard player === self.player else { return }
    self.player = nil
    complete(flag)
  }

  // MARK: Auto Check

  /// Plays a sweep through the speaker after a short silence while the bottom mic listens.
  /// Answers `noise` (the room's level in the silence, dB) and `bands` ([hz, dB] per band).
  private func measure(_ args: [String: Any], result: @escaping FlutterResult) {
    stopAll()
    let preRoll = 0.6
    var voiceArgs = args
    voiceArgs["kind"] = "sweep"
    voiceArgs["leadMs"] = Int(preRoll * 1000)
    let voice = CareVoice(voiceArgs)
    let bandCount = max(4, min(args["bands"] as? Int ?? 24, 64))
    let collector = MeasureCollector()
    let engine: AVAudioEngine
    do {
      try configure(route: "speaker", recording: true)
      selectMic("bottom")
      engine = try startEngineWithTap(voice, collector: collector)
    } catch {
      result(nil)
      return
    }
    self.engine = engine
    hold(result, stopped: nil)
    let session = AVAudioSession.sharedInstance()
    let latency = session.outputLatency + session.inputLatency + session.ioBufferDuration
    finish = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.stopEngine()
      self.complete(collector.summary(
        preRoll: preRoll, latency: latency, f0: voice.f0, f1: voice.f1,
        sweepSeconds: voice.seconds, bands: bandCount))
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + preRoll + voice.seconds + latency + 0.15, execute: finish!)
  }

  private func startEngineWithTap(_ voice: CareVoice, collector: MeasureCollector) throws -> AVAudioEngine {
    let engine = try makeEngine(voice)
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0 else { throw NSError(domain: "SpeakerCare", code: 4) }
    collector.sampleRate = format.sampleRate
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      collector.add(buffer)
    }
    tapped = true
    try engine.start()
    return engine
  }

  // MARK: Lifecycle

  private func hold(_ result: @escaping FlutterResult, stopped: Any?) {
    pending = result
    pendingStopped = stopped
  }

  private func schedule(after seconds: Double) {
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.stopEngine()
      self.complete(true)
    }
    finish = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  private func complete(_ value: Any?) {
    meterTimer?.invalidate()
    meterTimer = nil
    finish = nil
    let result = pending
    pending = nil
    pendingStopped = nil
    result?(value)
  }

  private func stopEngine() {
    // Only an engine with a tap has an input node; asking an output-only engine for one would
    // turn its input on.
    if tapped { engine?.inputNode.removeTap(onBus: 0) }
    tapped = false
    engine?.stop()
    engine = nil
  }

  /// Stops whatever is playing or recording; a waiting call answers as stopped.
  private func stopAll() {
    finish?.cancel()
    finish = nil
    meterTimer?.invalidate()
    meterTimer = nil
    stopEngine()
    recorder?.stop()
    recorder = nil
    player?.stop()
    player = nil
    if let result = pending {
      let value = pendingStopped
      pending = nil
      pendingStopped = nil
      result(value)
    }
  }
}

/// One generated sound. Its numbers come from Dart and are capped here: the level by
/// [SpeakerCareBridge.maxLevel], the length by [SpeakerCareBridge.maxSeconds], and tones under
/// 250 Hz are played softer so the speaker's cone isn't pushed hard.
private final class CareVoice {
  enum Kind { case tone, sweep, wobble, pulse, noise }

  let kind: Kind
  let f0: Double
  let f1: Double
  let rate: Double
  let level: Float
  let left: Bool
  let right: Bool
  let seconds: Double
  let offset: Double
  let lead: Double

  private var sampleRate = 48000.0
  private var n: Int64 = 0
  private var phase = 0.0
  private var pink: (Double, Double, Double, Double, Double, Double, Double) = (0, 0, 0, 0, 0, 0, 0)
  private var seed: UInt32 = 0x2545_F491

  init(_ args: [String: Any]) {
    switch args["kind"] as? String {
    case "sweep": kind = .sweep
    case "wobble": kind = .wobble
    case "pulse": kind = .pulse
    case "noise": kind = .noise
    default: kind = .tone
    }
    f0 = min(max((args["f0"] as? NSNumber)?.doubleValue ?? 440, 20), 20000)
    f1 = min(max((args["f1"] as? NSNumber)?.doubleValue ?? f0, 20), 20000)
    rate = min(max((args["rate"] as? NSNumber)?.doubleValue ?? 1, 0.1), 40)
    level = min(max((args["level"] as? NSNumber)?.floatValue ?? 0.5, 0), SpeakerCareBridge.maxLevel)
    let channel = args["channel"] as? String ?? "both"
    left = channel != "right"
    right = channel != "left"
    seconds = min(max(Double(args["durationMs"] as? Int ?? 1000) / 1000, 0.05), SpeakerCareBridge.maxSeconds)
    offset = min(max(Double(args["offsetMs"] as? Int ?? 0) / 1000, 0), seconds)
    lead = min(max(Double(args["leadMs"] as? Int ?? 0) / 1000, 0), 2)
  }

  /// What is left to play after [offset], plus any silent lead-in.
  var remainingSeconds: Double { lead + seconds - offset }

  func prepare(sampleRate: Double) {
    self.sampleRate = sampleRate
    restart()
  }

  func restart() {
    n = 0
    phase = 0
  }

  /// The frequency [t] seconds into the sound.
  private func frequency(at t: Double) -> Double {
    switch kind {
    case .sweep: return f0 * pow(f1 / f0, min(t / seconds, 1))
    case .wobble: return f0 + (f1 - f0) * (0.5 - 0.5 * cos(2 * .pi * rate * t))
    default: return f0
    }
  }

  /// Under 250 Hz the level eases down to 55 % at 60 Hz.
  private func lowGain(_ f: Double) -> Double {
    f >= 250 ? 1 : max(0.55, 0.55 + 0.45 * (f - 60) / 190)
  }

  private func nextNoise() -> Double {
    seed ^= seed << 13
    seed ^= seed >> 17
    seed ^= seed << 5
    let white = Double(seed) / Double(UInt32.max) * 2 - 1
    pink.0 = 0.99886 * pink.0 + white * 0.0555179
    pink.1 = 0.99332 * pink.1 + white * 0.0750759
    pink.2 = 0.96900 * pink.2 + white * 0.1538520
    pink.3 = 0.86650 * pink.3 + white * 0.3104856
    pink.4 = 0.55000 * pink.4 + white * 0.5329522
    pink.5 = -0.7616 * pink.5 - white * 0.0168980
    let value = pink.0 + pink.1 + pink.2 + pink.3 + pink.4 + pink.5 + pink.6 + white * 0.5362
    pink.6 = white * 0.115926
    return value * 0.11
  }

  func render(left out0: UnsafeMutablePointer<Float>, right out1: UnsafeMutablePointer<Float>, count: Int) {
    let fade = 0.03
    let playable = seconds - offset
    for i in 0..<count {
      let elapsed = Double(n) / sampleRate - lead
      n += 1
      guard elapsed >= 0, elapsed < playable else {
        out0[i] = 0
        out1[i] = 0
        continue
      }
      let t = elapsed + offset
      let envelope = min(1, elapsed / fade, (playable - elapsed) / fade)
      var sample: Double
      if kind == .noise {
        sample = nextNoise() * 0.8
      } else {
        let f = frequency(at: t)
        phase += 2 * .pi * f / sampleRate
        if phase > 2 * .pi { phase -= 2 * .pi }
        sample = sin(phase) * lowGain(f)
        if kind == .pulse {
          // On for the first half of each beat, with 8 ms edges so the beats don't click.
          let beat = (t * rate).truncatingRemainder(dividingBy: 1) / rate
          let half = 0.5 / rate
          let edge = 0.008
          let gate = beat < half ? min(1, beat / edge, (half - beat) / edge) : 0
          sample *= gate
        }
      }
      let value = Float(sample * envelope) * level
      out0[i] = left ? value : 0
      out1[i] = right ? value : 0
    }
  }
}

/// The mic's level over time during Auto Check, gathered on the audio thread.
private final class MeasureCollector {
  var sampleRate = 48000.0
  private let lock = NSLock()
  private var frames: Int64 = 0
  private var windows: [(time: Double, power: Double)] = []

  func add(_ buffer: AVAudioPCMBuffer) {
    guard let data = buffer.floatChannelData?[0] else { return }
    let count = Int(buffer.frameLength)
    var sum = 0.0
    for i in 0..<count { sum += Double(data[i]) * Double(data[i]) }
    lock.lock()
    let middle = Double(frames) + Double(count) / 2
    frames += Int64(count)
    windows.append((middle / sampleRate, count > 0 ? sum / Double(count) : 0))
    lock.unlock()
  }

  private static func decibels(_ power: Double) -> Double { 10 * log10(max(power, 1e-12)) }

  func summary(preRoll: Double, latency: Double, f0: Double, f1: Double, sweepSeconds: Double, bands: Int) -> [String: Any] {
    lock.lock()
    let windows = self.windows
    lock.unlock()
    let quiet = windows.filter { $0.time > 0.15 && $0.time < preRoll - 0.05 }.map(\.power)
    let noise = quiet.isEmpty ? 1e-9 : quiet.reduce(0, +) / Double(quiet.count)
    var sums = [Double](repeating: 0, count: bands)
    var counts = [Int](repeating: 0, count: bands)
    for window in windows {
      let t = window.time - preRoll - latency
      guard t >= 0, t < sweepSeconds else { continue }
      let position = t / sweepSeconds
      let band = min(bands - 1, Int(position * Double(bands)))
      sums[band] += window.power
      counts[band] += 1
    }
    var result: [[Double]] = []
    for band in 0..<bands {
      let centre = f0 * pow(f1 / f0, (Double(band) + 0.5) / Double(bands))
      let power = counts[band] > 0 ? sums[band] / Double(counts[band]) : noise
      result.append([centre, Self.decibels(power)])
    }
    return ["noise": Self.decibels(noise), "bands": result]
  }
}
