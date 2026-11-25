// DSD audio (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the DSF and DSDIFF (.dff) readers,
// Dovo's own DST decoder for compressed DSDIFF, and Dovo's own DSD-to-PCM decimation filter.
//
// DSF: "DSD " header (with the offset of an ID3v2 tag at the end), a "fmt " chunk (channel type,
// channels, DSD rate, bit order, sample count, the per-channel block size) and a "data" chunk of
// blocks: each channel's block of [block size] bytes in turn. A packet is one group of blocks,
// regrouped so every channel's bytes follow each other (planar, most significant bit first).
//
// DSDIFF: big-endian "FRM8" form "DSD " with PROP/SND (rate, channels and their ids, compression),
// then either "DSD " (bytes interleaved channel by channel, most significant bit first) or "DST "
// (FRTE with the frame count and rate, then one DSTF chunk per 1/75 s frame, DSTC checksums and a
// DSTI index of frame offsets). Tags come from DIIN (DITI title, DIAR artist) and an "ID3 " chunk.
//
// DST (Direct Stream Transfer, the lossless coding of SACD): each frame either holds plain DSD
// bytes, or per-channel prediction filters (up to 128 taps over the last bits, coded with linear
// prediction of their coefficients and a Rice-coded remainder) and probability tables, then an
// arithmetic-coded bit per sample: the predicted bit (the sign of the filter output over the
// history) flipped by the decoded residual, whose probability the table gives by the prediction's
// size. Implemented: one segment per channel and frame, as every SACD stream we have seen codes it;
// several segments per channel are not (they need the full subpart 10 text; listed as a gap).
//
// Decimation (our own design, no standard defines one): DSD at 64·44.1 kHz and up becomes 32-bit
// float PCM at 88.2 kHz (176.4 kHz for DSD256 and up) in two stages:
//   1. a Kaiser-windowed low-pass FIR over the bit stream, run eight bits at a time through
//      per-byte lookup tables, decimating to 352.8 kHz (passband flat to 59 kHz, below about −120 dB
//      from 291 kHz, where nothing can fold back below 44 kHz);
//   2. a 256-tap Kaiser-windowed FIR decimating by 4 (or 2): flat to 30 kHz, below −120 dB from
//      44.1 kHz, so DSD's shaped noise above the audio band is removed before it folds back.
// A DSD bit is ±1; 0 dB is full modulation, so SACD's −6 dB reference level stays at −6 dBFS.

import Accelerate
import CoreMedia
import Foundation

// MARK: - DSF

final class DsfFileDemuxer: RawAudioDemuxer {
  let track: MediaTrack
  let durationNs: Int64
  let ownTags: AudioFileTags?
  private let source: MediaByteSource
  private let dataStart: Int64
  private let blockSize: Int
  private let channels: Int
  private let blocks: Int
  /// Bytes per channel that hold audio (the last block is padded).
  private let audioBytes: Int64
  private let lsbFirst: Bool
  private var next = 0

  static func matches(_ head: [UInt8]) -> Bool {
    head.count >= 28 && Array(head[0..<4]) == Array("DSD ".utf8) && Bytes.u32le(head, 4) == 28
  }

  init?(input: RawAudioInput) {
    let s = input.source
    guard let h = s.read(input.start, 92).map({ [UInt8]($0) }), Self.matches(h),
          Array(h[28..<32]) == Array("fmt ".utf8), Bytes.u32le(h, 40) == 1 else { return nil }
    let channelType = Bytes.u32le(h, 52), channels = Bytes.u32le(h, 56), rate = Bytes.u32le(h, 60)
    let bitsPerSample = Bytes.u32le(h, 64)
    let samples = Int64(Bytes.u32le(h, 68)) | Int64(Bytes.u32le(h, 72)) << 32
    let blockSize = Bytes.u32le(h, 76)
    let fmtSize = Bytes.u32le(h, 32)
    let dataAt = input.start + 28 + Int64(fmtSize)
    guard channels > 0, channels <= 8, rate >= 2_822_400, rate % 44100 == 0 || rate % 48000 == 0,
          bitsPerSample == 1 || bitsPerSample == 8, blockSize > 0, blockSize <= 1 << 20,
          let d = s.read(dataAt, 12).map({ [UInt8]($0) }), Array(d[0..<4]) == Array("data".utf8) else { return nil }
    let dataSize = Int64(Bytes.u32le(d, 4)) | Int64(Bytes.u32le(d, 8)) << 32
    dataStart = dataAt + 12
    let available = min(dataSize - 12, s.size - dataStart)
    let groupBytes = Int64(blockSize * channels)
    blocks = Int(max(0, available) / groupBytes)
    guard blocks > 0 else { return nil }
    source = s
    self.blockSize = blockSize
    self.channels = channels
    audioBytes = min((samples + 7) / 8, Int64(blocks * blockSize))
    lsbFirst = bitsPerSample == 1
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = lsbFirst ? "A_DSD/LSBF" : "A_DSD/MSBF"
    t.sampleRate = Double(rate)
    t.channels = channels
    t.bitDepth = 1
    t.codecPrivate = Data([UInt8(channelType)])
    track = t
    durationNs = Int64(Double(samples) / Double(rate) * 1e9)
    // The ID3v2 tag the header points at.
    let id3At = Int64(Bytes.u32le(h, 20)) | Int64(Bytes.u32le(h, 24)) << 32
    if id3At > 0, id3At + 10 < s.size, let head = s.read(id3At, 10), let size = AudioTagReader.id3v2Size([UInt8](head)),
       let tag = s.read(id3At, Int(min(Int64(size), s.size - id3At))) {
      ownTags = AudioTagReader.id3v2([UInt8](tag))
    } else {
      ownTags = nil
    }
  }

  func seek(toNs ns: Int64) {
    let bytes = Double(max(0, ns)) / 1e9 * track.sampleRate / 8
    next = min(blocks, Int(bytes) / blockSize)
  }

  func nextPacket() -> MediaPacket? {
    guard next < blocks else { return nil }
    let k = next
    next += 1
    let start = Int64(k * blockSize)
    let used = Int(min(Int64(blockSize), audioBytes - start))
    guard used > 0, let raw = source.read(dataStart + Int64(k * blockSize * channels), blockSize * channels) else { return nil }
    // Planar: each channel's [used] bytes in turn.
    var data = Data(capacity: used * channels)
    for c in 0..<channels { data.append(raw.subdata(in: (c * blockSize)..<(c * blockSize + used))) }
    let rate = track.sampleRate
    let pts = Int64(Double(start * 8) / rate * 1e9)
    return MediaPacket(track: 1, ptsNs: pts, durationNs: Int64(Double(used * 8) / rate * 1e9), keyframe: true, data: data)
  }
}

// MARK: - DSDIFF

final class DffFileDemuxer: RawAudioDemuxer {
  let track: MediaTrack
  let durationNs: Int64
  let ownTags: AudioFileTags?
  private let source: MediaByteSource
  private let channels: Int
  /// Uncompressed: the sound data's range. DST: the DST chunk's body.
  private let bodyStart: Int64
  private let bodyEnd: Int64
  private let isDst: Bool
  private let dstFrames: Int
  /// DST frame offsets from the DSTI chunk (each DSTF chunk's header), when the file has one.
  private var dstIndex: [Int64] = []
  private var position: Int64
  private var frame = 0

  /// Bytes per channel in one uncompressed packet.
  private static let rawBytesPerChannel = 4096

  static func matches(_ head: [UInt8]) -> Bool {
    head.count >= 16 && Array(head[0..<4]) == Array("FRM8".utf8) && Array(head[12..<16]) == Array("DSD ".utf8)
  }

  init?(input: RawAudioInput) {
    let s = input.source
    guard let h = s.read(input.start, 16).map({ [UInt8]($0) }), Self.matches(h) else { return nil }
    func u64(_ b: [UInt8], _ i: Int) -> Int64 { Int64(Bytes.u32be(b, i)) << 32 | Int64(Bytes.u32be(b, i + 4)) }
    let formEnd = min(s.size, input.start + 12 + u64(h, 4))
    var at = input.start + 16
    var rate = 0, channels = 0, compression = "", speakers: [String] = []
    var body: (start: Int64, end: Int64, dst: Bool)?
    var frames = 0
    var tags = AudioFileTags()
    var index: [Int64] = []
    while at + 12 <= formEnd, let c = s.read(at, 12).map({ [UInt8]($0) }) {
      let id = String(bytes: c[0..<4], encoding: .ascii) ?? ""
      let size = u64(c, 4)
      let start = at + 12
      guard size >= 0, start + size <= s.size + 1 else { break }
      switch id {
      case "PROP":
        guard size >= 4, size < 1 << 20, let p = s.read(start, Int(size)).map({ [UInt8]($0) }),
              Array(p[0..<4]) == Array("SND ".utf8) else { break }
        var i = 4
        while i + 12 <= p.count {
          let sub = String(bytes: p[i..<(i + 4)], encoding: .ascii) ?? ""
          let n = Int(u64(p, i + 4))
          let b = i + 12
          guard n >= 0, b + n <= p.count else { break }
          switch sub {
          case "FS  " where n >= 4: rate = Bytes.u32be(p, b)
          case "CHNL" where n >= 2:
            channels = Bytes.u16be(p, b)
            var k = b + 2
            while k + 4 <= b + n { speakers.append(String(bytes: p[k..<(k + 4)], encoding: .ascii) ?? ""); k += 4 }
          case "CMPR" where n >= 4: compression = String(bytes: p[b..<(b + 4)], encoding: .ascii) ?? ""
          default: break
          }
          i = b + n + (n & 1)
        }
      case "DSD ":
        body = (start, min(s.size, start + size), false)
      case "DST ":
        body = (start, min(s.size, start + size), true)
        if let f = s.read(start, 24).map({ [UInt8]($0) }), Array(f[0..<4]) == Array("FRTE".utf8) {
          frames = Bytes.u32be(f, 12)
        }
      case "DSTI":
        // Offset (8 bytes) and length (4) of every DSTF chunk.
        if size >= 12, size < 64 << 20, let d = s.read(start, Int(size)).map({ [UInt8]($0) }) {
          var i = 0
          while i + 12 <= d.count { index.append(u64(d, i)); i += 12 }
        }
      case "DIIN":
        if size < 1 << 20, let d = s.read(start, Int(size)).map({ [UInt8]($0) }) { tags.merge(Self.diin(d)) }
      case "ID3 ":
        if size < 64 << 20, let d = s.read(start, Int(size)) { tags.merge(AudioTagReader.id3v2([UInt8](d))) }
      default: break
      }
      at = start + size + (size & 1)
    }
    guard let body, rate >= 2_822_400, channels > 0, channels <= 6,
          (compression == "DSD " && !body.dst) || (compression == "DST " && body.dst) else { return nil }
    source = s
    self.channels = channels
    bodyStart = body.start
    bodyEnd = body.end
    isDst = body.dst
    dstFrames = frames
    dstIndex = index
    position = body.start + (body.dst ? 24 : 0) // past FRTE
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = body.dst ? "A_DST" : "A_DSD/MSBF/INTERLEAVED"
    t.sampleRate = Double(rate)
    t.channels = channels
    t.bitDepth = 1
    t.codecPrivate = Data(speakers.joined().utf8)
    track = t
    if body.dst {
      durationNs = Int64(frames) * 1_000_000_000 / 75
    } else {
      durationNs = Int64(Double((body.end - body.start) / Int64(channels) * 8) / Double(rate) * 1e9)
    }
    ownTags = tags.isEmpty ? nil : tags
  }

  /// DIIN's title and artist.
  private static func diin(_ d: [UInt8]) -> AudioFileTags {
    var tags = AudioFileTags()
    var i = 0
    while i + 12 <= d.count {
      let id = String(bytes: d[i..<(i + 4)], encoding: .ascii) ?? ""
      let n = Int(Int64(Bytes.u32be(d, i + 4)) << 32 | Int64(Bytes.u32be(d, i + 8)))
      let b = i + 12
      guard n >= 0, b + n <= d.count else { break }
      if (id == "DITI" || id == "DIAR"), n >= 4 {
        let length = min(Bytes.u32be(d, b), n - 4)
        if let text = String(bytes: d[(b + 4)..<(b + 4 + length)], encoding: .isoLatin1), !text.isEmpty {
          tags.fields[id == "DITI" ? "title" : "artist"] = text
        }
      }
      i = b + n + (n & 1)
    }
    return tags
  }

  func seek(toNs ns: Int64) {
    let seconds = Double(max(0, ns)) / 1e9
    if isDst {
      let target = min(max(0, dstFrames - 1), Int(seconds * 75))
      if target < dstIndex.count {
        position = dstIndex[target]
        frame = target
        return
      }
      // No index: land proportionally and find the next frame chunk.
      let span = Double(bodyEnd - bodyStart)
      var at = bodyStart + Int64(span * Double(target) / Double(max(1, dstFrames)))
      at = max(bodyStart + 24, at & ~1)
      position = resync(from: at) ?? bodyEnd
      frame = Int(Double(position - bodyStart) / max(1, span) * Double(dstFrames))
    } else {
      let bytes = Int64(seconds * track.sampleRate / 8) / Int64(Self.rawBytesPerChannel) * Int64(Self.rawBytesPerChannel)
      position = min(bodyEnd, bodyStart + bytes * Int64(channels))
    }
  }

  /// The next "DSTF" chunk header at or after [from].
  private func resync(from: Int64) -> Int64? {
    var at = from
    while at < bodyEnd {
      guard let window = source.read(at, Int(min(65536, bodyEnd - at))).map({ [UInt8]($0) }), window.count >= 4 else { return nil }
      var i = 0
      while i + 4 <= window.count {
        if window[i] == 0x44, window[i + 1] == 0x53, window[i + 2] == 0x54, window[i + 3] == 0x46 { return at + Int64(i) }
        i += 1
      }
      at += Int64(window.count - 3)
    }
    return nil
  }

  func nextPacket() -> MediaPacket? {
    if !isDst {
      guard position < bodyEnd else { return nil }
      let count = Int(min(Int64(Self.rawBytesPerChannel * channels), bodyEnd - position)) / channels * channels
      guard count > 0, let data = source.read(position, count) else { return nil }
      let pts = Int64(Double((position - bodyStart) / Int64(channels) * 8) / track.sampleRate * 1e9)
      position += Int64(count)
      return MediaPacket(track: 1, ptsNs: pts, durationNs: Int64(Double(count / channels * 8) / track.sampleRate * 1e9),
                         keyframe: true, data: data)
    }
    while position + 12 <= bodyEnd, let c = source.read(position, 12).map({ [UInt8]($0) }) {
      let id = String(bytes: c[0..<4], encoding: .ascii) ?? ""
      let size = Int64(Bytes.u32be(c, 4)) << 32 | Int64(Bytes.u32be(c, 8))
      let start = position + 12
      guard size >= 0, start + size <= bodyEnd else { position = bodyEnd; return nil }
      position = start + size + (size & 1)
      guard id == "DSTF", size > 0, size < 1 << 22, let data = source.read(start, Int(size)) else { continue }
      let pts = Int64(frame) * 1_000_000_000 / 75
      frame += 1
      return MediaPacket(track: 1, ptsNs: pts, durationNs: 1_000_000_000 / 75, keyframe: true, data: data)
    }
    return nil
  }
}

// MARK: - Routing

enum DsdRouting {
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    let layout: DsdDecoder.Layout
    switch t.codecId {
    case "A_DSD/LSBF": layout = .planar(lsbFirst: true)
    case "A_DSD/MSBF": layout = .planar(lsbFirst: false)
    case "A_DSD/MSBF/INTERLEAVED": layout = .interleaved
    case "A_DST": layout = .dst
    default: return nil
    }
    let rate = t.sampleRate, count = t.channels
    let speakers = DsdDecoder.speakers(t)
    return NativeAudioFormats.decoded { DsdDecoder(dsdRate: rate, channels: count, layout: layout, speakers: speakers) }
  }
}

// MARK: - Decoder

final class DsdDecoder: NativePcmDecoder {
  enum Layout: Equatable {
    /// Each channel's bytes in turn (DSF).
    case planar(lsbFirst: Bool)
    /// Bytes interleaved channel by channel, most significant bit first (DSDIFF).
    case interleaved
    /// DST frames (DSDIFF).
    case dst
  }

  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  /// The DSD bit rate.
  let dsdRate: Double
  private let layout: Layout
  private let decimator: DsdDecimator
  private let dst: DstFrameDecoder?

  init?(dsdRate: Double, channels: Int, layout: Layout, speakers: [NativeSpeaker]) {
    guard channels > 0, channels <= 8, speakers.count == channels, let decimator = DsdDecimator(dsdRate: dsdRate, channels: channels),
          let format = NativePcm.format(rate: decimator.outputRate, speakers: speakers) else { return nil }
    if layout == .dst {
      guard let d = DstFrameDecoder(dsdRate: dsdRate, channels: channels) else { return nil }
      dst = d
    } else {
      dst = nil
    }
    self.dsdRate = dsdRate
    self.channels = channels
    self.layout = layout
    self.decimator = decimator
    sampleRate = decimator.outputRate
    outputFormat = format
  }

  /// The speakers of a DSF channel type or a DSDIFF channel id list.
  static func speakers(_ t: MediaTrack) -> [NativeSpeaker] {
    let n = t.channels
    if t.codecId == "A_DSD/LSBF" || t.codecId == "A_DSD/MSBF", let type = t.codecPrivate?.first {
      // DSF channel types 1–7: mono, stereo, 3 ch, quad, 4 ch, 5 ch, 5.1.
      let layouts: [Int: [NativeSpeaker]] = [
        1: [.center], 2: [.left, .right], 3: [.left, .right, .center],
        4: [.left, .right, .leftSurround, .rightSurround], 5: [.left, .right, .center, .lfe],
        6: [.left, .right, .center, .leftSurround, .rightSurround],
        7: [.left, .right, .center, .lfe, .leftSurround, .rightSurround],
      ]
      if let l = layouts[Int(type)], l.count == n { return l }
    }
    if let ids = t.codecPrivate.flatMap({ String(data: $0, encoding: .ascii) }), ids.count == 4 * n, t.codecId != "A_DSD/LSBF" {
      let map: [String: NativeSpeaker] = [
        "SLFT": .left, "SRGT": .right, "MLFT": .left, "MRGT": .right, "C   ": .center, "LFE ": .lfe,
        "LS  ": .leftSurround, "RS  ": .rightSurround,
      ]
      let chars = Array(ids)
      let list = (0..<n).compactMap { map[String(chars[(4 * $0)..<(4 * $0 + 4)])] }
      if list.count == n, Set(list).count == n { return list }
    }
    return IntegerPcmOutput.speakers(n)
  }

  func reset() { decimator.reset() }

  /// Stage-one history covers about 0.1 ms; a few packets of pre-roll settle both stages.
  var preRollNs: Int64 { 2_000_000 }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let bytes = dsdBytes(packet), !bytes.planes.isEmpty else { return nil }
    let pcm = decimator.process(bytes.planes, bytesPerChannel: bytes.perChannel)
    guard pcm.frames > 0 else { return nil }
    return pcm.samples.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(rebasing: $0[0..<(pcm.frames * channels)]), frames: pcm.frames,
                       format: outputFormat, ptsNs: ptsNs)
    }
  }

  /// The packet as one array of MSB-first bytes per channel.
  func dsdBytes(_ packet: Data) -> (planes: [[UInt8]], perChannel: Int)? {
    let b = [UInt8](packet)
    switch layout {
    case .planar(let lsb):
      let per = b.count / channels
      guard per > 0 else { return nil }
      return ((0..<channels).map { c in
        let plane = Array(b[(c * per)..<((c + 1) * per)])
        return lsb ? plane.map { DsdDecimator.reversed[Int($0)] } : plane
      }, per)
    case .interleaved:
      let per = b.count / channels
      guard per > 0 else { return nil }
      return ((0..<channels).map { c in (0..<per).map { b[$0 * channels + c] } }, per)
    case .dst:
      guard let dst, let interleaved = dst.decode(b) else { return nil }
      let per = interleaved.count / channels
      return ((0..<channels).map { c in (0..<per).map { interleaved[$0 * channels + c] } }, per)
    }
  }

  /// A DST frame as interleaved DSD bytes (the harness checks the DST layer with it).
  func dstBytes(_ packet: Data) -> [UInt8]? { dst?.decode([UInt8](packet)) }
}

/// The two-stage DSD → PCM filter (see the file comment).
final class DsdDecimator {
  let outputRate: Double
  private let channels: Int
  /// Bytes per stage-one output sample (8 bits each).
  private let stride: Int
  /// Stage one: per byte position of the window, the filter's partial sum for each byte value.
  private let tables: [[Float]]
  private let windowBytes: Int
  private let stage2: [Float]
  private let factor2: Int
  /// Per channel: the last stage-one input bytes and stage-two input samples carried over.
  private var history: [[UInt8]]
  private var middle: [[Float]]
  private var out: [Float] = []

  static let reversed: [UInt8] = (0..<256).map { v in
    var r: UInt8 = 0
    for k in 0..<8 where v & (1 << k) != 0 { r |= UInt8(0x80 >> k) }
    return r
  }

  init?(dsdRate: Double, channels: Int) {
    let ratio = dsdRate / 352_800
    guard ratio >= 8, ratio <= 64, ratio == ratio.rounded(), Int(ratio) & (Int(ratio) - 1) == 0 else { return nil }
    stride = Int(ratio) / 8
    self.channels = channels
    // Stage one: length grows with the rate so the transition stays the same in hertz.
    let taps1 = 96 * stride
    let h1 = Self.lowPass(taps: taps1, cutoff: 175_000 / dsdRate, beta: 12)
    windowBytes = taps1 / 8
    var tables: [[Float]] = []
    for j in 0..<windowBytes {
      // Byte j of the window: bit 7 (first in time) meets tap 8j.
      var t = [Float](repeating: 0, count: 256)
      for v in 0..<256 {
        var sum = 0.0
        for k in 0..<8 { sum += ((v >> (7 - k)) & 1 == 1 ? 1 : -1) * h1[8 * j + k] }
        t[v] = Float(sum)
      }
      tables.append(t)
    }
    self.tables = tables
    // Stage two: 352.8 kHz → 88.2 kHz (176.4 kHz for DSD256 and above, which carry more band).
    factor2 = dsdRate >= 11_289_600 ? 2 : 4
    outputRate = 352_800 / Double(factor2)
    let cutoff = factor2 == 4 ? 37_000.0 : 60_000.0
    stage2 = Self.lowPass(taps: 256, cutoff: cutoff / 352_800, beta: 13).map(Float.init).reversed()
    history = [[UInt8]](repeating: [UInt8](repeating: 0x69, count: windowBytes), count: channels)
    middle = [[Float]](repeating: [Float](repeating: 0, count: 255), count: channels)
  }

  func reset() {
    for c in 0..<channels {
      history[c] = [UInt8](repeating: 0x69, count: windowBytes)
      middle[c] = [Float](repeating: 0, count: 255)
    }
  }

  /// A Kaiser-windowed sinc low-pass of [taps] taps with its cutoff as a fraction of the input
  /// rate, unity gain at DC.
  static func lowPass(taps: Int, cutoff: Double, beta: Double) -> [Double] {
    func bessel0(_ x: Double) -> Double {
      var sum = 1.0, term = 1.0, k = 1.0
      while term > 1e-12 * sum {
        term *= (x / (2 * k)) * (x / (2 * k))
        sum += term
        k += 1
      }
      return sum
    }
    let m = Double(taps - 1) / 2
    var h = (0..<taps).map { n -> Double in
      let x = Double(n) - m
      let sinc = x == 0 ? 2 * cutoff : sin(2 * Double.pi * cutoff * x) / (Double.pi * x)
      let r = x / m
      return sinc * bessel0(beta * (1 - r * r).squareRoot()) / bessel0(beta)
    }
    let sum = h.reduce(0, +)
    h = h.map { $0 / sum }
    return h
  }

  /// Interleaved PCM for one packet's MSB-first bytes per channel.
  func process(_ planes: [[UInt8]], bytesPerChannel: Int) -> (samples: [Float], frames: Int) {
    // Stage one, per channel: one output per [stride] input bytes.
    var produced = 0
    var outputs: [[Float]] = []
    for c in 0..<channels {
      let input = history[c] + planes[c]
      let count1 = (input.count - windowBytes) / stride
      var mid = middle[c]
      mid.reserveCapacity(mid.count + count1)
      tables.withUnsafeBufferPointer { tables in
        input.withUnsafeBufferPointer { input in
          for i in 0..<count1 {
            // The window ends at the newest byte; byte j of the window is the j-th oldest.
            let base = (i + 1) * stride
            var sum: Float = 0
            for j in 0..<windowBytes { sum += tables[j][Int(input[base + j])] }
            mid.append(sum)
          }
        }
      }
      // The next window starts one step past the last one used here.
      history[c] = Array(input[(count1 * stride)...])
      // Stage two over whatever whole decimation steps there are.
      let taps = stage2.count
      let count2 = mid.count >= taps ? (mid.count - taps) / factor2 + 1 : 0
      var y = [Float](repeating: 0, count: count2)
      if count2 > 0 {
        vDSP_desamp(mid, vDSP_Stride(factor2), stage2, &y, vDSP_Length(count2), vDSP_Length(taps))
        middle[c] = Array(mid[(count2 * factor2)...])
      } else {
        middle[c] = mid
      }
      outputs.append(y)
      produced = c == 0 ? count2 : min(produced, count2)
    }
    if out.count < produced * channels { out = [Float](repeating: 0, count: produced * channels) }
    for c in 0..<channels {
      let y = outputs[c]
      for i in 0..<produced { out[i * channels + c] = y[i] }
    }
    return (out, produced)
  }
}

// MARK: - DST

/// Dovo's DST frame decoder: DSD bytes interleaved by channel out, most significant bit first.
final class DstFrameDecoder {
  private let channels: Int
  /// DSD bits per channel in a frame (588 × the rate's multiple of 44.1 kHz × 8 … = rate / 75).
  private let bitsPerFrame: Int
  private static let maxElements = 12

  private struct Table {
    var elements = 1
    var lengths = [Int](repeating: 0, count: 12)
    var coefficients = [[Int]](repeating: [Int](repeating: 0, count: 128), count: 12)
  }

  init?(dsdRate: Double, channels: Int) {
    guard channels > 0, channels <= 6, dsdRate <= 512 * 44100 else { return nil }
    bitsPerFrame = Int(dsdRate) / 75
    guard bitsPerFrame > 0, bitsPerFrame % 8 == 0 else { return nil }
    self.channels = channels
  }

  func decode(_ frame: [UInt8]) -> [UInt8]? {
    guard frame.count > 1 else { return nil }
    let total = bitsPerFrame / 8 * channels
    var bits = NativeBits(frame)
    if !bits.bit() {
      // Plain DSD: the bytes follow the first; a short frame is padded with DSD silence.
      _ = bits.bit()
      guard bits.read(6) == 0 else { return nil }
      var out = Array(frame[1...].prefix(total))
      if out.count < total { out += [UInt8](repeating: 0x69, count: total - out.count) }
      return out
    }
    // One segment per channel, the same for all, ending with the channel: anything else is a gap.
    guard bits.bit(), bits.bit(), bits.bit() else { return nil }
    let sameMap = bits.bit()
    var filters = Table(), probabilities = Table()
    var filterOf = [Int](repeating: 0, count: channels), tableOf = [Int](repeating: 0, count: channels)
    guard Self.readMap(&bits, &filters, &filterOf, channels) else { return nil }
    if sameMap {
      probabilities.elements = filters.elements
      tableOf = filterOf
    } else {
      guard Self.readMap(&bits, &probabilities, &tableOf, channels) else { return nil }
    }
    let halfProbability = (0..<channels).map { _ in bits.bit() }
    guard Self.readTable(&bits, &filters, predictors: [[-8], [-16, 8], [-9, -5, 6]], lengthBits: 7, coefficientBits: 9,
                         signed: true, offset: 0),
          Self.readTable(&bits, &probabilities, predictors: [[-8], [-16, 8], [-24, 24, -8]], lengthBits: 6,
                         coefficientBits: 7, signed: false, offset: 1),
          !bits.bit() else { return nil }
    // Per filter: for each history byte, the sum of ±coefficient for every value of that byte.
    var lookup = [Int16](repeating: 0, count: filters.elements * 16 * 256)
    for e in 0..<filters.elements {
      let length = filters.lengths[e]
      for j in 0..<16 {
        let taps = max(0, min(8, length - j * 8))
        for v in 0..<256 {
          var sum = 0
          for l in 0..<taps { sum += ((v >> l) & 1 == 1 ? 1 : -1) * filters.coefficients[e][j * 8 + l] }
          guard sum >= Int(Int16.min), sum <= Int(Int16.max) else { return nil }
          lookup[(e * 16 + j) * 256 + v] = Int16(sum)
        }
      }
    }
    var coder = Arithmetic(&bits)
    var out = [UInt8](repeating: 0, count: total)
    // Each channel's last 128 bits, newest in bit 0 of [low].
    var low = [UInt64](repeating: 0xAAAA_AAAA_AAAA_AAAA, count: channels)
    var high = [UInt64](repeating: 0xAAAA_AAAA_AAAA_AAAA, count: channels)
    // The frame's first decision is a flag the format defines but no decoder uses.
    let first = filters.coefficients[0][0]
    _ = coder.decode(&bits, Int(Self.reversed7(first & 127) >> 1) + 1)
    let probabilityLengths = probabilities.lengths, probabilityCoefficients = probabilities.coefficients
    lookup.withUnsafeBufferPointer { lookup in
      for i in 0..<bitsPerFrame {
        for c in 0..<channels {
          let e = filterOf[c]
          let base = e * 16 * 256
          var predict: Int = 0
          let l = low[c], h = high[c]
          for j in 0..<8 { predict += Int(lookup[base + j * 256 + Int((l >> UInt64(8 * j)) & 0xFF)]) }
          for j in 0..<8 { predict += Int(lookup[base + (8 + j) * 256 + Int((h >> UInt64(8 * j)) & 0xFF)]) }
          let p16 = Int16(truncatingIfNeeded: predict)
          let probability: Int
          if !halfProbability[c] || i >= filters.lengths[e] {
            let t = tableOf[c]
            let index = Int(p16.magnitude) >> 3
            probability = probabilityCoefficients[t][min(index, probabilityLengths[t] - 1)]
          } else {
            probability = 128
          }
          let residual = coder.decode(&bits, probability)
          let v = (Int(p16 >> 15) ^ (residual ? 1 : 0)) & 1
          out[(i >> 3) * channels + c] |= UInt8(v << (7 - (i & 7)))
          high[c] = high[c] << 1 | l >> 63
          low[c] = l << 1 | UInt64(v)
        }
      }
    }
    return out
  }

  /// Bit-reversal of a 7-bit value's byte (the first decision's probability).
  private static func reversed7(_ v: Int) -> UInt8 { DsdDecimator.reversed[v & 0xFF] }

  private static func readMap(_ bits: inout NativeBits, _ t: inout Table, _ map: inout [Int], _ channels: Int) -> Bool {
    t.elements = 1
    map = [Int](repeating: 0, count: channels)
    if bits.bit() { return true }
    for c in 1..<max(1, channels) {
      let width = Int.bitWidth - t.elements.leadingZeroBitCount
      let v = Int(bits.read(width))
      if v == t.elements {
        t.elements += 1
        if t.elements >= maxElements { return false }
      } else if v > t.elements {
        return false
      }
      map[c] = v
    }
    return true
  }

  /// A Rice code with a zero-run prefix, then a sign bit for non-zero values.
  private static func signedRice(_ bits: inout NativeBits, _ k: Int) -> Int? {
    var zeros = 0
    while !bits.bit() {
      zeros += 1
      if zeros > 32 || bits.bitsLeft < 0 { return nil }
    }
    var v = zeros << k | Int(bits.read(k))
    if v != 0, bits.bit() { v = -v }
    return v
  }

  private static func readTable(_ bits: inout NativeBits, _ t: inout Table, predictors: [[Int]], lengthBits: Int,
                                coefficientBits: Int, signed: Bool, offset: Int) -> Bool {
    for e in 0..<t.elements {
      let length = Int(bits.read(lengthBits)) + 1
      t.lengths[e] = length
      func plain() -> Int { (signed ? Int(bits.readSigned(coefficientBits)) : Int(bits.read(coefficientBits))) + offset }
      if !bits.bit() {
        for j in 0..<length { t.coefficients[e][j] = plain() }
        continue
      }
      let method = Int(bits.read(2))
      guard method < 3 else { return false }
      for j in 0...method { t.coefficients[e][j] = plain() }
      let k = Int(bits.read(3))
      var j = method + 1
      while j < length {
        var x = 0
        for m in 0...method { x += predictors[method][m] * t.coefficients[e][j - m - 1] }
        guard var c = signedRice(&bits, k) else { return false }
        if x >= 0 { c -= (x + 4) / 8 } else { c += (-x + 3) / 8 }
        if !signed, c < offset || c >= offset + (1 << coefficientBits) { return false }
        t.coefficients[e][j] = c
        j += 1
      }
    }
    return bits.bitsLeft >= 0
  }

  /// The 12-bit arithmetic decoder of DST.
  private struct Arithmetic {
    var a: UInt32 = 4095
    var c: UInt32

    init(_ bits: inout NativeBits) { c = bits.read(12) }

    /// One decision with probability [p]/256 of being 0 (false).
    @inline(__always)
    mutating func decode(_ bits: inout NativeBits, _ p: Int) -> Bool {
      let k = (a >> 8) | ((a >> 7) & 1)
      let q = k &* UInt32(truncatingIfNeeded: p)
      let rest = a &- q
      let bit: Bool
      if c < rest {
        bit = true
        a = rest
      } else {
        bit = false
        a = q
        c = c &- rest
      }
      if a < 2048 {
        let n = a == 0 ? 11 : a.leadingZeroBitCount - 20
        a <<= UInt32(n)
        c = (c << UInt32(n)) | bits.read(n)
      }
      return bit
    }
  }
}
