// OWNER: NAT-07
//
// Audio elementary-stream framing for the container readers (docs/v1.2/player/NATIVE_ENGINE.md,
// step 5a). Transport streams, AVI and ASF carry audio as a byte stream whose packets need not line
// up with codec frames; the splitter here finds each frame by its header and hands out one frame
// per packet with its time, as Matroska stores them:
//
// - AAC in ADTS (ISO/IEC 13818-7 / 14496-3): headers dropped, the AudioSpecificConfig built;
// - AC-3 and E-AC-3 (ETSI TS 102 366): an independent frame plus its dependent frames is one packet;
// - MPEG-1/2 audio layers I–III (ISO/IEC 11172-3, 13818-3);
// - DTS (ETSI TS 102 114): the core frame plus its DTS-HD extension substream.
//
// A frame's time is the PES (or chunk) time it starts in, if that time is still unused (ISO/IEC
// 13818-1 §2.4.3.7); later frames of the same PES count on by their length.

import CoreMedia
import Foundation

/// What one frame header says.
struct AudioFrameHeader {
  let length: Int
  let sampleRate: Double
  let channels: Int
  /// Samples per channel in the frame.
  let samples: Int
  let codecId: String
  /// The codec configuration (an AudioSpecificConfig for ADTS).
  var config: Data?
  /// E-AC-3: false for a dependent substream frame (it joins the frame before it).
  var independent = true
  /// The header bytes that precede the payload a packet keeps (ADTS: 7 or 9).
  var strip = 0

  var durationNs: Int64 { sampleRate > 0 ? Int64(Double(samples) / sampleRate * 1_000_000_000) : 0 }
}

enum AudioFrameKind: Equatable {
  case adts, ac3, mpeg, dts
  /// DTS-HD extension substreams with no core frame before them (a lossless-only DTS-HD file):
  /// the format comes from the file's audio presentation header.
  case dtsSubstream(sampleRate: Double, channels: Int, samples: Int)
}

enum AudioFrameParser {
  enum Result {
    case frame(AudioFrameHeader)
    case needMore
    case invalid
  }

  static let aacRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

  /// The frame header at [i] of [b].
  static func header(_ kind: AudioFrameKind, _ b: UnsafeRawBufferPointer, _ i: Int) -> Result {
    switch kind {
    case .adts: return adts(b, i)
    case .ac3: return ac3(b, i)
    case .mpeg: return mpeg(b, i)
    case .dts: return dts(b, i)
    case .dtsSubstream(let rate, let channels, let samples): return dtsSubstream(b, i, rate, channels, samples)
    }
  }

  // MARK: ADTS

  private static func adts(_ b: UnsafeRawBufferPointer, _ i: Int) -> Result {
    guard i + 7 <= b.count else { return .needMore }
    guard b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 else { return .invalid }
    let protectionAbsent = b[i + 1] & 1 == 1
    let profile = Int(b[i + 2] >> 6)
    let rateIndex = Int((b[i + 2] >> 2) & 0x0F)
    let channelConfig = Int((b[i + 2] & 1) << 2 | b[i + 3] >> 6)
    let length = Int(b[i + 3] & 3) << 11 | Int(b[i + 4]) << 3 | Int(b[i + 5] >> 5)
    let blocks = Int(b[i + 6] & 3) + 1
    let headerLength = protectionAbsent ? 7 : 9
    guard rateIndex < 13, length > headerLength else { return .invalid }
    let objectType = profile + 1
    let asc = UInt16(objectType << 11 | rateIndex << 7 | channelConfig << 3)
    var h = AudioFrameHeader(length: length, sampleRate: aacRates[rateIndex],
                             channels: channelConfig == 7 ? 8 : max(channelConfig, 1), samples: 1024 * blocks,
                             codecId: "A_AAC", config: Data([UInt8(asc >> 8), UInt8(asc & 0xFF)]))
    h.strip = headerLength
    return .frame(h)
  }

  // MARK: AC-3 / E-AC-3

  private static let ac3Words48: [Int] = [64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 640, 768, 896,
                                          1024, 1152, 1280]
  private static let ac3Words44: [Int] = [69, 87, 104, 121, 139, 174, 208, 243, 278, 348, 417, 487, 557, 696, 835, 975,
                                          1114, 1253, 1393]
  private static let acmodChannels = [2, 1, 2, 3, 3, 4, 4, 5]

  private static func ac3(_ b: UnsafeRawBufferPointer, _ i: Int) -> Result {
    guard i + 8 <= b.count else { return .needMore }
    guard b[i] == 0x0B, b[i + 1] == 0x77 else { return .invalid }
    let bsid = Int(b[i + 5] >> 3)
    if bsid <= 10 {
      let fscod = Int(b[i + 4] >> 6)
      let code = Int(b[i + 4] & 0x3F)
      guard fscod < 3, code < 38 else { return .invalid }
      let words: Int
      switch fscod {
      case 0: words = ac3Words48[code / 2]
      case 1: words = ac3Words44[code / 2] + (code & 1)
      default: words = ac3Words48[code / 2] * 3 / 2
      }
      var bits = BitReader([b[i + 6], b[i + 7]])
      let acmod = bits.read(3) ?? 0
      if acmod & 1 == 1 && acmod != 1 { bits.skip(2) }
      if acmod & 4 != 0 { bits.skip(2) }
      if acmod == 2 { bits.skip(2) }
      let lfe = bits.read(1) ?? 0
      return .frame(AudioFrameHeader(length: words * 2, sampleRate: [48000, 44100, 32000][fscod],
                                     channels: acmodChannels[acmod] + lfe, samples: 1536, codecId: "A_AC3"))
    }
    guard bsid <= 16 else { return .invalid }
    let strmtyp = Int(b[i + 2] >> 6)
    let size = (Int(b[i + 2] & 7) << 8 | Int(b[i + 3]) + 1) * 2
    let fscod = Int(b[i + 4] >> 6)
    let rate: Double
    let blocks: Int
    if fscod == 3 {
      let fscod2 = Int((b[i + 4] >> 4) & 3)
      guard fscod2 < 3 else { return .invalid }
      rate = [24000, 22050, 16000][fscod2]
      blocks = 6
    } else {
      rate = [48000, 44100, 32000][fscod]
      blocks = [1, 2, 3, 6][Int((b[i + 4] >> 4) & 3)]
    }
    let acmod = Int((b[i + 4] >> 1) & 7)
    let lfe = Int(b[i + 4] & 1)
    guard size >= 8, strmtyp < 3 else { return .invalid }
    var h = AudioFrameHeader(length: size, sampleRate: rate, channels: acmodChannels[acmod] + lfe, samples: 256 * blocks,
                             codecId: "A_EAC3")
    h.independent = strmtyp != 1
    return .frame(h)
  }

  // MARK: MPEG audio

  private static let bitrates: [[Int]] = [
    [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], // V1 L1
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],    // V1 L2
    [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],     // V1 L3
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],    // V2 L1
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],         // V2 L2, L3
  ]

  private static func mpeg(_ b: UnsafeRawBufferPointer, _ i: Int) -> Result {
    guard i + 4 <= b.count else { return .needMore }
    guard b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return .invalid }
    let version = Int((b[i + 1] >> 3) & 3) // 0: 2.5, 2: 2, 3: 1
    let layer = 4 - Int((b[i + 1] >> 1) & 3) // 1…3
    let bitrateIndex = Int(b[i + 2] >> 4)
    let rateIndex = Int((b[i + 2] >> 2) & 3)
    let padding = Int((b[i + 2] >> 1) & 1)
    let mono = b[i + 3] >> 6 == 3
    guard version != 1, layer < 4, bitrateIndex < 15, rateIndex < 3 else { return .invalid }
    let v1 = version == 3
    let table = v1 ? layer - 1 : (layer == 1 ? 3 : 4)
    let bitrate = bitrates[table][bitrateIndex] * 1000
    let rate = [44100, 48000, 32000][rateIndex] >> (v1 ? 0 : (version == 2 ? 1 : 2))
    var length: Int
    let samples: Int
    switch layer {
    case 1:
      length = (12 * bitrate / rate + padding) * 4
      samples = 384
    case 2:
      length = 144 * bitrate / rate + padding
      samples = 1152
    default:
      length = (v1 ? 144 : 72) * bitrate / rate + padding
      samples = v1 ? 1152 : 576
    }
    if bitrateIndex == 0 {
      // Free format exists for layers II and III in practice; layer I "frames" are chance bytes.
      guard layer > 1 else { return .invalid }
      // Free format: the frame runs to the next header of the same stream (the bit rate is the
      // stream's own, at most 640 kbit/s for layer III; its padding is in the distance).
      let limit = min(b.count, i + 2 * (layer == 1 ? 48 : (v1 ? 144 : 72)) * 640_000 / rate + 8)
      var k = i + 4
      while k + 3 < limit, !(b[k] == b[i] && b[k + 1] == b[i + 1] && b[k + 2] & 0xFC == b[i + 2] & 0xFC
                              && b[k + 3] & 0xC0 == b[i + 3] & 0xC0) {
        k += 1
      }
      guard k + 3 < limit else { return limit == b.count ? .needMore : .invalid }
      length = k - i
    }
    guard length > 4 else { return .invalid }
    return .frame(AudioFrameHeader(length: length, sampleRate: Double(rate), channels: mono ? 1 : 2, samples: samples,
                                   codecId: "A_MPEG/L\(layer)"))
  }

  // MARK: DTS

  private static func dts(_ b: UnsafeRawBufferPointer, _ i: Int) -> Result {
    guard i + 16 <= b.count else { return .needMore }
    guard b[i] == 0x7F, b[i + 1] == 0xFE, b[i + 2] == 0x80, b[i + 3] == 0x01 else { return .invalid }
    guard let core = DtsCoreHeader.parse(Data(bytes: b.baseAddress! + i, count: 16)) else { return .invalid }
    var length = core.frameSize
    // A DTS-HD extension substream right after the core belongs to the same frame.
    let e = i + length
    if e + 12 > b.count { return .needMore }
    if b[e] == 0x64, b[e + 1] == 0x58, b[e + 2] == 0x20, b[e + 3] == 0x25 {
      var bits = BitReader([b[e + 4], b[e + 5], b[e + 6], b[e + 7], b[e + 8], b[e + 9]])
      bits.skip(10)
      let wide = bits.flag()
      bits.skip(wide ? 12 : 8)
      length += (bits.read(wide ? 20 : 16) ?? 0) + 1
    }
    return .frame(AudioFrameHeader(length: length, sampleRate: Double(core.sampleRate),
                                   channels: DtsCoreHeader.amodeChannels[core.amode] + (core.lfe ? 1 : 0),
                                   samples: core.samples, codecId: "A_DTS"))
  }
}

extension AudioFrameParser {
  /// One extension substream frame: its size from the header (sync 64 58 20 25).
  fileprivate static func dtsSubstream(_ b: UnsafeRawBufferPointer, _ i: Int, _ rate: Double, _ channels: Int,
                                       _ samples: Int) -> Result {
    guard i + 12 <= b.count else { return .needMore }
    guard b[i] == 0x64, b[i + 1] == 0x58, b[i + 2] == 0x20, b[i + 3] == 0x25 else { return .invalid }
    var bits = BitReader([b[i + 4], b[i + 5], b[i + 6], b[i + 7], b[i + 8], b[i + 9]])
    bits.skip(10)
    let wide = bits.flag()
    bits.skip(wide ? 12 : 8)
    let length = (bits.read(wide ? 20 : 16) ?? 0) + 1
    return .frame(AudioFrameHeader(length: length, sampleRate: rate, channels: channels, samples: samples, codecId: "A_DTS"))
  }
}

/// Splits an audio byte stream into timed frames.
final class AudioFrameSplitter {
  let kind: AudioFrameKind
  /// The first frame's header (the track's format).
  private(set) var format: AudioFrameHeader?
  private var buffer: [UInt8] = []
  private var start = 0
  /// The stream offset of buffer[0].
  private var base: Int64 = 0
  private var marks: [(offset: Int64, ptsNs: Int64)] = []
  private var nextPtsNs: Int64?
  /// Bytes per second when each pushed time is that of the chunk's first byte (constant bit rate
  /// AVI audio): a frame starting inside a chunk is timed by its place in it. 0: each time is the
  /// time of the first frame that starts in the chunk (MPEG PES).
  var byteRate: Double = 0

  init(kind: AudioFrameKind) { self.kind = kind }

  func reset() {
    buffer.removeAll(keepingCapacity: true)
    start = 0
    base = 0
    marks.removeAll()
    nextPtsNs = nil
  }

  /// Appends a PES payload (or chunk) whose first byte has [ptsNs].
  func push(_ bytes: UnsafeRawBufferPointer, ptsNs: Int64?) {
    // Times of PES packets already passed by are spent (only the one the read position is in
    // may still apply), so a stream without valid frames doesn't pile them up.
    while marks.count >= 2, marks[1].offset <= base + Int64(start) { marks.removeFirst() }
    if let ptsNs { marks.append((base + Int64(buffer.count), ptsNs)) }
    if start > 65536, start * 2 > buffer.count {
      buffer.removeFirst(start)
      base += Int64(start)
      start = 0
    }
    buffer.append(contentsOf: bytes)
  }

  func push(_ data: Data, ptsNs: Int64?) { data.withUnsafeBytes { push($0, ptsNs: ptsNs) } }

  /// The next whole frame: its payload, time and header. With [final], the last frame is handed
  /// out without waiting to see what follows it.
  func next(final: Bool = false) -> (data: Data, ptsNs: Int64?, header: AudioFrameHeader)? {
    buffer.withUnsafeBytes { all -> (Data, Int64?, AudioFrameHeader)? in
      while start < all.count {
        switch AudioFrameParser.header(kind, all, start) {
        case .needMore:
          return nil
        case .invalid:
          start += 1
          continue
        case .frame(let h):
          // The stream's last frame cut short goes out as it is (the reference reader's way; the
          // decoder makes what it can of it).
          guard start + h.length <= all.count || final && h.independent && all.count - start > 4 else { return nil }
          var end = min(start + h.length, all.count)
          if kind == .ac3, h.independent {
            // Dependent E-AC-3 frames after this one join it.
            while true {
              let after = AudioFrameParser.header(kind, all, end)
              if case .frame(let d) = after, !d.independent {
                guard end + d.length <= all.count else { return nil }
                end += d.length
                continue
              }
              if case .needMore = after, !final { return nil }
              break
            }
          } else if !h.independent {
            start = end
            continue
          }
          let offset = base + Int64(start)
          var pts: Int64?
          var markOffset = offset
          while let first = marks.first, first.offset <= offset {
            pts = first.ptsNs
            markOffset = first.offset
            marks.removeFirst()
          }
          if let at = pts, byteRate > 0 { pts = at + Int64((Double(offset - markOffset) * 1e9 / byteRate).rounded()) }
          let frameStart = start + h.strip
          let data = Data(bytes: all.baseAddress! + frameStart, count: end - frameStart)
          start = end
          if format == nil { format = h }
          let time = pts ?? nextPtsNs
          if let time { nextPtsNs = time + h.durationNs }
          return (data, time, h)
        }
      }
      return nil
    }
  }
}

/// Linear PCM (`A_PCM/INT/LIT`, `A_PCM/INT/BIG`, `A_PCM/FLOAT/IEEE`) to the engine's Float32 PCM:
/// AVI and ASF tracks, and Blu-ray LPCM once its reader has unpacked it.
final class LinearPcmDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private let bytesPerSample: Int
  private let bigEndian: Bool
  private let isFloat: Bool
  private var pcm: [Float] = []

  init?(sampleRate: Double, channels: Int, bits: Int, bigEndian: Bool, isFloat: Bool) {
    guard sampleRate > 0, channels > 0, channels <= 8, [8, 16, 24, 32].contains(bits), !isFloat || bits == 32,
          let format = NativePcm.format(rate: sampleRate, speakers: Self.speakers(channels)) else { return nil }
    self.sampleRate = sampleRate
    self.channels = channels
    outputFormat = format
    bytesPerSample = bits / 8
    self.bigEndian = bigEndian
    self.isFloat = isFloat
  }

  /// WAVE channel order for each count.
  static func speakers(_ n: Int) -> [NativeSpeaker] {
    switch n {
    case 1: return [.center]
    case 2: return [.left, .right]
    case 3: return [.left, .right, .center]
    case 4: return [.left, .right, .leftSurround, .rightSurround]
    case 5: return [.left, .right, .center, .leftSurround, .rightSurround]
    case 6: return [.left, .right, .center, .lfe, .leftSurround, .rightSurround]
    case 7: return [.left, .right, .center, .lfe, .centerSurround, .leftSurround, .rightSurround]
    default: return [.left, .right, .center, .lfe, .rearSurroundLeft, .rearSurroundRight, .leftSurround, .rightSurround]
    }
  }

  func reset() {}

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let frames = packet.count / (bytesPerSample * channels)
    guard frames > 0 else { return nil }
    let count = frames * channels
    if pcm.count < count { pcm = [Float](repeating: 0, count: count) }
    let n = bytesPerSample, big = bigEndian, float = isFloat
    packet.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
      pcm.withUnsafeMutableBufferPointer { dst in
        for i in 0..<count {
          let o = i * n
          var v: UInt32 = 0
          if big {
            for k in 0..<n { v = v << 8 | UInt32(src[o + k]) }
          } else {
            for k in stride(from: n - 1, through: 0, by: -1) { v = v << 8 | UInt32(src[o + k]) }
          }
          if float {
            dst[i] = Float(bitPattern: v)
          } else if n == 1 {
            dst[i] = (Float(v) - 128) / 128
          } else {
            dst[i] = Float(Int32(bitPattern: v << UInt32(32 - 8 * n))) / 2_147_483_648
          }
        }
      }
    }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(rebasing: $0[0..<count]), frames: frames, format: outputFormat, ptsNs: ptsNs)
    }
  }
}

/// G.711 A-law and µ-law (QuickTime `alaw` / `ulaw`, WAVE tags 6 and 7): one byte per sample,
/// expanded through a 256-entry table built from the companding curves of ITU-T G.711.
final class G711Decoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private let table: [Float]
  private var pcm: [Float] = []

  init?(sampleRate: Double, channels: Int, aLaw: Bool) {
    guard sampleRate > 0, channels > 0, channels <= 8,
          let format = NativePcm.format(rate: sampleRate, speakers: LinearPcmDecoder.speakers(channels)) else { return nil }
    self.sampleRate = sampleRate
    self.channels = channels
    outputFormat = format
    table = (0..<256).map { Float(aLaw ? Self.aLaw(UInt8($0)) : Self.muLaw(UInt8($0))) / 32768 }
  }

  /// An A-law code word (even bits inverted on the line), as a 16-bit sample.
  private static func aLaw(_ code: UInt8) -> Int {
    let b = Int(code ^ 0x55)
    let segment = (b >> 4) & 7, step = b & 0x0F
    let magnitude = segment == 0 ? (step << 4) + 8 : ((step << 4) + 0x108) << (segment - 1)
    return b & 0x80 != 0 ? magnitude : -magnitude
  }

  /// A µ-law code word (stored inverted), as a 16-bit sample.
  private static func muLaw(_ code: UInt8) -> Int {
    let b = Int(~code)
    let segment = (b >> 4) & 7, step = b & 0x0F
    let magnitude = (((step << 3) + 0x84) << segment) - 0x84
    return b & 0x80 != 0 ? -magnitude : magnitude
  }

  func reset() {}

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let frames = packet.count / channels
    guard frames > 0 else { return nil }
    let count = frames * channels
    if pcm.count < count { pcm = [Float](repeating: 0, count: count) }
    packet.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
      table.withUnsafeBufferPointer { t in
        pcm.withUnsafeMutableBufferPointer { dst in
          for i in 0..<count { dst[i] = t[Int(src[i])] }
        }
      }
    }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(rebasing: $0[0..<count]), frames: frames, format: outputFormat, ptsNs: ptsNs)
    }
  }
}
