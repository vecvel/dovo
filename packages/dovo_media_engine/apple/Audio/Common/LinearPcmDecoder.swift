import CoreMedia
import Foundation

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
