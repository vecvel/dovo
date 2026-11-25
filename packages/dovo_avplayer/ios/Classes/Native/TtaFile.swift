// TTA lossless audio (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): the .tta file reader and
// Dovo's own decoder, written from the format's published description.
//
// File: "TTA1", format (1 plain, 2 password-protected), channels, bits, sample rate, sample count
// and a CRC (22 bytes), then one 32-bit size per frame plus a CRC (the seek table), then the frames.
// A frame holds rate × 256 / 245 samples per channel (the last one the remainder), followed by a
// CRC32.
//
// Decoding, per sample and channel: an adaptive Rice code (two parameters that follow running sums;
// a zero unary prefix uses the first, anything longer the second on top of the first's range), a
// zigzag sign fold, an 8-tap sign-sign adaptive filter, and a fixed first-order predictor
// (x·(2^k − 1) / 2^k, k = 4 for 8-bit and 5 above). Channels are coded as differences: the last one
// carries the mean, the others are undone from the last backwards. Every frame starts from fresh
// state, so any frame decodes alone and seeking needs no pre-roll.
//
// Password-protected files need the password, which a player never has: they stay with libmpv.

import CoreMedia
import Foundation

/// A TTA1 header.
struct TtaHeader {
  let format: Int
  let channels: Int
  let bits: Int
  let sampleRate: Int
  /// Samples per channel in the whole stream (0: unknown).
  let samples: Int

  init?(_ b: [UInt8]) {
    guard b.count >= 18, b[0] == 0x54, b[1] == 0x54, b[2] == 0x41, b[3] == 0x31 else { return nil }
    format = Bytes.u16le(b, 4)
    channels = Bytes.u16le(b, 6)
    bits = Bytes.u16le(b, 8)
    sampleRate = Bytes.u32le(b, 10)
    samples = Bytes.u32le(b, 14)
    guard format == 1 || format == 2, channels > 0, channels <= 16, bits >= 8, bits <= 32,
          sampleRate > 0, sampleRate <= 1_000_000 else { return nil }
  }

  init(channels: Int, bits: Int, sampleRate: Int, samples: Int) {
    format = 1
    self.channels = channels
    self.bits = bits
    self.sampleRate = sampleRate
    self.samples = samples
  }

  /// Samples per channel in one frame.
  var frameLength: Int { sampleRate * 256 / 245 }

  var data: Data {
    var d = Data("TTA1".utf8)
    func le(_ v: Int, _ n: Int) { for k in 0..<n { d.append(UInt8(truncatingIfNeeded: v >> (8 * k))) } }
    le(format, 2); le(channels, 2); le(bits, 2); le(sampleRate, 4); le(samples, 4); le(0, 4)
    return d
  }
}

final class TtaFileDemuxer: RawAudioDemuxer {
  private let indexed: IndexedAudioDemuxer
  var track: MediaTrack { indexed.track }
  var durationNs: Int64 { indexed.durationNs }

  static func matches(_ head: [UInt8]) -> Bool { TtaHeader(head) != nil }

  init?(input: RawAudioInput) {
    let source = input.source
    guard let raw = source.read(input.start, 22), let header = TtaHeader([UInt8](raw)), header.samples > 0 else { return nil }
    let frameLength = header.frameLength
    guard frameLength > 0 else { return nil }
    let frames = (header.samples + frameLength - 1) / frameLength
    let tableStart = input.start + 22
    guard frames > 0, frames < 1 << 24, let table = source.read(tableStart, frames * 4).map({ [UInt8]($0) }) else { return nil }
    var entries: [IndexedAudioDemuxer.Entry] = []
    entries.reserveCapacity(frames)
    var offset = tableStart + Int64(frames * 4 + 4)
    for k in 0..<frames {
      let size = Bytes.u32le(table, k * 4)
      guard size > 0, offset + Int64(size) <= source.size else { break }
      entries.append(.init(offset: offset, size: size, sample: Int64(k * frameLength)))
      offset += Int64(size)
    }
    guard !entries.isEmpty else { return nil }
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = "A_TTA1"
    t.codecPrivate = Data(raw)
    t.sampleRate = Double(header.sampleRate)
    t.channels = header.channels
    t.bitDepth = header.bits
    let total = min(Int64(header.samples), Int64(entries.count * frameLength))
    indexed = IndexedAudioDemuxer(track: t, source: source, entries: entries, totalSamples: total)
  }

  func seek(toNs ns: Int64) { indexed.seek(toNs: ns) }
  func nextPacket() -> MediaPacket? { indexed.nextPacket() }
}

enum TtaRouting {
  static func audio(_ t: MediaTrack) -> NativeFormats.Audio? {
    guard t.codecId == "A_TTA1" else { return nil }
    let header: TtaHeader
    if let config = t.codecPrivate, let parsed = TtaHeader([UInt8](config)) {
      header = parsed
    } else {
      // Matroska stores no header: the track's own fields, length unknown.
      guard t.sampleRate > 0, t.channels > 0, let bits = t.bitDepth else { return nil }
      header = TtaHeader(channels: t.channels, bits: bits, sampleRate: Int(t.sampleRate), samples: 0)
    }
    guard header.format == 1 else { return nil }
    return NativeAudioFormats.decoded { TtaDecoder(header) }
  }
}

final class TtaDecoder: NativeIntegerPcmDecoder {
  let sampleRate: Double
  let channels: Int
  let bitsPerSample: Int
  var outputFormat: CMAudioFormatDescription { output.format }
  private let output: IntegerPcmOutput
  private let bytesPerSample: Int
  private let frameLength: Int
  /// Samples per channel in the stream's last frame (0: every frame is whole, or unknown).
  private let lastLength: Int
  private var lanes: [Lane]

  /// One channel's adaptive state, reset at every frame.
  private struct Lane {
    var previous: Int32 = 0
    var weights = [Int32](repeating: 0, count: 8)
    var steps = [Int32](repeating: 0, count: 8)
    var history = [Int32](repeating: 0, count: 8)
    var lastInput: Int32 = 0
    var k0: Int = 10, k1: Int = 10
    var sum0: UInt32 = 0, sum1: UInt32 = 0
  }

  init?(_ header: TtaHeader) {
    guard header.format == 1, header.bits <= 24 || header.bits == 32,
          let output = IntegerPcmOutput(sampleRate: Double(header.sampleRate),
                                        speakers: IntegerPcmOutput.speakers(min(header.channels, 8)), bits: header.bits),
          header.channels <= 8 else { return nil }
    sampleRate = Double(header.sampleRate)
    channels = header.channels
    bitsPerSample = header.bits
    bytesPerSample = (header.bits + 7) / 8
    frameLength = header.frameLength
    lastLength = header.samples > 0 ? header.samples % header.frameLength : 0
    self.output = output
    lanes = [Lane](repeating: Lane(), count: header.channels)
    guard frameLength > 0 else { return nil }
  }

  func reset() {}

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let samples = decodeSamples(packet) else { return nil }
    return output.sample(samples, ptsNs: ptsNs)
  }

  /// 2^n with the format's saturation (n ≥ 32 stays at 2^31, n = 40 is all ones).
  @inline(__always)
  private static func power(_ n: Int) -> UInt32 {
    n < 32 ? UInt32(1) << UInt32(n) : (n < 40 ? 0x8000_0000 : 0xFFFF_FFFF)
  }

  func decodeSamples(_ packet: Data) -> [Int32]? {
    guard packet.count > 4 else { return nil }
    let shift = [10, 9, 10, 12][bytesPerSample - 1]
    let round = Int32(bitPattern: Self.power(shift - 1))
    let predictorShift: Int64 = bytesPerSample == 1 ? 4 : 5
    let n = channels
    for c in 0..<n {
      lanes[c] = Lane()
      lanes[c].sum0 = Self.power(14)
      lanes[c].sum1 = Self.power(14)
    }
    var out = [Int32](repeating: 0, count: frameLength * n)
    var rows = 0
    let ok: Bool = packet.withUnsafeBytes { raw -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
      // The frame's CRC32 is the last 4 bytes; the codes stop before it.
      let codeBits = (raw.count - 4) * 8
      var bits = NativeLsbBits(base, count: raw.count - 4)
      return lanes.withUnsafeMutableBufferPointer { lanes -> Bool in
        out.withUnsafeMutableBufferPointer { out -> Bool in
          rowLoop: while rows < frameLength {
            let row = rows * n
            for c in 0..<n {
              // Unary prefix: ones up to a zero.
              var unary = 0
              while bits.read(1) == 1 {
                unary += 1
                if bits.position >= codeBits { break rowLoop }
              }
              guard bits.position <= codeBits else { break rowLoop }
              let second = unary > 0
              if second { unary -= 1 }
              let k = second ? lanes[c].k1 : lanes[c].k0
              guard k <= 31, bits.position + k <= codeBits, unary <= Int(Int32.max) >> k else { return false }
              var value = UInt32(truncatingIfNeeded: unary << k) | (k > 0 ? bits.read(k) : 0)
              if second {
                lanes[c].sum1 = lanes[c].sum1 &+ value &- (lanes[c].sum1 >> 4)
                if lanes[c].k1 > 0, lanes[c].sum1 < Self.power(lanes[c].k1 + 4) {
                  lanes[c].k1 -= 1
                } else if lanes[c].sum1 > Self.power(lanes[c].k1 + 5) {
                  lanes[c].k1 += 1
                }
                value = value &+ Self.power(lanes[c].k0)
              }
              lanes[c].sum0 = lanes[c].sum0 &+ value &- (lanes[c].sum0 >> 4)
              if lanes[c].k0 > 0, lanes[c].sum0 < Self.power(lanes[c].k0 + 4) {
                lanes[c].k0 -= 1
              } else if lanes[c].sum0 > Self.power(lanes[c].k0 + 5) {
                lanes[c].k0 += 1
              }
              // Zigzag: odd codes are positive, even ones negative.
              let v = Int32(bitPattern: value)
              var x = (v >> 1) ^ ((v & 1) &- 1)
              x = x &+ 1
              x = Self.filter(&lanes[c], x, shift: shift, round: round)
              // First-order fixed prediction (32-bit samples add the previous sample whole).
              let p = lanes[c].previous
              if bytesPerSample == 4 {
                x = x &+ p
              } else {
                x = x &+ Int32(truncatingIfNeeded: (Int64(p) * ((1 << predictorShift) - 1)) >> predictorShift)
              }
              lanes[c].previous = x
              out[row + c] = x
            }
            if n > 1 {
              // Undo the inter-channel differences: the last carries the mean.
              out[row + n - 1] = out[row + n - 1] &+ out[row + n - 2] / 2
              var i = n - 2
              while i >= 0 {
                out[row + i] = out[row + i + 1] &- out[row + i]
                i -= 1
              }
            }
            rows += 1
            if lastLength > 0, rows == lastLength, (codeBits - bits.position) / 8 == 0 { break }
          }
          return true
        }
      }
    }
    guard ok, rows > 0 else { return nil }
    if rows < frameLength { out.removeLast((frameLength - rows) * n) }
    return out
  }

  /// The 8-tap sign-sign adaptive filter over a lane's last outputs.
  @inline(__always)
  private static func filter(_ l: inout Lane, _ input: Int32, shift: Int, round: Int32) -> Int32 {
    var sum = round
    l.weights.withUnsafeMutableBufferPointer { w in
      l.steps.withUnsafeMutableBufferPointer { d in
        l.history.withUnsafeMutableBufferPointer { h in
          if l.lastInput < 0 {
            for i in 0..<8 { w[i] = w[i] &- d[i] }
          } else if l.lastInput > 0 {
            for i in 0..<8 { w[i] = w[i] &+ d[i] }
          }
          for i in 0..<8 { sum = sum &+ h[i] &* w[i] }
          for i in 0..<4 {
            d[i] = d[i + 1]
            h[i] = h[i + 1]
          }
          d[4] = (h[4] >> 30) | 1
          d[5] = ((h[5] >> 30) | 2) & ~1
          d[6] = ((h[6] >> 30) | 2) & ~1
          d[7] = ((h[7] >> 30) | 4) & ~3
        }
      }
    }
    l.lastInput = input
    let out = input &+ (sum >> Int32(shift))
    l.history.withUnsafeMutableBufferPointer { h in
      h[4] = 0 &- h[5]
      h[5] = 0 &- h[6]
      h[6] = out &- h[7]
      h[7] = out
      h[5] = h[5] &+ h[6]
      h[4] = h[4] &+ h[5]
    }
    return out
  }
}
