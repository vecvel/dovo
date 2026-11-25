// Integer PCM out of Dovo's lossless and integer-defined decoders (docs/v1.2/player/NATIVE_ENGINE.md,
// audio formats): Monkey's Audio, WavPack, TTA, DSD's DST layer and the AMR speech codecs produce
// whole-number samples; they hand them over here once per packet, and the player gets the same
// interleaved Float32 buffers as from every other decoder. The Mac harness reads the integers
// themselves, so lossless output is compared bit for bit.

import CoreMedia
import Foundation

/// A decoder whose samples are integers (or, for float formats, Float bit patterns).
protocol NativeIntegerPcmDecoder: NativePcmDecoder {
  /// Significant bits of a sample (8–32); 32 with [isFloat] for Float bit patterns.
  var bitsPerSample: Int { get }
  var isFloat: Bool { get }
  /// One packet's samples, interleaved and right-justified (Float bit patterns when [isFloat]), or
  /// nil when the packet decodes to nothing.
  func decodeSamples(_ packet: Data) -> [Int32]?
}

extension NativeIntegerPcmDecoder {
  var isFloat: Bool { false }
}

/// Turns interleaved integer samples into the player's Float32 sample buffers.
final class IntegerPcmOutput {
  let format: CMAudioFormatDescription
  let channels: Int
  private let scale: Float
  private let isFloat: Bool
  private var floats: [Float] = []

  init?(sampleRate: Double, speakers: [NativeSpeaker], bits: Int, isFloat: Bool = false) {
    guard bits >= 1, bits <= 32, let format = NativePcm.format(rate: sampleRate, speakers: speakers) else { return nil }
    self.format = format
    channels = speakers.count
    scale = 1 / Float(UInt64(1) << UInt64(bits - 1))
    self.isFloat = isFloat
  }

  func sample(_ samples: [Int32], ptsNs: Int64) -> CMSampleBuffer? {
    let frames = samples.count / channels
    guard frames > 0 else { return nil }
    let count = frames * channels
    if floats.count < count { floats = [Float](repeating: 0, count: count) }
    let s = scale
    samples.withUnsafeBufferPointer { src in
      floats.withUnsafeMutableBufferPointer { dst in
        if isFloat {
          for i in 0..<count { dst[i] = Float(bitPattern: UInt32(bitPattern: src[i])) }
        } else {
          for i in 0..<count { dst[i] = Float(src[i]) * s }
        }
      }
    }
    return floats.withUnsafeBufferPointer {
      NativePcm.sample(UnsafeBufferPointer(rebasing: $0[0..<count]), frames: frames, format: format, ptsNs: ptsNs)
    }
  }

  /// The WAVE channel order for [count] channels (a speaker mask picks others when a format has one).
  static func speakers(_ count: Int) -> [NativeSpeaker] { LinearPcmDecoder.speakers(count) }

  /// The speakers of a WAVEFORMATEXTENSIBLE channel mask, in mask order.
  static func speakers(mask: Int, count: Int) -> [NativeSpeaker] {
    let order: [NativeSpeaker] = [
      .left, .right, .center, .lfe, .rearSurroundLeft, .rearSurroundRight, .leftCenter, .rightCenter,
      .centerSurround, .leftSurroundDirect, .rightSurroundDirect, .topCenterSurround, .verticalHeightLeft,
      .verticalHeightCenter, .verticalHeightRight, .topBackLeft, .topBackCenter, .topBackRight,
    ]
    var out: [NativeSpeaker] = []
    for bit in 0..<order.count where mask & (1 << bit) != 0 { out.append(order[bit]) }
    // A 5.1 / 4.0 "back" pair with no side pair is the surround pair.
    if !out.contains(.leftSurroundDirect) {
      out = out.map { $0 == .rearSurroundLeft ? .leftSurround : ($0 == .rearSurroundRight ? .rightSurround : $0) }
    }
    guard out.count == count else { return speakers(count) }
    return out
  }
}
