// OWNER: NAT-08
//
// MPEG audio layers I and II (ISO/IEC 11172-3, and the lower sample rates of ISO/IEC 13818-3):
// `A_MPEG/L1` and `A_MPEG/L2` from MPEG-TS, MPEG program streams, AVI and Matroska
// (docs/v1.2/player/NATIVE_ENGINE.md, step 5).
//
// AudioToolbox decodes them where the system has a decoder; otherwise (or when its decoder
// produces nothing) Dovo's own decoder takes over:
//
// - Layer I: 4-bit allocations, 6-bit scale factors, 12 samples per subband.
// - Layer II: the allocation tables of 11172-3 Annex B.2 (chosen by sample rate and bit rate per
//   channel) and of 13818-3 for the lower rates, scale factor selection, grouped 3/5/9-level codes.
// - Joint (intensity) stereo above the bound, dual channel and mono; the CRC isn't checked.
// - Polyphase synthesis with the standard's 512-tap window (Annex B.3), matrixing through vDSP.
//
// The multichannel extension of 13818-3 isn't decoded (its stereo base plays).

import Accelerate
import AudioToolbox
import CoreMedia
import Foundation

enum MpegAudioDecoders {
  /// A decoder for layer [layer] (1 or 2) at [sampleRate] with [channels] output channels.
  static func make(layer: Int, sampleRate: Double, channels: Int) -> NativePcmDecoder? {
    MpegAudioLayerDecoder(layer: layer, sampleRate: sampleRate, channels: channels)
  }
}

/// AudioToolbox first, Dovo's decoder when the system decodes nothing.
private final class MpegAudioLayerDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private var system: NativeAudioDecoder?
  private let own: MpegAudioLayer12Decoder
  private var systemFailures = 0

  init?(layer: Int, sampleRate: Double, channels: Int) {
    guard let own = MpegAudioLayer12Decoder(sampleRate: sampleRate, channels: channels) else { return nil }
    self.own = own
    self.sampleRate = sampleRate
    self.channels = own.channels
    outputFormat = own.outputFormat
    var asbd = AudioStreamBasicDescription()
    asbd.mFormatID = layer == 1 ? kAudioFormatMPEGLayer1 : kAudioFormatMPEGLayer2
    asbd.mSampleRate = sampleRate
    asbd.mChannelsPerFrame = UInt32(own.channels)
    asbd.mFramesPerPacket = layer == 1 ? 384 : 1152
    if let decoder = NativeAudioDecoder(NativeAudioInput(asbd: asbd, cookies: [nil])), decoder.channels == own.channels {
      system = decoder
    }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    if let system {
      if let sample = system.decode(packet, ptsNs: ptsNs) {
        systemFailures = 0
        return sample
      }
      systemFailures += 1
      if systemFailures >= 3 { self.system = nil }
    }
    return own.decode(packet, ptsNs: ptsNs)
  }

  func reset() {
    system?.reset()
    own.reset()
  }
}

/// Dovo's own layer I / II decoder.
final class MpegAudioLayer12Decoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription
  private var synthesis: [Synthesis]
  private var pcm: [Float] = []
  /// Subband samples of one granule: [channel][3 × 32].
  private var granule = [[Float]](repeating: [Float](repeating: 0, count: 96), count: 2)

  init?(sampleRate: Double, channels: Int) {
    let n = max(1, min(channels, 2))
    guard sampleRate > 0, let format = NativePcm.format(rate: sampleRate, speakers: LinearPcmDecoder.speakers(n)) else {
      return nil
    }
    self.sampleRate = sampleRate
    self.channels = n
    outputFormat = format
    synthesis = [Synthesis(), Synthesis()]
  }

  func reset() { synthesis = [Synthesis(), Synthesis()] }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let bytes = [UInt8](packet)
    pcm.removeAll(keepingCapacity: true)
    var at = 0
    var frames = 0
    while at + 4 <= bytes.count {
      guard let header = Header(bytes, at), at + header.length <= bytes.count + 1 else { break }
      let end = min(at + header.length, bytes.count)
      var r = AudioBits(bytes, from: at + 4 + (header.crc ? 2 : 0), to: end)
      let produced = header.layer == 1 ? layer1(&r, header) : layer2(&r, header)
      frames += produced
      at = end
    }
    guard frames > 0 else { return nil }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs)
    }
  }

  // MARK: - Header

  struct Header {
    let layer: Int
    let lsf: Bool
    let crc: Bool
    let bitrate: Int
    let sampleRate: Int
    let length: Int
    let mode: Int
    let modeExtension: Int

    var channels: Int { mode == 3 ? 1 : 2 }

    private static let bitrates: [[Int]] = [
      [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
      [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
      [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
      [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    ]

    init?(_ b: [UInt8], _ i: Int) {
      guard b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
      let version = Int((b[i + 1] >> 3) & 3)
      let layer = 4 - Int((b[i + 1] >> 1) & 3)
      let bitrateIndex = Int(b[i + 2] >> 4)
      let rateIndex = Int((b[i + 2] >> 2) & 3)
      guard version != 1, layer == 1 || layer == 2, bitrateIndex > 0, bitrateIndex < 15, rateIndex < 3 else { return nil }
      self.layer = layer
      lsf = version != 3
      crc = b[i + 1] & 1 == 0
      let table = lsf ? (layer == 1 ? 2 : 3) : layer - 1
      bitrate = Self.bitrates[table][bitrateIndex] * 1000
      sampleRate = [44100, 48000, 32000][rateIndex] >> (version == 3 ? 0 : (version == 2 ? 1 : 2))
      let padding = Int((b[i + 2] >> 1) & 1)
      length = layer == 1 ? (12 * bitrate / sampleRate + padding) * 4 : 144 * bitrate / sampleRate + padding
      mode = Int(b[i + 3] >> 6)
      modeExtension = Int((b[i + 3] >> 4) & 3)
    }
  }

  // MARK: - Layer I

  private func layer1(_ r: inout AudioBits, _ h: Header) -> Int {
    let nch = h.channels
    let bound = h.mode == 1 ? (h.modeExtension + 1) * 4 : 32
    var allocation = [[Int]](repeating: [Int](repeating: 0, count: 32), count: 2)
    for sb in 0..<32 {
      if sb < bound {
        for ch in 0..<nch { allocation[ch][sb] = r.read(4) }
      } else {
        let a = r.read(4)
        for ch in 0..<nch { allocation[ch][sb] = a }
      }
    }
    var scale = [[Float]](repeating: [Float](repeating: 0, count: 32), count: 2)
    for sb in 0..<32 {
      for ch in 0..<nch where allocation[ch][sb] != 0 { scale[ch][sb] = Self.scaleFactors[min(r.read(6), 62)] }
    }
    for s in 0..<12 {
      for sb in 0..<32 {
        if sb < bound {
          for ch in 0..<nch {
            granule[ch][sb] = sample1(&r, allocation[ch][sb]) * scale[ch][sb]
          }
        } else {
          let value = sample1(&r, allocation[0][sb])
          for ch in 0..<nch { granule[ch][sb] = value * scale[ch][sb] }
        }
      }
      guard !r.overrun else { return s * 32 }
      synthesize(nch, count: 1)
    }
    return 384
  }

  @inline(__always)
  private func sample1(_ r: inout AudioBits, _ allocation: Int) -> Float {
    guard allocation > 0, allocation < 15 else { return 0 }
    let bits = allocation + 1
    let levels = (1 << bits) - 1
    return Float(2 * r.read(bits) - (levels - 1)) / Float(levels)
  }

  // MARK: - Layer II

  /// Quantisation classes: levels, bits per code (or per group of three), grouped.
  private static let classes: [(levels: Int, bits: Int, grouped: Bool)] = [
    (3, 5, true), (5, 7, true), (7, 3, false), (9, 10, true), (15, 4, false), (31, 5, false), (63, 6, false),
    (127, 7, false), (255, 8, false), (511, 9, false), (1023, 10, false), (2047, 11, false), (4095, 12, false),
    (8191, 13, false), (16383, 14, false), (32767, 15, false), (65535, 16, false),
  ]

  /// One allocation table: per subband, the classes its allocation codes select (code 0: none).
  private typealias Table = [[Int]]

  private static func table(_ rows: [(count: Int, classes: [Int])]) -> Table {
    rows.flatMap { [[Int]](repeating: $0.classes, count: $0.count) }
  }

  private static let fullA = [0, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
  private static let fullB = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16]
  private static let lowFull = [0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
  private static let tableA = table([(3, fullA), (8, fullB), (12, [0, 1, 2, 3, 4, 5, 16]), (4, [0, 1, 16])])
  private static let tableB = table([(3, fullA), (8, fullB), (12, [0, 1, 2, 3, 4, 5, 16]), (7, [0, 1, 16])])
  private static let tableC = table([(2, lowFull), (6, [0, 1, 3, 4, 5, 6, 7])])
  private static let tableD = table([(2, lowFull), (10, [0, 1, 3, 4, 5, 6, 7])])
  private static let tableLsf = table([(4, lowFull), (7, [0, 1, 3, 4, 5, 6, 7]), (19, [0, 1, 3])])

  private static func allocationTable(_ h: Header) -> Table {
    if h.lsf { return tableLsf }
    let perChannel = h.bitrate / 1000 / h.channels
    if (h.sampleRate == 48000 && perChannel >= 56) || (perChannel >= 56 && perChannel <= 80) { return tableA }
    if h.sampleRate != 48000, perChannel >= 96 { return tableB }
    if h.sampleRate != 32000, perChannel <= 48 { return tableC }
    return tableD
  }

  private static func bitsFor(_ options: [Int]) -> Int {
    switch options.count {
    case 15: return 4
    case 7: return 3
    default: return 2
    }
  }

  private func layer2(_ r: inout AudioBits, _ h: Header) -> Int {
    let nch = h.channels
    let table = Self.allocationTable(h)
    let limit = table.count
    let bound = h.mode == 1 ? min((h.modeExtension + 1) * 4, limit) : limit
    var allocation = [[Int]](repeating: [Int](repeating: -1, count: 32), count: 2)
    for sb in 0..<limit {
      let bits = Self.bitsFor(table[sb])
      if sb < bound {
        for ch in 0..<nch {
          let code = r.read(bits)
          allocation[ch][sb] = code == 0 ? -1 : table[sb][code - 1]
        }
      } else {
        let code = r.read(bits)
        for ch in 0..<nch { allocation[ch][sb] = code == 0 ? -1 : table[sb][code - 1] }
      }
    }
    var scfsi = [[Int]](repeating: [Int](repeating: 0, count: 32), count: 2)
    for sb in 0..<limit {
      for ch in 0..<nch where allocation[ch][sb] >= 0 { scfsi[ch][sb] = r.read(2) }
    }
    var scale = [[[Float]]](repeating: [[Float]](repeating: [0, 0, 0], count: 32), count: 2)
    for sb in 0..<limit {
      for ch in 0..<nch where allocation[ch][sb] >= 0 {
        func sf() -> Float { Self.scaleFactors[min(r.read(6), 62)] }
        switch scfsi[ch][sb] {
        case 0: scale[ch][sb] = [sf(), sf(), sf()]
        case 1:
          let a = sf(), b = sf()
          scale[ch][sb] = [a, a, b]
        case 2:
          let a = sf()
          scale[ch][sb] = [a, a, a]
        default:
          let a = sf(), b = sf()
          scale[ch][sb] = [a, b, b]
        }
      }
    }
    var triple: [Float] = [0, 0, 0]
    for gr in 0..<12 {
      let part = gr / 4
      for ch in 0..<2 { for i in 0..<96 { granule[ch][i] = 0 } }
      for sb in 0..<limit {
        let shared = sb >= bound
        for ch in 0..<nch {
          let cls = allocation[ch][sb]
          guard cls >= 0 else { continue }
          if !shared || ch == 0 {
            let c = Self.classes[cls]
            if c.grouped {
              var code = r.read(c.bits)
              for k in 0..<3 {
                triple[k] = Float(2 * (code % c.levels) - (c.levels - 1)) / Float(c.levels)
                code /= c.levels
              }
            } else {
              for k in 0..<3 { triple[k] = Float(2 * r.read(c.bits) - (c.levels - 1)) / Float(c.levels) }
            }
          }
          let s = scale[ch][sb][part]
          for k in 0..<3 { granule[ch][k * 32 + sb] = triple[k] * s }
        }
      }
      guard !r.overrun else { return gr * 96 }
      synthesize(nch, count: 3)
    }
    return 1152
  }

  // MARK: - Synthesis

  /// Runs [count] synthesis steps over the granule and appends interleaved samples.
  private func synthesize(_ nch: Int, count: Int) {
    let start = pcm.count
    pcm.append(contentsOf: repeatElement(0, count: 32 * count * channels))
    for k in 0..<count {
      for ch in 0..<channels {
        let sourceChannel = min(ch, nch - 1)
        granule[sourceChannel].withUnsafeBufferPointer { g in
          pcm.withUnsafeMutableBufferPointer { out in
            synthesis[ch].run(g.baseAddress! + k * 32, out.baseAddress! + start + k * 32 * channels + ch, stride: channels)
          }
        }
      }
    }
  }

  /// 2 × 2^(−i/3): the scale factors of Table B.1.
  private static let scaleFactors: [Float] = (0..<63).map { Float(2.0 * pow(2.0, -Double($0) / 3.0)) }

  /// One channel's polyphase synthesis filter bank.
  private struct Synthesis {
    private var v = [Float](repeating: 0, count: 1024)
    private var vector = [Float](repeating: 0, count: 64)

    mutating func run(_ subbands: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>, stride: Int) {
      // V shifts by 64; the new 64 values are N · S.
      v.withUnsafeMutableBufferPointer { p in
        let base = p.baseAddress!
        (base + 64).update(from: base, count: 960)
      }
      Synthesis.matrix.withUnsafeBufferPointer { n in
        vector.withUnsafeMutableBufferPointer { vec in
          vDSP_mmul(n.baseAddress!, 1, subbands, 1, vec.baseAddress!, 1, 64, 1, 32)
        }
      }
      for i in 0..<64 { v[i] = vector[i] }
      Synthesis.window.withUnsafeBufferPointer { d in
        v.withUnsafeBufferPointer { vv in
          for j in 0..<32 {
            var sum: Float = 0
            for i in 0..<8 {
              sum += vv[i * 128 + j] * d[i * 64 + j]
              sum += vv[i * 128 + 96 + j] * d[i * 64 + 32 + j]
            }
            out[j * stride] = sum
          }
        }
      }
    }

    /// N[i][k] = cos((16 + i)(2k + 1)π / 64), row-major 64 × 32.
    static let matrix: [Float] = (0..<64).flatMap { i in
      (0..<32).map { k in Float(cos(Double((16 + i) * (2 * k + 1)) * Double.pi / 64)) }
    }

    /// The synthesis window D[0…511] (Table B.3): the prototype's samples × 65536 for 0…256,
    /// symmetric about 256, with the sign of every other block of 64 flipped.
    static let window: [Float] = {
      let prototype: [Int] = [
        0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3, -3, -4, -4, -5, -5, -6, -7, -7, -8, -9, -10, -11, -13, -14, -16,
        -17, -19, -21, -24, -26, -29, -31, -35, -38, -41, -45, -49, -53, -58, -63, -68, -73, -79, -85, -91, -97, -104,
        -111, -117, -125, -132, -139, -147, -154, -161, -169, -176, -183, -190, -196, -202, -208, -213, -218, -222,
        -225, -227, -228, -228, -227, -224, -221, -215, -208, -200, -189, -177, -163, -146, -127, -106, -83, -57, -29,
        2, 36, 72, 111, 153, 197, 244, 294, 347, 401, 459, 519, 581, 645, 711, 779, 848, 919, 991, 1064, 1137, 1210,
        1283, 1356, 1428, 1498, 1567, 1634, 1698, 1759, 1817, 1870, 1919, 1962, 2001, 2032, 2057, 2075, 2085, 2087,
        2080, 2063, 2037, 2000, 1952, 1893, 1822, 1739, 1644, 1535, 1414, 1280, 1131, 970, 794, 605, 402, 185, -45,
        -288, -545, -814, -1095, -1388, -1692, -2006, -2330, -2663, -3004, -3351, -3705, -4063, -4425, -4788, -5153,
        -5517, -5879, -6237, -6589, -6935, -7271, -7597, -7910, -8209, -8491, -8755, -8998, -9219, -9416, -9585, -9727,
        -9838, -9916, -9959, -9966, -9935, -9863, -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134, -6574,
        -5959, -5288, -4561, -3776, -2935, -2037, -1082, -70, 998, 2122, 3300, 4533, 5818, 7154, 8540, 9975, 11455,
        12980, 14548, 16155, 17799, 19478, 21189, 22929, 24694, 26482, 28289, 30112, 31947, 33791, 35640, 37489, 39336,
        41176, 43006, 44821, 46617, 48390, 50137, 51853, 53534, 55178, 56778, 58333, 59838, 61289, 62684, 64019, 65290,
        66494, 67629, 68692, 69679, 70590, 71420, 72169, 72835, 73415, 73908, 74313, 74630, 74856, 74992, 75038,
      ]
      return (0..<512).map { i in
        let value = Float(prototype[i <= 256 ? i : 512 - i]) / 65536
        return (i / 64) & 1 == 1 ? -value : value
      }
    }()
  }
}

/// Big-endian bit reads over a byte array range (zeros past the end).
struct AudioBits {
  private let bytes: [UInt8]
  private let end: Int
  private(set) var position: Int

  init(_ bytes: [UInt8], from: Int, to: Int) {
    self.bytes = bytes
    end = min(to, bytes.count) * 8
    position = from * 8
  }

  var overrun: Bool { position > end }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n {
      let byte = position >> 3
      let bit = byte < bytes.count && position < end ? Int(bytes[byte] >> (7 - UInt8(position & 7))) & 1 : 0
      v = v << 1 | bit
      position += 1
    }
    return v
  }
}
