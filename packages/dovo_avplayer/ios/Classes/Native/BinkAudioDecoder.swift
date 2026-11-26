// OWNER: NAT-09
//
// Bink audio (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): a transform codec
// in Bink and Smacker files. Each packet (after a 32-bit sample count) holds blocks aligned to 32
// bits; a block codes, per channel, two float DC/Nyquist values, a quantizer per critical band and
// runs of coefficients of a given bit width with signs, then an inverse transform of 512, 1024 or
// 2048 points: a real FFT over the interleaved channels (the "RDFT" variant) or a DCT-III per
// channel (the "DCT" variant, up to two channels per block). Consecutive blocks cross-fade over a
// sixteenth of the block. Bits are read LSB first. Float output, so checks use PSNR.

import Accelerate
import CoreMedia
import Foundation

final class BinkAudioDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels: Int
  let outputFormat: CMAudioFormatDescription

  private let dct: Bool
  private let rawFloats: Bool
  private let secondGeneration: Bool
  /// Channels coded per transform (1 for the interleaved variant).
  private let coded: Int
  private let frameLength: Int
  private let overlap: Int
  private var bands: [Int] = []
  private var quantizers: [Float] = []
  private var previous: [[Float]]
  private var first = true
  private let log2Length: Int
  private let fftSetup: FFTSetup?
  private let dctSetup: vDSP_DFT_Setup?
  private let scale: Float

  /// [version]: the Bink file revision letter (b reads its floats raw); bit 7 marks a second
  /// generation file.
  init?(sampleRate: Double, channels: Int, dct: Bool, version: Int) {
    guard sampleRate > 0, channels >= 1, channels <= (dct ? 6 : 2),
          let format = NativePcm.format(rate: sampleRate, speakers: LinearPcmDecoder.speakers(channels)) else { return nil }
    self.sampleRate = sampleRate
    self.channels = channels
    self.dct = dct
    outputFormat = format
    rawFloats = version & 0x7F == 0x62
    secondGeneration = version & 0x80 != 0
    var rate = Int(sampleRate)
    var bits = rate < 22050 ? 9 : (rate < 44100 ? 10 : 11)
    if !dct {
      // The interleaved variant transforms all channels at once (revision b excepted).
      if !rawFloats { bits += channels == 2 ? 1 : 0 }
      rate *= channels
      coded = 1
    } else {
      coded = channels
    }
    log2Length = bits
    frameLength = 1 << log2Length
    overlap = frameLength / 16
    let half = (rate + 1) / 2
    let root: Float = dct ? Float(frameLength) / (Float(frameLength).squareRoot() * 32768)
                          : 2 / (Float(frameLength).squareRoot() * 32768)
    quantizers = (0..<96).map { expf(Float($0) * 0.15289164787221953823) * root }
    var count = 1
    while count < 25, half > WmaTables.criticalFreqs[count - 1] { count += 1 }
    bands = [2]
    for i in 1..<count { bands.append((WmaTables.criticalFreqs[i - 1] * frameLength / half) & ~1) }
    bands.append(frameLength)
    previous = Array(repeating: [Float](repeating: 0, count: overlap), count: max(coded, 1))
    rootScale = root
    if dct {
      fftSetup = nil
      dctSetup = vDSP_DCT_CreateSetup(nil, vDSP_Length(frameLength), .III)
      scale = 2 / Float(frameLength)
    } else {
      fftSetup = vDSP_create_fftsetup(vDSP_Length(log2Length), FFTRadix(kFFTRadix2))
      dctSetup = nil
      scale = 0.5
    }
  }

  private let rootScale: Float

  deinit {
    if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
    if let dctSetup { vDSP_DFT_DestroySetup(dctSetup) }
  }

  func reset() {
    first = true
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    let b = [UInt8](packet)
    guard b.count >= 4 else { return nil }
    var r = LsbBitReader(b, start: 4)
    var out: [Float] = []
    let perBlock = frameLength - overlap
    while r.bitsLeft > 0 {
      var block = [[Float]](repeating: [Float](repeating: 0, count: frameLength), count: max(coded, 1))
      var offset = 0
      while offset < max(coded, 1) {
        let n = min(2, max(coded, 1) - offset)
        guard decodeBlock(&r, &block, n, offset) else { return finish(out, ptsNs) }
        offset += 2
        // Blocks are aligned to 32 bits.
        let pad = (-(r.position - 32)) & 31
        _ = r.read(pad)
      }
      if dct {
        for i in 0..<perBlock { for c in 0..<coded { out.append(block[c][i]) } }
      } else {
        out.append(contentsOf: block[0][0..<perBlock])
      }
    }
    return finish(out, ptsNs)
  }

  private func finish(_ out: [Float], _ ptsNs: Int64) -> CMSampleBuffer? {
    let frames = out.count / channels
    guard frames > 0 else { return nil }
    return out.withUnsafeBufferPointer { NativePcm.sample(UnsafeBufferPointer(rebasing: $0[0..<(frames * channels)]), frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// The 29-bit float of older files: 5-bit exponent, 23-bit mantissa, sign.
  private func readFloat(_ r: inout LsbBitReader) -> Float {
    if rawFloats { return Float(bitPattern: UInt32(truncatingIfNeeded: r.read(32))) }
    let power = r.read(5)
    var f = ldexpf(Float(r.read(23)), Int32(power - 23))
    if r.bit() == 1 { f = -f }
    return f
  }

  private static let runLengths = [2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 32, 64]

  private func decodeBlock(_ r: inout LsbBitReader, _ out: inout [[Float]], _ count: Int, _ offset: Int) -> Bool {
    if dct { _ = r.read(2) }
    let quantBits = secondGeneration ? 7 : 8
    var coefficients = [Float](repeating: 0, count: frameLength + 2)
    for ch in 0..<count {
      guard r.bitsLeft >= (rawFloats ? 64 : 58) else { return false }
      coefficients[0] = readFloat(&r) * rootScale
      coefficients[1] = readFloat(&r) * rootScale
      guard r.bitsLeft >= (bands.count - 1) * quantBits else { return false }
      var q: [Float] = []
      for _ in 0..<(bands.count - 1) { q.append(quantizers[min(r.read(quantBits), 95)]) }
      var band = 0
      var quant = q[0]
      var i = 2
      while i < frameLength {
        var j: Int
        if rawFloats {
          j = i + 16
        } else if r.bit() == 1 {
          j = i + Self.runLengths[r.read(4)] * 8
        } else {
          j = i + 8
        }
        j = min(j, frameLength)
        let width = r.read(4)
        if width == 0 {
          for k in i..<j { coefficients[k] = 0 }
          i = j
          while bands[band] < i { quant = q[min(band, q.count - 1)]; band += 1 }
        } else if secondGeneration {
          var values = [Int](repeating: 0, count: j - i)
          for k in 0..<(j - i) { values[k] = r.read(width) }
          while i < j {
            if bands[band] == i { quant = q[min(band, q.count - 1)]; band += 1 }
            let v = values[i - (j - values.count)]
            coefficients[i] = v > 0 ? (r.bit() == 1 ? -quant : quant) * Float(v) : 0
            i += 1
          }
        } else {
          while i < j {
            if bands[band] == i { quant = q[min(band, q.count - 1)]; band += 1 }
            let v = r.read(width)
            coefficients[i] = v != 0 ? (r.bit() == 1 ? -quant : quant) * Float(v) : 0
            i += 1
          }
        }
        if r.overrun { return false }
      }
      transform(&coefficients, into: &out[ch + offset])
    }
    // Cross-fade the start with the end of the previous block.
    for ch in 0..<count {
      let c = ch + offset
      let total = Float(overlap * count)
      if !first {
        for i in 0..<overlap {
          let j = Float(ch + i * count)
          out[c][i] = (previous[c][i] * (total - j) + out[c][i] * j) / total
        }
      }
      previous[c] = Array(out[c][(frameLength - overlap)..<frameLength])
    }
    first = false
    return true
  }

  private func transform(_ x: inout [Float], into out: inout [Float]) {
    let n = frameLength
    if dct, let dctSetup {
      x[0] *= 2
      var input = Array(x[0..<n])
      // The library's type-III transform halves the DC term itself.
      vDSP_DCT_Execute(dctSetup, &input, &out)
      var s = scale
      vDSP_vsmul(out, 1, &s, &out, 1, vDSP_Length(n))
      return
    }
    guard let fftSetup else { return }
    // The spectrum: DC and Nyquist in the first pair, then (re, im) per bin.
    var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
    real[0] = x[0]
    imag[0] = x[1]
    for k in 1..<(n / 2) {
      real[k] = x[2 * k]
      imag[k] = -x[2 * k + 1]
    }
    real.withUnsafeMutableBufferPointer { re in
      imag.withUnsafeMutableBufferPointer { im in
        var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
        vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(log2Length), FFTDirection(kFFTDirection_Inverse))
        out.withUnsafeMutableBufferPointer { o in
          o.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { c in
            vDSP_ztoc(&split, 1, c, 2, vDSP_Length(n / 2))
          }
        }
      }
    }
    var s = scale
    vDSP_vsmul(out, 1, &s, &out, 1, vDSP_Length(n))
  }
}
