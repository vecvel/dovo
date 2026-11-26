// Monkey's Audio decoding (docs/v1.2/player/NATIVE_ENGINE.md, audio formats): Dovo's own decoder for
// the packets ApeFile.swift reads. ApeEntropy.swift turns a frame's bits into residuals,
// ApePrediction.swift turns residuals into samples.
//
// A frame starts with a CRC (whose top bit, from 3.83, announces a flags word: silence on one or both
// channels, or a mono signal stored once for both). Streams from 3.93 are decoded in runs of 4608
// blocks: residuals, the adaptive stages, then the predictor. A run that needs bytes past the end of
// a cut or damaged frame is dropped with the rest of the frame; the runs before it are kept. Older
// streams decode whole frames at once. Stereo is coded as mid and side (left = side − mid / 2,
// right = left + mid). Every frame starts from fresh state, so frames decode independently.
//
// Samples come out interleaved as 8, 16 or 24-bit integers.

import CoreMedia
import Foundation

final class ApeDecoder: NativeIntegerPcmDecoder {
  /// Blocks decoded per run (3.93+).
  static let run = 4608
  /// The most blocks a frame may claim (encoders use up to 73728 × 16).
  static let maxBlocks = 1 << 21

  let sampleRate: Double
  let channels: Int
  let bitsPerSample: Int
  var outputFormat: CMAudioFormatDescription { output.format }
  private let output: IntegerPcmOutput
  private let version: Int
  private let level: Int
  private let bytes = ApeFrameBytes()
  /// Each channel's adaptive stages, in decoding order (3.93+).
  private let stages: [[ApeAdaptiveStage]]
  /// Four lanes of `laneCapacity` values: the two channels, and their copies while 24-bit stereo is
  /// decoded both ways.
  private var lanes: UnsafeMutablePointer<Int32>
  private var laneCapacity: Int
  /// Weights of the pre-3.93 long filters.
  private let scratch = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
  /// 3.95+ stereo prediction width: 0 32-bit, 1 64-bit, −1 not known yet (24-bit streams).
  private var width: Int

  init?(_ info: ApeStreamInfo) {
    guard info.isDecodable,
          let output = IntegerPcmOutput(sampleRate: Double(info.sampleRate),
                                        speakers: IntegerPcmOutput.speakers(info.channels), bits: info.bits) else {
      return nil
    }
    self.output = output
    sampleRate = Double(info.sampleRate)
    channels = info.channels
    bitsPerSample = info.bits
    version = info.version
    level = info.level
    let plan = info.version >= 3930 ? ApeTables.filterStages[info.level / 1000 - 1] : []
    stages = (0..<2).map { _ in
      plan.map { ApeAdaptiveStage(order: $0.order, shift: $0.shift, fixedSteps: info.version < 3980) }
    }
    width = info.bits == 24 ? -1 : 0
    laneCapacity = Self.run
    lanes = .allocate(capacity: laneCapacity * 4)
  }

  deinit {
    lanes.deallocate()
    scratch.deallocate()
  }

  func reset() {}

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let samples = decodeSamples(packet) else { return nil }
    return output.sample(samples, ptsNs: ptsNs)
  }

  func decodeSamples(_ packet: Data) -> [Int32]? {
    guard packet.count >= 8 else { return nil }
    let frame: (blocks: Int, bit: Int)? = packet.withUnsafeBytes { raw in
      let blocks = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)))
      let bit = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
      guard blocks > 0, blocks <= Self.maxBlocks, version >= 3930 || blocks <= 73728 else { return nil }
      // Streams before 3.95 may read two bytes past their last word.
      bytes.load(UnsafeRawBufferPointer(rebasing: raw[8...]), tail: version < 3950 ? 2 : 0)
      return (blocks, bit)
    }
    guard let frame else { return nil }
    return decodeFrame(blocks: frame.blocks, firstBit: frame.bit)
  }

  private func word(at byte: Int) -> UInt32 {
    UInt32(bigEndian: UnsafeRawPointer(bytes.base + byte).loadUnaligned(as: UInt32.self))
  }

  private func decodeFrame(blocks: Int, firstBit: Int) -> [Int32]? {
    // The frame header: CRC, the optional flags word, then the coder.
    var flags: UInt32 = 0
    var entropy: ApeEntropy
    if version >= 3900 {
      guard firstBit % 8 == 0, firstBit <= 24 else { return nil }
      var at = firstBit / 8
      guard bytes.count - at >= 6 else { return nil }
      let crc = word(at: at)
      at += 4
      if crc & 0x8000_0000 != 0 {
        guard bytes.count - at >= 6 else { return nil }
        flags = word(at: at)
        at += 4
      }
      // The coder's first byte carries nothing.
      var range = ApeRangeReader(bytes, at: at + 1)
      range.begin()
      entropy = ApeEntropy(version: version, bits: ApeBitReader(bytes, bit: 0), range: range)
    } else {
      var bits = ApeBitReader(bytes, bit: firstBit)
      let crc = bits.read(32)
      if version > 3820, crc & 0x8000_0000 != 0 { flags = bits.read(32) }
      entropy = ApeEntropy(version: version, bits: bits, range: ApeRangeReader(bytes, at: 0))
    }

    var out = [Int32](repeating: 0, count: blocks * channels)
    let mono = channels == 1 || flags & 4 != 0
    // Silence: flag 1 or 2 on a mono frame, both on a stereo one.
    if mono ? flags & 3 != 0 : flags & 3 == 3 { return out }

    let run = version >= 3930 ? Self.run : blocks
    if run > laneCapacity {
      lanes.deallocate()
      laneCapacity = run
      lanes = .allocate(capacity: laneCapacity * 4)
    }
    let a = lanes, b = lanes + laneCapacity
    let a2 = lanes + 2 * laneCapacity, b2 = lanes + 3 * laneCapacity
    for lane in stages { for s in lane { s.reset() } }
    var predictor = ApeModernPredictor()
    let modern = version >= 3930
    var done = 0
    out.withUnsafeMutableBufferPointer { o in
      while done < blocks {
        let n = min(run, blocks - done)
        if version >= 3900 {
          entropy.decodeRange(a, mono ? nil : b, n)
        } else {
          entropy.decodeRice(a, mono ? nil : b, n)
        }
        if entropy.failed { break }
        if !modern {
          ApeOldPrediction.frame(a, mono ? nil : b, n, level: level, version: version, scratch: scratch)
        } else {
          for s in stages[0] { s.run(a, n) }
          if !mono { for s in stages[1] { s.run(b, n) } }
          if version < 3950 {
            if mono { predictor.mono393(a, n) } else { predictor.stereo393(a, b, n) }
          } else if mono {
            predictor.mono395(a, n)
          } else if width >= 0 {
            _ = predictor.stereo395(a, b, n, wide: width == 1, check: false)
          } else {
            // Not known yet: decode both ways; samples leaving 24 bits rule one out.
            a2.update(from: a, count: n)
            b2.update(from: b, count: n)
            var wide = predictor
            if !predictor.stereo395(a, b, n, wide: false, check: true) { width = 1 }
            if !wide.stereo395(a2, b2, n, wide: true, check: true) { width = 0 }
            if width == 1 {
              a.update(from: a2, count: n)
              b.update(from: b2, count: n)
              predictor = wide
            }
          }
        }
        store(a, mono ? nil : b, n, into: o.baseAddress! + done * channels)
        done += n
      }
    }
    guard done > 0 else { return nil }
    if done < blocks { out.removeLast((blocks - done) * channels) }
    return out
  }

  /// Interleaves [n] blocks, undoing mid / side, cut to the stream's bit depth.
  private func store(_ a: UnsafeMutablePointer<Int32>, _ b: UnsafeMutablePointer<Int32>?, _ n: Int,
                     into o: UnsafeMutablePointer<Int32>) {
    let cut = Int32(32 - bitsPerSample)
    if let b {
      for i in 0..<n {
        let left = b[i] &- a[i] / 2
        let right = left &+ a[i]
        o[2 * i] = (left &<< cut) &>> cut
        o[2 * i + 1] = (right &<< cut) &>> cut
      }
    } else if channels == 2 {
      for i in 0..<n {
        let v = (a[i] &<< cut) &>> cut
        o[2 * i] = v
        o[2 * i + 1] = v
      }
    } else {
      for i in 0..<n { o[i] = (a[i] &<< cut) &>> cut }
    }
  }
}
