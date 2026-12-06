// The drawing engine measured on the device against CoreGraphics: the bench pages (busy, text,
// lines, paint, transparency) drawn by the core whole on one thread, in bands on one thread and on
// every core, and by CoreGraphics, interleaved over 5 rounds; then the small scenes the same way.
// The scenes come from the Mac (drawtool page, oracle.py scenes) as tool/draw/oracle.py bench
// measures them there.
// Built only with the DOVO_ENGINE_BENCH compilation condition and a core built with draw-bench
// (scripts/engine_bench/run.sh --draw); the app starts it only when launched with
// --dovo-draw-bench.

#if DOVO_ENGINE_BENCH
import CoreGraphics
import DovoCore
import Foundation

public enum DrawBench {
  /// The launch argument that starts a run.
  public static let argument = "--dovo-draw-bench"

  /// Where the scenes are copied to (media/, small scenes in media/scenes/) and the results go.
  static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("draw-bench")

  static let pages = ["busy", "text", "lines", "paint", "transparency"]
  static let rounds = 5

  /// Runs on a background thread; results.json is rewritten after each page and done.json
  /// written at the end.
  public static func start() {
    Thread.detachNewThread {
      Thread.current.qualityOfService = .userInitiated
      run()
    }
  }

  struct Measure: Encodable {
    var coldMs = 0.0
    var runsMs: [Double] = []
    var medianMs = 0.0
    var spreadPercent = 0.0
    var hash = ""
  }

  struct Page: Encodable {
    let name: String
    var whole = Measure()
    var bands = Measure()
    var threads = Measure()
    var cg = Measure()
    var bandsEqual = false
    var error: String?
  }

  struct Scene: Encodable {
    let name: String
    var oursMicros = 0.0
    var cgMicros = 0.0
  }

  struct Run: Encodable {
    var device = ""
    var system = ""
    var started = ""
    var cores = 0
    var thermalAtStart = ""
    var thermalAtEnd = ""
    var pages: [Page] = []
    var scenes: [Scene] = []
  }

  static func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

  static func finish(_ m: inout Measure) {
    m.medianMs = median(m.runsMs)
    m.spreadPercent = m.medianMs > 0 ? 100 * ((m.runsMs.max() ?? 0) - (m.runsMs.min() ?? 0)) / m.medianMs : 0
  }

  /// CoreGraphics drawing a scene: a new context each time over the same memory (DrawScene.context
  /// says why), cleared first.
  final class Reference {
    let scene: DrawScene
    let data: UnsafeMutableRawPointer

    init(_ scene: DrawScene) {
      self.scene = scene
      data = UnsafeMutableRawPointer.allocate(byteCount: scene.width * scene.height * 4, alignment: 64)
    }

    deinit { data.deallocate() }

    func draw() {
      guard let c = scene.context(data: data) else { return }
      c.clear(CGRect(x: 0, y: 0, width: scene.width, height: scene.height))
      scene.draw(into: c)
    }

    var hash: String {
      let bytes = UnsafeBufferPointer(start: data.bindMemory(to: UInt8.self, capacity: scene.width * scene.height * 4),
                                      count: scene.width * scene.height * 4)
      return String(format: "%016llx", bytes.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 })
    }
  }

  static func milliseconds(_ work: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    work()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
  }

  static func run() {
    let fm = FileManager.default
    let media = folder.appendingPathComponent("media")
    try? fm.removeItem(at: folder.appendingPathComponent("done.json"))
    var report = Run()
    var size = utsname()
    uname(&size)
    report.device = withUnsafeBytes(of: &size.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    report.system = ProcessInfo.processInfo.operatingSystemVersionString
    report.started = ISO8601DateFormatter().string(from: Date())
    report.cores = ProcessInfo.processInfo.activeProcessorCount
    report.thermalAtStart = EngineBench.thermalName(ProcessInfo.processInfo.thermalState)
    let cores = UInt32(report.cores)

    // Both engines' scenes, opened once.
    var ours: [OpaquePointer?] = []
    var cg: [Reference?] = []
    for name in pages {
      let file = media.appendingPathComponent(name + ".txt")
      var page = Page(name: name)
      ours.append(dovo_draw_bench_open(file.path))
      if let text = try? String(contentsOf: file, encoding: .utf8), let scene = try? DrawScene(text: text, directory: media) {
        cg.append(Reference(scene))
      } else {
        cg.append(nil)
      }
      if ours.last! == nil || cg.last! == nil { page.error = "can't open \(name).txt" }
      report.pages.append(page)
    }

    // The first drawing of each (cold), then the rounds, interleaved.
    func oursRun(_ handle: OpaquePointer, _ threads: UInt32, _ m: inout Measure, cold: Bool) {
      var hash: UInt64 = 0
      let ms = dovo_draw_bench_run(handle, threads, 1, &hash)
      if cold { m.coldMs = ms } else { m.runsMs.append(ms) }
      m.hash = String(format: "%016llx", hash)
    }
    for round in 0...rounds {
      for (i, _) in pages.enumerated() {
        guard let handle = ours[i], let reference = cg[i] else { continue }
        let cold = round == 0
        // Three drawings a round, their median kept, as on the Mac.
        for _ in 0..<(cold ? 1 : 3) {
          oursRun(handle, 0, &report.pages[i].whole, cold: cold)
          oursRun(handle, 1, &report.pages[i].bands, cold: cold)
          oursRun(handle, cores, &report.pages[i].threads, cold: cold)
          let ms = milliseconds { reference.draw() }
          if cold { report.pages[i].cg.coldMs = ms } else { report.pages[i].cg.runsMs.append(ms) }
        }
        if !cold {
          for keep in [\Page.whole, \Page.bands, \Page.threads, \Page.cg] {
            let runs = report.pages[i][keyPath: keep].runsMs
            report.pages[i][keyPath: keep].runsMs = Array(runs.dropLast(3)) + [median(Array(runs.suffix(3)))]
          }
        }
        report.pages[i].cg.hash = reference.hash
      }
      write(report, to: "results.json")
    }
    for i in pages.indices {
      for keep in [\Page.whole, \Page.bands, \Page.threads, \Page.cg] { finish(&report.pages[i][keyPath: keep]) }
      let p = report.pages[i]
      report.pages[i].bandsEqual = p.error == nil && p.whole.hash == p.bands.hash && p.whole.hash == p.threads.hash
    }
    for handle in ours { dovo_draw_bench_free(handle) }
    write(report, to: "results.json")

    // The small scenes: a drawing's microseconds over 400, both engines interleaved.
    let sceneFolder = media.appendingPathComponent("scenes")
    let names = ((try? fm.contentsOfDirectory(atPath: sceneFolder.path)) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
    var small: [(String, OpaquePointer, Reference)] = []
    for name in names {
      let file = sceneFolder.appendingPathComponent(name)
      guard let handle = dovo_draw_bench_open(file.path), let text = try? String(contentsOf: file, encoding: .utf8),
            let scene = try? DrawScene(text: text, directory: sceneFolder) else { continue }
      small.append((String(name.dropLast(4)), handle, Reference(scene)))
    }
    var times = [String: ([Double], [Double])]()
    for _ in 0..<rounds {
      for (name, handle, reference) in small {
        let o = dovo_draw_bench_run(handle, 0, 400, nil) * 1e3
        let c = milliseconds { for _ in 0..<400 { reference.draw() } } * 1e3 / 400
        times[name, default: ([], [])].0.append(o)
        times[name, default: ([], [])].1.append(c)
      }
    }
    for (name, handle, _) in small {
      report.scenes.append(Scene(name: name, oursMicros: median(times[name]?.0 ?? []), cgMicros: median(times[name]?.1 ?? [])))
      dovo_draw_bench_free(handle)
    }
    report.thermalAtEnd = EngineBench.thermalName(ProcessInfo.processInfo.thermalState)
    write(report, to: "results.json")
    write(report, to: "done.json")
  }

  static func write(_ report: Run, to name: String) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(report) else { return }
    try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
  }
}
#endif
