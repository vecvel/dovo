// The engine measured on the device it runs on: every file in a folder through its reader and the
// decoders the player would use for it, as fast as they go, with the time each takes, the peak
// memory and the device's heat. Built only with the DOVO_ENGINE_BENCH compilation condition
// (scripts/engine_bench/run.sh); the app starts it only when launched with --dovo-engine-bench.

#if DOVO_ENGINE_BENCH
import CoreMedia
import Darwin
import Foundation

public enum EngineBench {
  /// The launch argument that starts a run.
  public static let argument = "--dovo-engine-bench"

  /// Where the media is copied to (media/) and the results are written: Library/Caches/engine-bench
  /// (out of the library Dovo shows); the Mac harness points it elsewhere.
  public static var folder =
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("engine-bench")

  /// Longest a file may take before it is cut short (and reported so).
  static let timeLimit: TimeInterval = 180

  /// Runs over every file under `folder/media` on a background thread; results.json is rewritten
  /// after each file and done.json written at the end.
  public static func start() {
    Thread.detachNewThread {
      Thread.current.qualityOfService = .userInitiated
      run()
    }
  }

  struct FileResult: Encodable {
    let path: String
    var container = ""
    var video: String?
    var videoSize: String?
    var videoDecoder = "none"
    var audio: String?
    var audioDecoder = "none"
    var mediaSeconds = 0.0
    var wallSeconds = 0.0
    var readSeconds = 0.0
    var videoSeconds = 0.0
    var audioSeconds = 0.0
    var pictures = 0
    var audioFrames = 0
    var peakMemoryMB = 0.0
    var startMemoryMB = 0.0
    var thermal = ""
    var note: String?
  }

  struct Run: Encodable {
    var device = ""
    var system = ""
    var started = ""
    var thermalAtStart = ""
    var files: [FileResult] = []
  }

  static func run() {
    let media = folder.appendingPathComponent("media")
    let fm = FileManager.default
    try? fm.removeItem(at: folder.appendingPathComponent("done.json"))
    var paths: [String] = []
    if let walker = fm.enumerator(at: media, includingPropertiesForKeys: [.isRegularFileKey]) {
      for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
        paths.append(url.resolvingSymlinksInPath().path)
      }
    }
    // The walker may report /private/var for a folder named under /var; compare resolved paths.
    let root = media.resolvingSymlinksInPath().path
    paths.sort()
    var report = Run()
    var size = utsname()
    uname(&size)
    report.device = withUnsafeBytes(of: &size.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    report.system = ProcessInfo.processInfo.operatingSystemVersionString
    report.started = ISO8601DateFormatter().string(from: Date())
    report.thermalAtStart = thermalName(ProcessInfo.processInfo.thermalState)
    let sampler = MemorySampler()
    for path in paths {
      autoreleasepool {
        let relative = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        var result = FileResult(path: relative)
        sampler.reset()
        result.startMemoryMB = sampler.peakMB
        measure(URL(fileURLWithPath: path), into: &result)
        result.peakMemoryMB = sampler.peakMB
        result.thermal = thermalName(ProcessInfo.processInfo.thermalState)
        report.files.append(result)
        write(report, to: "results.json")
      }
    }
    sampler.stop()
    write(report, to: "done.json")
  }

  static func measure(_ url: URL, into result: inout FileResult) {
    let clock = Clock()
    guard let reader = MediaReaders.open(url) else {
      result.note = "no reader"
      return
    }
    result.container = "\(reader.container)"
    let videoTrack = reader.tracks.first { $0.kind == .video }
    let audioTrack = reader.tracks.first { $0.kind == .audio }
    var video: NativeVideoDecoder?
    if let track = videoTrack {
      result.video = track.codecId
      result.videoSize = "\(track.width)x\(track.height)"
      video = NativeVideoDecoders.make(for: track)
      // Hardware formats go to VideoToolbox on the display layer; only the reading is measured.
      result.videoDecoder = video == nil ? "hardware" : "engine"
    }
    var audio: NativePcmDecoder?
    var audioFormat: NativeFormats.Audio?
    if let track = audioTrack {
      result.audio = track.codecId
      audioFormat = NativeFormats.audio(track)
      // As the player: compressed formats the renderer takes skip the decoder.
      if let format = audioFormat {
        audio = format.passthrough == nil ? format.makeDecoder() : nil
        result.audioDecoder = audio == nil ? (format.passthrough == nil ? "none" : "system") : "engine"
      }
    }
    var first: Int64?, last: Int64 = 0
    let started = clock.now
    var reading = 0.0, decodingVideo = 0.0, decodingAudio = 0.0
    while true {
      let before = clock.now
      guard let packet = reader.nextPacket() else { break }
      reading += clock.now - before
      if packet.track == videoTrack?.number || packet.track == audioTrack?.number {
        first = min(first ?? packet.ptsNs, packet.ptsNs)
        last = max(last, packet.ptsNs + (packet.durationNs ?? 0))
      }
      if let decoder = video, packet.track == videoTrack?.number {
        let t = clock.now
        result.pictures += decoder.decode(packet.data, ptsNs: packet.ptsNs, dtsNs: packet.dtsNs, keyframe: packet.keyframe).count
        decodingVideo += clock.now - t
      } else if let decoder = audio, let format = audioFormat, packet.track == audioTrack?.number {
        let t = clock.now
        if let sample = decoder.decode(packet.data, ptsNs: packet.ptsNs - format.delayNs) {
          result.audioFrames += CMSampleBufferGetNumSamples(sample)
        }
        decodingAudio += clock.now - t
      }
      if clock.now - started > timeLimit {
        result.note = "stopped after \(Int(timeLimit)) s"
        break
      }
    }
    if let decoder = video {
      let t = clock.now
      result.pictures += decoder.flush().count
      decodingVideo += clock.now - t
    }
    if let decoder = audio {
      let t = clock.now
      if let sample = decoder.drain(ptsNs: last) { result.audioFrames += CMSampleBufferGetNumSamples(sample) }
      decodingAudio += clock.now - t
    }
    result.wallSeconds = clock.now - started
    result.readSeconds = reading
    result.videoSeconds = decodingVideo
    result.audioSeconds = decodingAudio
    let span = first.map { last - $0 } ?? 0
    result.mediaSeconds = Double(span > 0 ? span : reader.durationNs) / 1e9
  }

  static func write(_ report: Run, to name: String) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(report) else { return }
    try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
  }

  static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
  }

  /// Monotonic seconds.
  struct Clock {
    var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
  }

  /// The app's memory footprint (what iOS counts against it), sampled every 10 ms; [peakMB] is the
  /// highest since the last [reset].
  final class MemorySampler {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var timer: DispatchSourceTimer?

    init() {
      let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "engine-bench.memory"))
      timer.schedule(deadline: .now(), repeating: .milliseconds(10))
      timer.setEventHandler { [weak self] in self?.sample() }
      timer.resume()
      self.timer = timer
    }

    static func footprint() -> UInt64 {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
      }
      return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private func sample() {
      let now = Self.footprint()
      lock.lock()
      peak = max(peak, now)
      lock.unlock()
    }

    func reset() {
      let now = Self.footprint()
      lock.lock()
      peak = now
      lock.unlock()
    }

    var peakMB: Double {
      lock.lock()
      defer { lock.unlock() }
      return Double(peak) / 1_048_576
    }

    func stop() {
      timer?.cancel()
      timer = nil
    }
  }
}
#endif
