// Robustness modes of the Mac codec harness (docs/v1.2/player/NATIVE_ENGINE.md, "Robustness").
// The drivers (corpus.py, fuzz.py) run these in a child process so a trap, a hang or runaway
// memory is recorded instead of ending the run:
//
//   probe <file> [--dump dir] [--seconds s] [--mb m] [--frames n]
//       Opens the file with its reader, reads every packet and decodes every track a Dovo decoder
//       handles. Prints one line per fact (container, tracks, packet counts, decoded counts);
//       with --dump writes the decoded pictures (planar YUV) and PCM (Float32) for comparison.
//   fuzz reader|decoder <seed file> <first> <count> <rng seed> [--seconds s] [--mb m] [--decode k]
//       Runs mutations <first>..<first+count-1> of the seed in this process, printing each
//       iteration's number before it runs, so the driver knows which one ended the process.
//   mutate reader|decoder <seed file> <iteration> <rng seed> <out>
//       Writes the input iteration <iteration> ran: a mutated file (reader) or a packet bundle
//       (decoder).
//   replay reader|decoder <file> [--seconds s] [--mb m] [--decode k]
//       Runs one saved input the way `fuzz` did.
//
// Exit codes: 0 done, 97 over the memory limit, 98 over the time limit; anything else is a crash.

import CoreMedia
import CoreVideo
import Foundation

// MARK: - Limits

/// Ends the process when it passes its memory limit or an armed deadline.
enum Watchdog {
  static let memoryExit: Int32 = 97
  static let hangExit: Int32 = 98

  private static var lock = os_unfair_lock()
  private static var deadline = UInt64.max
  private static var label = ""
  private static var limit: UInt64 = 0
  private(set) static var peak: UInt64 = 0

  static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
  }

  static func start(memoryMb: Int) {
    limit = UInt64(memoryMb) << 20
    let thread = Thread {
      while true {
        usleep(5000)
        let used = footprint()
        os_unfair_lock_lock(&lock)
        peak = max(peak, used)
        let overTime = DispatchTime.now().uptimeNanoseconds > deadline
        let what = label
        os_unfair_lock_unlock(&lock)
        if limit > 0, used > limit { end("MEMORY \(used >> 20)MB \(what)", memoryExit) }
        if overTime { end("HANG \(what)", hangExit) }
      }
    }
    thread.qualityOfService = .userInteractive
    thread.start()
  }

  static func arm(seconds: Double, _ what: String) {
    os_unfair_lock_lock(&lock)
    deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
    label = what
    os_unfair_lock_unlock(&lock)
  }

  static func note(_ what: String) {
    os_unfair_lock_lock(&lock)
    label = what
    os_unfair_lock_unlock(&lock)
  }

  private static func end(_ message: String, _ code: Int32) -> Never {
    let line = message + "\n"
    _ = line.withCString { write(1, $0, strlen($0)) }
    _exit(code)
  }
}

/// Unbuffered output: a line is on the pipe before the next step can end the process.
func emit(_ line: String) {
  let text = line + "\n"
  _ = text.withCString { write(1, $0, strlen($0)) }
}

struct RobustOptions {
  var seconds = 60.0
  var memoryMb = 1024
  var dump: String?
  var dumpFrames = 120
  var decodePackets = 24
  var positional: [String] = []

  init(_ args: [String]) {
    var i = 0
    while i < args.count {
      let a = args[i]
      let next = i + 1 < args.count ? args[i + 1] : ""
      switch a {
      case "--seconds": seconds = Double(next) ?? seconds; i += 1
      case "--mb": memoryMb = Int(next) ?? memoryMb; i += 1
      case "--dump": dump = next; i += 1
      case "--frames": dumpFrames = Int(next) ?? dumpFrames; i += 1
      case "--decode": decodePackets = Int(next) ?? decodePackets; i += 1
      default: positional.append(a)
      }
      i += 1
    }
  }
}

// MARK: - Sources and decoders

/// A file held in memory, read with the file source's rules.
/// The decoders of one file's tracks, as the player would make them, except that formats the
/// system decodes on this Mac still go through Dovo's own decoder (that is the code under test).
enum RobustDecoders {
  static func video(_ t: MediaTrack) -> NativeVideoDecoder? {
    switch t.codecId {
    case "V_MPEG4/ISO/ASP", "V_MPEG4/ISO/SP", "V_MPEG4/ISO/AP":
      return Mpeg4VideoDecoder(syntax: .mpeg4, config: t.codecPrivate, defaultDurationNs: t.defaultDurationNs)
    default:
      return NativeVideoDecoders.handles(t) ? NativeVideoDecoders.make(for: t) : nil
    }
  }

  /// The decoder and whether it is Dovo's own code (false: an AudioToolbox converter).
  static func audio(_ t: MediaTrack) -> (decoder: NativePcmDecoder, own: Bool)? {
    switch t.codecId {
    case "A_MPEG/L1", "A_MPEG/L2":
      guard t.sampleRate > 0 else { return nil }
      return CoreAudioDecoder(codecId: t.codecId, codecPrivate: nil, sampleRate: t.sampleRate,
                              channels: t.channels > 0 ? t.channels : 2, bitDepth: nil, codecDelayNs: 0).map { ($0, true) }
    default:
      guard let format = NativeFormats.audio(t), let decoder = format.makeDecoder() else { return nil }
      let core = (decoder as? NativeAudioConcealer)?.inner ?? decoder
      return (decoder, !(core is NativeAudioDecoder))
    }
  }

  static func pcm(_ sample: CMSampleBuffer) -> [Float] {
    guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
    let length = CMBlockBufferGetDataLength(block)
    var floats = [Float](repeating: 0, count: length / 4)
    guard length >= 4 else { return [] }
    _ = floats.withUnsafeMutableBytes {
      CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: (length / 4) * 4, destination: $0.baseAddress!)
    }
    return floats
  }
}

/// Subtitle packets through the picture decoders (text subtitles are read, not decoded).
final class RobustSubtitles {
  private let kind: NativeFormats.SubtitleKind
  private let pgs = NativePgsDecoder()
  private let dvb: NativeDvbSubtitleDecoder
  private let vobsub: NativeVobSubDecoder
  private(set) var sets = 0
  private(set) var pictures = 0

  init?(_ t: MediaTrack) {
    guard let kind = NativeFormats.subtitleKind(t), kind == .pgs || kind == .dvb || kind == .vobsub else { return nil }
    self.kind = kind
    dvb = NativeDvbSubtitleDecoder(codecPrivate: t.codecPrivate)
    vobsub = NativeVobSubDecoder(config: t.codecPrivate ?? Data())
  }

  func decode(_ p: MediaPacket) {
    switch kind {
    case .pgs:
      if let set = pgs.decode(p.data) { count(set) }
    case .dvb:
      if let set = dvb.decode(p.data) { count(set) }
    default:
      for (_, set) in vobsub.decode(p.data, ptsNs: p.ptsNs) { count(set) }
    }
  }

  private func count(_ set: PgsDisplaySet) {
    sets += 1
    pictures += set.pictures.count
  }
}

/// A 64-bit FNV-1a hash of decoded output: enough to tell two runs apart.
struct RobustHash {
  private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325
  mutating func add(_ bytes: UnsafeRawBufferPointer) {
    var h = value
    for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
    value = h
  }
  var text: String { String(format: "%016llx", value) }
}

/// Planar samples of a decoded picture, cropped to its size: 8-bit, or 16-bit little-endian with
/// the value in the low bits.
enum RobustPictures {
  struct Layout {
    let width: Int
    let height: Int
    let chromaWidth: Int
    let chromaHeight: Int
    let bits: Int
    var name: String {
      let sub = chromaWidth == width ? "444" : (chromaHeight == height ? "422" : "420")
      return "yuv\(sub)p" + (bits > 8 ? "\(bits)le" : "")
    }
  }

  static func planar(_ pixels: CVPixelBuffer) -> (layout: Layout, bytes: Data)? {
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    guard CVPixelBufferGetPlaneCount(pixels) == 2,
          let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
          let chroma = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return nil }
    let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
    let cw = CVPixelBufferGetWidthOfPlane(pixels, 1), ch = CVPixelBufferGetHeightOfPlane(pixels, 1)
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
    guard w > 0, h > 0, cw > 0, ch > 0 else { return nil }
    // Bi-planar formats: 8-bit, or 16-bit words holding 10 bits in the high end.
    let wide = lumaStride >= 2 * w && chromaStride >= 4 * cw
    let type = CVPixelBufferGetPixelFormatType(pixels)
    let tenBit = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                  kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                  kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange].contains(type)
    let sixteen = wide && !tenBit && ![kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                     kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
                                     kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange].contains(type)
    let bits = tenBit ? 10 : (sixteen ? 16 : 8)
    let layout = Layout(width: w, height: h, chromaWidth: cw, chromaHeight: ch, bits: bits)
    var out = Data(capacity: (w * h + 2 * cw * ch) * (bits > 8 ? 2 : 1))
    if bits == 8 {
      for y in 0..<h { out.append(luma.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt8.self), count: w) }
      for plane in 0..<2 {
        var row = [UInt8](repeating: 0, count: cw)
        for y in 0..<ch {
          let line = chroma.advanced(by: y * chromaStride).assumingMemoryBound(to: UInt8.self)
          for x in 0..<cw { row[x] = line[2 * x + plane] }
          out.append(contentsOf: row)
        }
      }
    } else {
      let shift = UInt16(16 - bits)
      var row = [UInt16](repeating: 0, count: w)
      for y in 0..<h {
        let line = luma.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt16.self)
        for x in 0..<w { row[x] = line[x] >> shift }
        row.withUnsafeBytes { out.append(contentsOf: $0) }
      }
      var chromaRow = [UInt16](repeating: 0, count: cw)
      for plane in 0..<2 {
        for y in 0..<ch {
          let line = chroma.advanced(by: y * chromaStride).assumingMemoryBound(to: UInt16.self)
          for x in 0..<cw { chromaRow[x] = line[2 * x + plane] >> shift }
          chromaRow.withUnsafeBytes { out.append(contentsOf: $0) }
        }
      }
    }
    return (layout, out)
  }
}

// MARK: - probe

/// One file through its reader and decoders.
func robustProbe(_ options: RobustOptions) {
  guard let path = options.positional.first else { fail("usage: probe <file> [--dump dir]") }
  Watchdog.start(memoryMb: options.memoryMb)
  Watchdog.arm(seconds: options.seconds, "open")
  let url = URL(fileURLWithPath: path)
  guard let reader = MediaReaders.open(url) else {
    emit("noreader")
    exit(0)
  }
  emit("container=\(reader.container.rawValue) duration_ms=\(reader.durationNs / 1_000_000) native=\(NativeProbe.plan(reader) != nil)")

  final class VideoState {
    let decoder: NativeVideoDecoder
    var frames = 0, failed = 0, dumped = 0
    var hash = RobustHash()
    var file: FileHandle?
    var layouts: [String] = []
    var lastPts = Int64.min, backwards = 0
    /// Times of decode-only packets: their pictures aren't shown (as in the player).
    var hidden: Set<Int64> = []
    init(_ d: NativeVideoDecoder) { decoder = d }
  }
  final class AudioState {
    var decoder: NativePcmDecoder
    let own: Bool
    var samples = 0, failed = 0, packets = 0
    var hash = RobustHash()
    var file: FileHandle?
    /// The codec delay the player takes off every time (Opus pre-skip, AAC priming).
    var delayNs: Int64 = 0
    init(_ d: NativePcmDecoder, own: Bool) { decoder = d; self.own = own }
  }
  var videos: [Int: VideoState] = [:]
  var audios: [Int: AudioState] = [:]
  var subtitles: [Int: RobustSubtitles] = [:]
  if let dump = options.dump { try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true) }
  func dumpFile(_ name: String) -> FileHandle? {
    guard let dump = options.dump else { return nil }
    let file = dump + "/" + name
    FileManager.default.createFile(atPath: file, contents: nil)
    return FileHandle(forWritingAtPath: file)
  }

  for t in reader.tracks {
    var how = "none"
    switch t.kind {
    case .video:
      if let d = RobustDecoders.video(t) {
        videos[t.number] = VideoState(d)
        videos[t.number]?.file = dumpFile("v\(t.number).yuv")
        how = "own"
      } else if NativeFormats.video(t) != nil {
        how = "system"
      }
    case .audio:
      if let made = RobustDecoders.audio(t) {
        let state = AudioState(made.decoder, own: made.own)
        state.delayNs = NativeFormats.audio(t)?.delayNs ?? 0
        state.file = dumpFile("a\(t.number).f32")
        audios[t.number] = state
        how = made.own ? "own" : "system"
      } else if NativeFormats.audio(t) != nil {
        how = "system"
      }
    case .subtitle:
      if let s = RobustSubtitles(t) {
        subtitles[t.number] = s
        how = "own"
      } else if NativeFormats.subtitleKind(t) != nil {
        how = "text"
      }
    case .other: break
    }
    emit("track \(t.number) kind=\(t.kind) codec=\(t.codecId.replacingOccurrences(of: " ", with: "_")) fourcc=\(VfwBitmapHeader.of(t)?.fourCC ?? "-") "
      + "size=\(t.width)x\(t.height) rate=\(Int(t.sampleRate)) ch=\(t.channels) config=\(t.codecPrivate?.count ?? 0) decoder=\(how)")
  }

  func take(_ pictures: [NativePicture], _ state: VideoState) {
    for picture in pictures {
      if state.hidden.remove(picture.ptsNs) != nil { continue }
      state.frames += 1
      if picture.ptsNs < state.lastPts { state.backwards += 1 }
      state.lastPts = picture.ptsNs
      guard let planar = RobustPictures.planar(picture.pixels) else { continue }
      planar.bytes.withUnsafeBytes { state.hash.add($0) }
      if state.layouts.last != "\(planar.layout.width)x\(planar.layout.height):\(planar.layout.name)" {
        state.layouts.append("\(planar.layout.width)x\(planar.layout.height):\(planar.layout.name)")
      }
      if state.dumped < options.dumpFrames, state.layouts.count == 1, let file = state.file {
        file.write(planar.bytes)
        state.dumped += 1
      }
    }
  }

  var stats: [Int: (count: Int, keys: Int, bytes: Int, first: Int64, last: Int64, empty: Int)] = [:]
  var total = 0
  Watchdog.arm(seconds: options.seconds, "demux")
  while let p = reader.nextPacket() {
    total += 1
    var s = stats[p.track] ?? (0, 0, 0, p.ptsNs, p.ptsNs, 0)
    s.count += 1
    s.keys += p.keyframe ? 1 : 0
    s.bytes += p.data.count
    s.first = min(s.first, p.ptsNs)
    s.last = max(s.last, p.ptsNs)
    s.empty += p.data.isEmpty ? 1 : 0
    stats[p.track] = s
    if let v = videos[p.track] {
      if p.decodeOnly { v.hidden.insert(p.ptsNs) }
      let pictures = v.decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe)
      take(pictures, v)
    } else if let a = audios[p.track] {
      a.packets += 1
      // A new configuration mid-stream (the next link of a chained Ogg file, another programme):
      // a new decoder, as the player makes one.
      if let format = p.format, let made = RobustDecoders.audio(format) {
        a.decoder = made.decoder
        a.delayNs = NativeFormats.audio(format)?.delayNs ?? 0
      }
      // As the player does: the codec delay comes off the time, and what lies before the start
      // and the container's end padding is cut.
      if let decoded = a.decoder.decode(p.data, ptsNs: p.ptsNs - a.delayNs) {
        guard !p.decodeOnly, let sample = p.trimmedAudio(decoded, fromNs: 0) else { continue }
        let floats = RobustDecoders.pcm(sample)
        a.samples += floats.count / max(1, a.decoder.channels)
        floats.withUnsafeBytes { a.hash.add($0) }
        if let file = a.file { floats.withUnsafeBytes { file.write(Data($0)) } }
      } else {
        a.failed += 1
      }
    } else if let s = subtitles[p.track] {
      s.decode(p)
    }
  }
  for (number, v) in videos { take(v.decoder.flush(), v); _ = number }
  // What the audio decoders still hold at the end, as the player takes it.
  for (number, a) in audios {
    guard let decoded = a.decoder.drain(ptsNs: (stats[number]?.last ?? 0) - a.delayNs) else { continue }
    let floats = RobustDecoders.pcm(decoded)
    a.samples += floats.count / max(1, a.decoder.channels)
    floats.withUnsafeBytes { a.hash.add($0) }
    if let file = a.file { floats.withUnsafeBytes { file.write(Data($0)) } }
  }
  for (track, s) in stats.sorted(by: { $0.key < $1.key }) {
    emit("packets \(track) count=\(s.count) keys=\(s.keys) bytes=\(s.bytes) first_ms=\(s.first / 1_000_000) last_ms=\(s.last / 1_000_000) empty=\(s.empty)")
  }
  for (track, v) in videos.sorted(by: { $0.key < $1.key }) {
    emit("video \(track) frames=\(v.frames) dumped=\(v.dumped) layout=\(v.layouts.joined(separator: ",").isEmpty ? "-" : v.layouts.joined(separator: ",")) "
      + "backwards=\(v.backwards) hash=\(v.hash.text)")
  }
  for (track, a) in audios.sorted(by: { $0.key < $1.key }) {
    emit("audio \(track) samples=\(a.samples) rate=\(Int(a.decoder.sampleRate)) ch=\(a.decoder.channels) packets=\(a.packets) failed=\(a.failed) "
      + "own=\(a.own) hash=\(a.hash.text)")
  }
  for (track, s) in subtitles.sorted(by: { $0.key < $1.key }) {
    emit("subtitle \(track) sets=\(s.sets) pictures=\(s.pictures)")
  }
  // A seek to the middle and to the end must leave the reader usable.
  Watchdog.arm(seconds: min(options.seconds, 20), "seek")
  var afterSeek = 0
  for target in [reader.durationNs / 2, reader.durationNs, 0] {
    reader.seek(toNs: target, videoTrack: reader.tracks.first { $0.kind == .video }?.number)
    var n = 0
    while n < 50, reader.nextPacket() != nil { n += 1 }
    afterSeek += n
  }
  emit("done packets=\(total) after_seek=\(afterSeek) peak_mb=\(Watchdog.peak >> 20)")
  exit(0)
}

// MARK: - Mutation

/// A small deterministic generator (SplitMix64), so iteration N of a seed is the same on every run.
struct RobustRandom {
  var state: UInt64
  init(_ seed: UInt64, _ iteration: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 &+ iteration &* 0xBF58_476D_1CE4_E5B9 &+ 1 }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  /// A value in 0..<bound (0 when bound is 0).
  mutating func below(_ bound: Int) -> Int { bound <= 0 ? 0 : Int(next() % UInt64(bound)) }
  mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
}

enum RobustMutation {
  private static let interesting: [UInt8] = [0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF, 0x10, 0x40]

  /// A position, biased to the first bytes (where headers live) half of the time.
  private static func offset(_ r: inout RobustRandom, _ count: Int) -> Int {
    if r.chance(35) { return r.below(min(count, 512)) }
    if r.chance(25) { return r.below(min(count, 8192)) }
    return r.below(count)
  }

  /// One to three of: byte and bit flips, truncation, a corrupted length field, a duplicated,
  /// removed, overwritten or zeroed chunk.
  static func mutate(_ input: [UInt8], _ r: inout RobustRandom) -> [UInt8] {
    var d = input
    let rounds = 1 + r.below(3)
    for _ in 0..<rounds {
      guard !d.isEmpty else { break }
      switch r.below(11) {
      case 0, 1: // byte flips
        for _ in 0..<(1 + r.below(8)) {
          d[offset(&r, d.count)] = r.chance(50) ? UInt8(truncatingIfNeeded: r.next()) : interesting[r.below(interesting.count)]
        }
      case 2: // bit flips
        for _ in 0..<(1 + r.below(8)) { d[offset(&r, d.count)] ^= UInt8(1 << r.below(8)) }
      case 3: // truncation
        d.removeSubrange(r.below(d.count)...)
      case 4, 5: // a length field: 1, 2, 3, 4 or 8 bytes set to an extreme or nudged value
        let width = [1, 2, 3, 4, 4, 8][r.below(6)]
        let at = offset(&r, d.count)
        guard at + width <= d.count else { continue }
        var value: UInt64
        switch r.below(7) {
        case 0: value = 0
        case 1: value = UInt64.max
        case 2: value = 0x7FFF_FFFF_FFFF_FFFF >> UInt64(64 - 8 * width)
        case 3: value = 1 << UInt64(8 * width - 1)
        case 4: value = UInt64(r.below(16))
        default:
          value = 0
          for i in 0..<width { value = value << 8 | UInt64(d[at + i]) }
          value = r.chance(50) ? value &+ UInt64(1 + r.below(64)) : value &- UInt64(1 + r.below(64))
        }
        let little = r.chance(40)
        for i in 0..<width {
          let shift = UInt64(8 * (little ? i : width - 1 - i))
          d[at + i] = UInt8(truncatingIfNeeded: value >> shift)
        }
      case 6: // duplicate a chunk
        let from = r.below(d.count), length = 1 + r.below(min(d.count - from, 1 + r.below(4096)))
        let chunk = Array(d[from..<(from + length)])
        d.insert(contentsOf: chunk, at: r.chance(50) ? from + length : r.below(d.count))
      case 7: // remove a chunk
        let from = offset(&r, d.count), length = 1 + r.below(min(d.count - from, 1 + r.below(4096)))
        d.removeSubrange(from..<(from + length))
      case 8: // copy a chunk over another place
        let from = r.below(d.count), length = 1 + r.below(min(d.count - from, 1 + r.below(1024)))
        let to = r.below(d.count)
        for i in 0..<length where to + i < d.count { d[to + i] = d[from + i] }
      case 9: // zero or 0xFF a run
        let from = offset(&r, d.count), length = 1 + r.below(min(d.count - from, 1 + r.below(256)))
        let fill: UInt8 = r.chance(50) ? 0 : 0xFF
        for i in from..<(from + length) { d[i] = fill }
      default: // random run
        let from = offset(&r, d.count), length = 1 + r.below(min(d.count - from, 1 + r.below(64)))
        for i in from..<(from + length) { d[i] = UInt8(truncatingIfNeeded: r.next()) }
      }
    }
    return d
  }
}

// MARK: - Packet bundles (decoder fuzzing)

/// One track's configuration and packets: what a decoder is given, without the container.
struct RobustBundle {
  var track = MediaTrack()
  var packets: [(ptsNs: Int64, keyframe: Bool, data: [UInt8])] = []

  private static let magic = Array("DVPK1\n".utf8)

  func serialized() -> Data {
    var out = Data(Self.magic)
    func u32(_ v: Int) { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).littleEndian) { out.append(contentsOf: $0) } }
    func i64(_ v: Int64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
    func blob(_ b: [UInt8]) { u32(b.count); out.append(contentsOf: b) }
    u32(track.kind.rawValue)
    blob(Array(track.codecId.utf8))
    blob(track.codecPrivate.map { [UInt8]($0) } ?? [])
    u32(track.codecPrivate == nil ? 0 : 1)
    u32(track.width); u32(track.height)
    u32(Int(track.sampleRate)); u32(track.channels); u32(track.bitDepth ?? 0)
    i64(track.defaultDurationNs ?? 0)
    u32(packets.count)
    for p in packets {
      i64(p.ptsNs)
      u32(p.keyframe ? 1 : 0)
      blob(p.data)
    }
    return out
  }

  init() {}

  init?(_ data: Data) {
    let b = [UInt8](data)
    guard b.count > Self.magic.count, Array(b[0..<Self.magic.count]) == Self.magic else { return nil }
    var at = Self.magic.count
    var bad = false
    func u32() -> Int {
      guard at + 4 <= b.count else { bad = true; return 0 }
      defer { at += 4 }
      return Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24
    }
    func i64() -> Int64 {
      guard at + 8 <= b.count else { bad = true; return 0 }
      defer { at += 8 }
      var v: UInt64 = 0
      for i in 0..<8 { v |= UInt64(b[at + i]) << UInt64(8 * i) }
      return Int64(bitPattern: v)
    }
    func blob() -> [UInt8] {
      let n = u32()
      guard !bad, n >= 0, at + n <= b.count else { bad = true; return [] }
      defer { at += n }
      return Array(b[at..<(at + n)])
    }
    track.kind = MediaTrack.Kind(rawValue: u32()) ?? .other
    track.codecId = String(decoding: blob(), as: UTF8.self)
    let config = blob()
    track.codecPrivate = u32() == 1 ? Data(config) : nil
    track.width = u32(); track.height = u32()
    track.sampleRate = Double(u32()); track.channels = u32()
    let bits = u32()
    track.bitDepth = bits == 0 ? nil : bits
    let duration = i64()
    track.defaultDurationNs = duration == 0 ? nil : duration
    track.number = 1
    let count = u32()
    guard !bad, count <= 1_000_000 else { return nil }
    for _ in 0..<count {
      let pts = i64(), key = u32() == 1, bytes = blob()
      if bad { return nil }
      packets.append((pts, key, bytes))
    }
  }

  /// The tracks of [reader] a Dovo decoder handles, each with its first packets.
  static func seeds(_ reader: MediaReader, perTrack: Int, byteLimit: Int = 6 << 20) -> [RobustBundle] {
    var bundles: [Int: RobustBundle] = [:]
    for t in reader.tracks {
      let wanted: Bool
      switch t.kind {
      case .video: wanted = RobustDecoders.video(t) != nil
      case .audio: wanted = RobustDecoders.audio(t)?.own ?? false
      case .subtitle: wanted = RobustSubtitles(t) != nil
      case .other: wanted = false
      }
      if wanted {
        var b = RobustBundle()
        b.track = t
        bundles[t.number] = b
      }
    }
    var bytes = 0, read = 0
    while read < 200_000, bytes < byteLimit, let p = reader.nextPacket() {
      read += 1
      guard var b = bundles[p.track], b.packets.count < perTrack else { continue }
      b.packets.append((p.ptsNs, p.keyframe, [UInt8](p.data)))
      bytes += p.data.count
      bundles[p.track] = b
      if bundles.values.allSatisfy({ $0.packets.count >= perTrack }) { break }
    }
    return bundles.sorted { $0.key < $1.key }.map(\.value).filter { !$0.packets.isEmpty }
  }

  /// Iteration [r]'s damage: a few packets mutated, sometimes the configuration, sometimes packets
  /// dropped, repeated or reordered.
  func mutated(_ r: inout RobustRandom) -> RobustBundle {
    var out = self
    if r.chance(12), let config = track.codecPrivate, !config.isEmpty {
      out.track.codecPrivate = Data(RobustMutation.mutate([UInt8](config), &r))
    }
    if r.chance(4) { out.track.width = [0, 1, 16, 65535, 1 << 20][r.below(5)] }
    if r.chance(4) { out.track.height = [0, 1, 16, 65535, 1 << 20][r.below(5)] }
    if r.chance(4) { out.track.channels = [0, 1, 2, 9, 64, 255][r.below(6)] }
    if r.chance(4) { out.track.sampleRate = [0, 1, 8000, 44100, 192_000, 4_000_000_000][r.below(6)] }
    guard !out.packets.isEmpty else { return out }
    let hits = 1 + r.below(3)
    for _ in 0..<hits {
      // The first packets carry headers; damage there and anywhere.
      let i = r.chance(30) ? r.below(min(3, out.packets.count)) : r.below(out.packets.count)
      switch r.below(12) {
      case 0: out.packets.remove(at: i)
      case 1: out.packets.insert(out.packets[i], at: r.below(out.packets.count))
      case 2: out.packets.swapAt(i, r.below(out.packets.count))
      case 3: out.packets[i].data = []
      default: out.packets[i].data = RobustMutation.mutate(out.packets[i].data, &r)
      }
      if out.packets.isEmpty { break }
    }
    return out
  }

  /// Decodes the bundle the way playback would: packets in order, then a flush; a second pass
  /// after a reset (a seek) must not trap either.
  func run() -> (pictures: Int, samples: Int, sets: Int) {
    var pictures = 0, samples = 0, sets = 0
    switch track.kind {
    case .video:
      guard let decoder = RobustDecoders.video(track) else { break }
      for p in packets {
        pictures += decoder.decode(Data(p.data), ptsNs: p.ptsNs, dtsNs: nil, keyframe: p.keyframe).count
      }
      pictures += decoder.flush().count
      decoder.reset()
      for p in packets.suffix(3) {
        pictures += decoder.decode(Data(p.data), ptsNs: p.ptsNs, dtsNs: nil, keyframe: p.keyframe).count
      }
    case .audio:
      guard let decoder = RobustDecoders.audio(track)?.decoder else { break }
      for p in packets {
        if let s = decoder.decode(Data(p.data), ptsNs: p.ptsNs) { samples += CMSampleBufferGetNumSamples(s) }
      }
      decoder.reset()
      for p in packets.suffix(3) {
        if let s = decoder.decode(Data(p.data), ptsNs: p.ptsNs) { samples += CMSampleBufferGetNumSamples(s) }
      }
    case .subtitle:
      guard let decoder = RobustSubtitles(track) else { break }
      for p in packets {
        decoder.decode(MediaPacket(track: 1, ptsNs: p.ptsNs, durationNs: nil, keyframe: p.keyframe, data: Data(p.data)))
      }
      sets = decoder.sets
    case .other: break
    }
    return (pictures, samples, sets)
  }
}

// MARK: - fuzz

/// One damaged file through its reader: tracks, formats, packets (the first of each decodable
/// track decoded), then seeks.
func robustRunReader(_ bytes: [UInt8], ext: String, decodePackets: Int) -> Int {
  let source = DataByteSource(Data(bytes))
  guard let reader = MediaReaders.open(source, extension: ext) else { return 0 }
  _ = NativeProbe.plan(reader)
  var videos: [Int: NativeVideoDecoder] = [:]
  var audios: [Int: NativePcmDecoder] = [:]
  var subtitles: [Int: RobustSubtitles] = [:]
  var budget: [Int: Int] = [:]
  for t in reader.tracks {
    _ = NativeFormats.video(t)
    _ = NativeFormats.audio(t)
    _ = NativeFormats.frameDurationNs(t)
    _ = NativeFormats.displaySize(t)
    guard decodePackets > 0 else { continue }
    switch t.kind {
    case .video: videos[t.number] = RobustDecoders.video(t)
    case .audio:
      if let made = RobustDecoders.audio(t), made.own { audios[t.number] = made.decoder }
    case .subtitle: subtitles[t.number] = RobustSubtitles(t)
    case .other: break
    }
    budget[t.number] = decodePackets
  }
  var packets = 0, bytesRead = 0
  // A damaged file may describe more packets than it holds; the caps keep one iteration short.
  while packets < 20000, bytesRead < 64 << 20, let p = reader.nextPacket() {
    packets += 1
    bytesRead += p.data.count
    guard let left = budget[p.track], left > 0 else { continue }
    budget[p.track] = left - 1
    if let v = videos[p.track] {
      _ = v.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe)
    } else if let a = audios[p.track] {
      _ = a.decode(p.data, ptsNs: p.ptsNs)
    } else if let s = subtitles[p.track] {
      s.decode(p)
    }
  }
  let video = reader.tracks.first { $0.kind == .video }?.number
  for target in [reader.durationNs / 2, reader.durationNs / 3, reader.durationNs, 0, Int64.max / 4, -1] {
    reader.seek(toNs: target, videoTrack: video)
    var n = 0
    while n < 40, reader.nextPacket() != nil { n += 1 }
    packets += n
  }
  return packets
}

func robustFuzz(_ mode: String, _ options: RobustOptions) {
  let p = options.positional
  guard p.count >= 5, let first = UInt64(p[2]), let count = UInt64(p[3]), let seed = UInt64(p[4]),
        let file = FileManager.default.contents(atPath: p[1]) else {
    fail("usage: \(mode) reader|decoder <seed file> <first> <count> <rng seed> [out]")
  }
  let what = p[0]
  let ext = URL(fileURLWithPath: p[1]).pathExtension.lowercased()
  let input = [UInt8](file)
  var bundles: [RobustBundle] = []
  if what == "decoder" {
    guard let reader = MediaReaders.open(DataByteSource(file), extension: ext) else { fail("no reader for the seed") }
    bundles = RobustBundle.seeds(reader, perTrack: 40)
    guard !bundles.isEmpty else { fail("no decodable track in the seed") }
  }
  if mode == "mutate" {
    guard p.count >= 6 else { fail("mutate needs an output path") }
    var r = RobustRandom(seed, first)
    let out: Data
    if what == "decoder" {
      let pick = bundles[Int(first % UInt64(bundles.count))]
      out = pick.mutated(&r).serialized()
    } else {
      out = Data(RobustMutation.mutate(input, &r))
    }
    try? out.write(to: URL(fileURLWithPath: p[5]))
    exit(0)
  }
  Watchdog.start(memoryMb: options.memoryMb)
  emit("seeds \(what == "decoder" ? bundles.map { "\($0.track.codecId):\($0.packets.count)" }.joined(separator: ",") : "\(input.count) bytes")")
  var work = 0
  for i in first..<(first + count) {
    emit("i \(i)")
    Watchdog.arm(seconds: options.seconds, "iteration \(i)")
    var r = RobustRandom(seed, i)
    autoreleasepool {
      if what == "decoder" {
        let result = bundles[Int(i % UInt64(bundles.count))].mutated(&r).run()
        work += result.pictures + result.samples + result.sets
      } else {
        work += robustRunReader(RobustMutation.mutate(input, &r), ext: ext, decodePackets: options.decodePackets)
      }
    }
  }
  emit("done work=\(work) peak_mb=\(Watchdog.peak >> 20)")
  exit(0)
}

func robustReplay(_ options: RobustOptions) {
  let p = options.positional
  guard p.count >= 2, let file = FileManager.default.contents(atPath: p[1]) else { fail("usage: replay reader|decoder <file>") }
  Watchdog.start(memoryMb: options.memoryMb)
  Watchdog.arm(seconds: options.seconds, "replay")
  if p[0] == "decoder" {
    guard let bundle = RobustBundle(file) else { fail("not a packet bundle") }
    let result = bundle.run()
    emit("done pictures=\(result.pictures) samples=\(result.samples) sets=\(result.sets) peak_mb=\(Watchdog.peak >> 20)")
  } else {
    // A saved reader input keeps the seed's extension before ".bin" (name.avi.bin) or as its own.
    var url = URL(fileURLWithPath: p[1])
    if url.pathExtension == "bin" { url.deletePathExtension() }
    let packets = robustRunReader([UInt8](file), ext: p.count > 2 ? p[2] : url.pathExtension.lowercased(),
                                  decodePackets: options.decodePackets)
    emit("done packets=\(packets) peak_mb=\(Watchdog.peak >> 20)")
  }
  exit(0)
}

private final class DataByteSource: MediaByteSource {
  private let data: Data
  var size: Int64 { Int64(data.count) }

  init(_ data: Data) { self.data = data }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else { return nil }
    let start = data.startIndex + Int(offset)
    return data.subdata(in: start..<(start + count))
  }
}
