// The image engine measured on the device: decoding each format full size and scaled, a 48 MP
// photo opened, resized and saved, JPEG, PNG and HEIC encoding, HEIC reading and the subject mask,
// each with its time and peak memory.
// Built only with the DOVO_ENGINE_BENCH compilation condition (scripts/engine_bench/run.sh
// --image); the app starts it only when launched with --dovo-image-bench.

#if DOVO_ENGINE_BENCH
import DovoCore
import Foundation

public enum ImageBench {
  /// The launch argument that starts a run.
  public static let argument = "--dovo-image-bench"

  /// Where the media is copied to (media/) and the results are written.
  static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("image-bench")

  /// Runs every case on a background thread; results.json is rewritten after each case and
  /// done.json written at the end.
  public static func start() {
    Thread.detachNewThread {
      Thread.current.qualityOfService = .userInitiated
      run()
    }
  }

  struct CaseResult: Encodable {
    let name: String
    let file: String
    var runs = 0
    var firstSeconds = 0.0
    var medianSeconds = 0.0
    var peakMemoryMB = 0.0
    var startMemoryMB = 0.0
    var outputBytes = 0
    var outputSize = ""
    var error: String?
  }

  struct Run: Encodable {
    var device = ""
    var system = ""
    var started = ""
    var thermalAtStart = ""
    var thermalAtEnd = ""
    var cases: [CaseResult] = []
  }

  // MARK: - Recipes

  /// The core's recipe format, version 1 (core/image/src/recipe/mod.rs).
  struct Recipe {
    var bytes: [UInt8] = Array("DVIR".utf8) + [1, 0, 0, 0]

    mutating func record(_ tag: UInt8, _ body: [UInt8]) {
      bytes.append(tag)
      withUnsafeBytes(of: UInt32(body.count).littleEndian) { bytes += $0 }
      bytes += body
    }

    static func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    static func input() -> Recipe {
      var r = Recipe()
      r.record(0x01, [0, 0, 0, 0, 0, 0, 0])
      return r
    }

    func upright() -> Recipe { with(0x12, [0]) }
    func resize(_ w: UInt32, _ h: UInt32) -> Recipe { with(0x11, Self.le(w) + Self.le(h) + [4, 0]) }
    func subject() -> Recipe { with(0x24, [0]) }

    /// format 1 jpeg, 2 png, 7 heic; metadata without the location.
    func output(_ format: UInt8, quality: UInt8 = 90) -> Recipe {
      with(0x02, [format, quality, 1, 0, 0, 0, 1, 2, 1, 0] + Self.le(UInt16(0)) + [2] + Self.le(Int32(-1)) + [0])
    }

    private func with(_ tag: UInt8, _ body: [UInt8]) -> Recipe {
      var r = self
      r.record(tag, body)
      return r
    }
  }

  // MARK: - Running

  static func run() {
    ImagePlatform.install()
    // Nothing kept between runs: each run pays for its own decoding and subject matte.
    dovo_img_cache_limit(0)
    let out = folder.appendingPathComponent("out")
    let fm = FileManager.default
    try? fm.removeItem(at: folder.appendingPathComponent("done.json"))
    try? fm.removeItem(at: out)
    try? fm.createDirectory(at: out, withIntermediateDirectories: true)
    var report = Run()
    var size = utsname()
    uname(&size)
    report.device = withUnsafeBytes(of: &size.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    report.system = ProcessInfo.processInfo.operatingSystemVersionString
    report.started = ISO8601DateFormatter().string(from: Date())
    report.thermalAtStart = EngineBench.thermalName(ProcessInfo.processInfo.thermalState)
    let sampler = EngineBench.MemorySampler()
    let full: UInt64 = 1 << 28
    let twoMP: UInt64 = 2_000_000

    func save(_ name: String, _ file: String, runs: Int, _ recipe: Recipe, to output: String) {
      measure(name, file: file, runs: runs, sampler: sampler, into: &report) { job, source in
        let target = out.appendingPathComponent(output).path
        let code = runRecipe(job, recipe, source, to: target)
        let bytes = (try? fm.attributesOfItem(atPath: target)[.size] as? Int) ?? 0
        return (code, bytes, code == 0 ? described(target) : "")
      }
    }
    func decode(_ name: String, _ file: String, runs: Int, max: UInt64, _ recipe: Recipe = .input()) {
      measure(name, file: file, runs: runs, sampler: sampler, into: &report) { job, source in
        var px = DovoImgPixels()
        let code = withRecipe(recipe, source) { r, n, list in dovo_img_preview(job, r, n, list, 1, max, &px) }
        let result = (code, px.len, "\(px.width)x\(px.height)")
        dovo_img_pixels_free(px)
        return result
      }
    }

    decode("JPEG 48 MP, full", "jpeg48.jpg", runs: 3, max: full)
    decode("JPEG 48 MP, 2 MP preview", "jpeg48.jpg", runs: 5, max: twoMP)
    decode("JPEG 12 MP, full", "jpeg12.jpg", runs: 5, max: full)
    decode("JPEG 12 MP, 2 MP preview", "jpeg12.jpg", runs: 5, max: twoMP)
    decode("PNG 12 MP, full", "png12.png", runs: 3, max: full)
    decode("TIFF 12 MP, full", "tiff12.tif", runs: 3, max: full)
    decode("WebP lossy 24 MP, full", "lossy.webp", runs: 3, max: full)
    decode("WebP lossless 4 MP, full", "lossless.webp", runs: 3, max: full)
    decode("GIF 1.4 MP, full", "picture.gif", runs: 5, max: full)
    decode("HEIC 12 MP, full", "heic12.heic", runs: 3, max: full)
    decode("HEIC 48 MP, 2 MP preview", "heic48.heic", runs: 3, max: twoMP)
    save("48 MP open, upright, resize to 12 MP, JPEG", "jpeg48.jpg", runs: 3, Recipe.input().upright().resize(4032, 3024).output(1), to: "resized.jpg")
    save("48 MP open, JPEG again", "jpeg48.jpg", runs: 2, Recipe.input().output(1), to: "again.jpg")
    save("12 MP decode + JPEG encode", "jpeg12.jpg", runs: 3, Recipe.input().output(1), to: "jpeg12.jpg")
    save("12 MP decode + PNG encode", "jpeg12.jpg", runs: 2, Recipe.input().output(2), to: "png12.png")
    save("12 MP decode + HEIC encode", "jpeg12.jpg", runs: 3, Recipe.input().output(7, quality: 80), to: "heic12.heic")
    decode("Subject mask (1 MP preview)", "subject.png", runs: 4, max: 1_000_000, Recipe.input().subject())

    sampler.stop()
    try? fm.removeItem(at: out)
    report.thermalAtEnd = EngineBench.thermalName(ProcessInfo.processInfo.thermalState)
    write(report, to: "done.json")
    write(report, to: "results.json")
  }

  /// Runs `body` `runs` times on a fresh job with the file open: the first run's time, the
  /// median and the peak memory.
  static func measure(
    _ name: String, file: String, runs: Int, sampler: EngineBench.MemorySampler, into report: inout Run,
    _ body: (OpaquePointer?, OpaquePointer?) -> (Int32, Int, String)
  ) {
    var result = CaseResult(name: name, file: file)
    autoreleasepool {
      var error: Int32 = 0
      let source = dovo_img_open_path(folder.appendingPathComponent("media").appendingPathComponent(file).path, &error)
      guard let source else {
        result.error = "open failed: \(error)"
        return
      }
      defer { dovo_img_source_free(source) }
      sampler.reset()
      result.startMemoryMB = sampler.peakMB
      var times: [Double] = []
      let clock = EngineBench.Clock()
      for _ in 0..<runs {
        let job = dovo_img_job_new()
        let start = clock.now
        let (code, bytes, size) = body(job, source)
        times.append(clock.now - start)
        if code != 0 {
          var text = [CChar](repeating: 0, count: 256)
          _ = dovo_img_job_error(job, &text, text.count)
          result.error = "\(code): \(String(cString: text))"
        }
        result.outputBytes = bytes
        result.outputSize = size
        dovo_img_job_free(job)
        if code != 0 { break }
      }
      result.runs = times.count
      result.firstSeconds = times.first ?? 0
      result.medianSeconds = times.sorted()[times.count / 2]
      result.peakMemoryMB = sampler.peakMB
    }
    report.cases.append(result)
    write(report, to: "results.json")
  }

  /// What the engine reads back from a saved file: "<format> <width>x<height>", proving it whole.
  static func described(_ path: String) -> String {
    var error: Int32 = 0
    guard let source = dovo_img_open_path(path, &error) else { return "unreadable (\(error))" }
    defer { dovo_img_source_free(source) }
    let info = dovo_img_info(source)
    defer { dovo_buffer_free(info) }
    let data = Data(UnsafeBufferPointer(start: info.ptr, count: info.len))
    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "no description" }
    return "\(json["format"] ?? "?") \(json["width"] ?? 0)x\(json["height"] ?? 0)"
  }

  static func withRecipe(
    _ recipe: Recipe, _ source: OpaquePointer?, _ f: (UnsafePointer<UInt8>, Int, UnsafePointer<OpaquePointer?>) -> Int32
  ) -> Int32 {
    let list: [OpaquePointer?] = [source]
    return recipe.bytes.withUnsafeBufferPointer { r in
      list.withUnsafeBufferPointer { l in f(r.baseAddress!, r.count, l.baseAddress!) }
    }
  }

  static func runRecipe(_ job: OpaquePointer?, _ recipe: Recipe, _ source: OpaquePointer?, to path: String) -> Int32 {
    withRecipe(recipe, source) { r, n, list in dovo_img_run(job, r, n, list, 1, path) }
  }

  static func write(_ report: Run, to name: String) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(report) else { return }
    try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
  }
}
#endif
