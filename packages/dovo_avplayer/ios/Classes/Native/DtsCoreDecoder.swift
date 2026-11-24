// OWNER: NAT-05
//
// Dovo's own DTS core decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a), written from ETSI TS
// 102 114 V1.6.1: the primary audio coding header (§5.4.3), side information (§5.5), audio data
// (§5.6) and the Annex C algorithms (block code, inverse ADPCM, joint subbands, sum/difference,
// the 32-band QMF and LFE interpolation). Up to 5.1 channels at the core's rate; a DTS-HD stream
// plays as its core. Tables come from DtsTables.swift.

import CoreMedia
import Foundation

/// A DTS prefix code, decoded with one 16-bit peek and a walk down a flat binary tree.
struct DtsHuffman {
  /// Two slots per node: > 0 the next node, < 0 a leaf (−(index into values) − 1), 0 unused.
  private var child: [Int32] = [0, 0]
  private var values: [Int32] = []

  init(_ entries: [(value: Int32, length: Int, code: UInt32)]) {
    for e in entries {
      values.append(e.value)
      var node = 0
      for i in stride(from: e.length - 1, through: 0, by: -1) {
        let slot = node * 2 + Int(e.code >> UInt32(i) & 1)
        if i == 0 {
          child[slot] = -Int32(values.count)
        } else {
          if child[slot] == 0 {
            child += [0, 0]
            child[slot] = Int32(child.count / 2 - 1)
          }
          node = Int(child[slot])
        }
      }
    }
  }

  /// The next value (0 on a code the book does not hold).
  @inline(__always)
  func decode(_ b: inout NativeBits) -> Int32 {
    let bits = b.peek(16)
    var node = 0
    for used in 1...16 {
      let c = child[node * 2 + Int(bits >> UInt32(16 - used) & 1)]
      if c < 0 {
        b.skip(used)
        return values[Int(-c - 1)]
      }
      guard c > 0 else { break }
      node = Int(c)
    }
    b.skip(16)
    return 0
  }
}

/// The codebooks of ETSI TS 102 114 tables 5-23 to 5-26, built once.
private enum DtsCodebooks {
  static func books(_ names: [String]) -> [DtsHuffman] { names.map { DtsHuffman(DtsTables.huffman[$0] ?? []) } }
  static func lettered(_ letters: String, _ levels: Int) -> [DtsHuffman] { books(letters.map { "\($0)\(levels)" }) }

  static let bitAllocation = lettered("ABCDE", 12)
  static let transient = lettered("ABCD", 4)
  static let scale = books(["SA129", "SB129", "SC129", "SD129", "SE129"])
  /// By ABITS 1–10: the Huffman books (SEL 0…); the next SEL is the block code (ABITS ≤ 7) or
  /// no further encoding.
  static let quant: [[DtsHuffman]] = [
    [], lettered("A", 3), lettered("ABC", 5), lettered("ABC", 7), lettered("ABC", 9), lettered("ABC", 13),
    lettered("ABCDEFG", 17), lettered("ABCDEFG", 25), lettered("ABCDEFG", 33), lettered("ABCDEFG", 65),
    lettered("ABCDEFG", 129),
  ]
  /// Block code levels and code sizes by ABITS 1–7 (D.6).
  static let blockLevels = [0, 3, 5, 7, 9, 13, 17, 25]
  static let blockBits = [0, 7, 10, 12, 13, 15, 17, 19]
  static let adjustment: [Float] = [1, 1.125, 1.25, 1.4375]
}

final class DtsCoreDecoder: NativePcmDecoder {
  private(set) var sampleRate: Double
  private(set) var channels: Int
  private(set) var outputFormat: CMAudioFormatDescription
  private var layout: (amode: Int, lfe: Bool)

  private static let bands = 32
  private static let history = 4
  /// Subband samples per band: the ADPCM history, then one subframe (at most 4 × 8).
  private static let bandStride = history + 32
  private static let maxChannels = 5
  /// Output level: the core works in 24-bit sample units.
  private static let outputScale: Float = 1.0 / 8_388_608
  /// The QMF of C.3.6 as printed leaves its output 1 / (128 √2) low.
  private static let qmfScale: Float = outputScale * 128 * Float(2).squareRoot()

  // State carried from frame to frame.
  private var subband: [Float]
  private var qmfX: [[Float]]
  private var qmfZ: [[Float]]
  private var lfeHistory = [Float](repeating: 0, count: 7)
  /// The last decoded frame, interleaved in the core's speaker order, at full scale ±1.
  private(set) var pcm: [Float] = []

  private static let cosMod: [Float] = {
    var c: [Float] = []
    c.reserveCapacity(544)
    for k in 0..<16 { for i in 0..<16 { c.append(Float(cos(Double((2 * i + 1) * (2 * k + 1)) * .pi / 64))) } }
    for k in 0..<16 { for i in 0..<16 { c.append(Float(cos(Double(i * (2 * k + 1)) * .pi / 32))) } }
    for k in 0..<16 { c.append(Float(0.25 / (2 * cos(Double(2 * k + 1) * .pi / 128)))) }
    for k in 0..<16 { c.append(Float(-0.25 / (2 * sin(Double(2 * k + 1) * .pi / 128)))) }
    return c
  }()

  /// A decoder for a stream of [channels] at [sampleRate] (a container's values); the first frame
  /// confirms the layout.
  init?(sampleRate: Double, channels: Int) {
    let guess = channels >= 6 ? (9, true) : channels == 5 ? (9, false) : channels == 1 ? (0, false) : (2, false)
    guard let speakers = DtsCoreHeader.speakers(amode: guess.0, lfe: guess.1),
          let format = NativePcm.format(rate: sampleRate, speakers: speakers) else { return nil }
    self.sampleRate = sampleRate
    self.channels = speakers.count
    outputFormat = format
    layout = (guess.0, guess.1)
    subband = [Float](repeating: 0, count: Self.maxChannels * Self.bands * Self.bandStride)
    qmfX = [[Float]](repeating: [Float](repeating: 0, count: 512), count: Self.maxChannels)
    qmfZ = [[Float]](repeating: [Float](repeating: 0, count: 64), count: Self.maxChannels)
  }

  func reset() {
    for i in subband.indices { subband[i] = 0 }
    for c in 0..<Self.maxChannels {
      for i in 0..<512 { qmfX[c][i] = 0 }
      for i in 0..<64 { qmfZ[c][i] = 0 }
    }
    for i in lfeHistory.indices { lfeHistory[i] = 0 }
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let (_, frames) = decodeCore(packet) else { return nil }
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// Decodes the core frame at the start of [packet] into [pcm]; its header and frame count.
  func decodeCore(_ packet: Data) -> (header: DtsCoreHeader, frames: Int)? {
    guard let header = DtsCoreHeader.parse(packet), header.frameSize <= packet.count else { return nil }
    configure(header)
    var b = NativeBits([UInt8](packet.prefix(header.frameSize)), bitOffset: header.headerBits)
    guard let frames = decodeFrame(header, &b), frames > 0 else { return nil }
    return (header, frames)
  }

  /// The core's speakers in [pcm] order.
  var speakers: [NativeSpeaker] { DtsCoreHeader.speakers(amode: layout.amode, lfe: layout.lfe) ?? [] }

  private func configure(_ h: DtsCoreHeader) {
    guard h.amode != layout.amode || h.lfe != layout.lfe || Double(h.sampleRate) != sampleRate,
          let speakers = DtsCoreHeader.speakers(amode: h.amode, lfe: h.lfe),
          let format = NativePcm.format(rate: Double(h.sampleRate), speakers: speakers) else { return }
    layout = (h.amode, h.lfe)
    sampleRate = Double(h.sampleRate)
    channels = speakers.count
    outputFormat = format
    reset()
  }

  // MARK: Frame

  /// The frame's coding header (table 5-21), shared by its subframes.
  private struct Coding {
    var subframes = 1
    var channels = 1
    var subbands = [Int](repeating: 2, count: 5)
    var vqStart = [Int](repeating: 1, count: 5)
    var joint = [Int](repeating: 0, count: 5)
    var transientBook = [Int](repeating: 0, count: 5)
    var scaleBook = [Int](repeating: 0, count: 5)
    var bitAllocationBook = [Int](repeating: 0, count: 5)
    /// SEL by channel and ABITS − 1 (10 each).
    var select = [Int](repeating: 0, count: 50)
    var adjust = [Float](repeating: 1, count: 50)
  }

  /// Decodes the frame into [pcm]; the number of frames, or nil on a damaged frame.
  private func decodeFrame(_ h: DtsCoreHeader, _ b: inout NativeBits) -> Int? {
    var c = Coding()
    c.subframes = Int(b.read(4)) + 1
    c.channels = Int(b.read(3)) + 1
    guard c.channels <= Self.maxChannels else { return nil }
    let n = c.channels
    for ch in 0..<n { c.subbands[ch] = min(Int(b.read(5)) + 2, Self.bands) }
    for ch in 0..<n { c.vqStart[ch] = Int(b.read(5)) + 1 }
    for ch in 0..<n { c.joint[ch] = Int(b.read(3)) }
    for ch in 0..<n { c.transientBook[ch] = Int(b.read(2)) }
    for ch in 0..<n { c.scaleBook[ch] = Int(b.read(3)) }
    for ch in 0..<n { c.bitAllocationBook[ch] = Int(b.read(3)) }
    for a in 0..<10 {
      let bits = a == 0 ? 1 : a < 5 ? 2 : 3
      for ch in 0..<n { c.select[ch * 10 + a] = Int(b.read(bits)) }
    }
    for a in 0..<10 {
      let huffmanBooks = a == 0 ? 1 : a < 5 ? 3 : 7
      for ch in 0..<n where c.select[ch * 10 + a] < huffmanBooks {
        c.adjust[ch * 10 + a] = DtsCodebooks.adjustment[Int(b.read(2))]
      }
    }
    if h.crcPresent { b.skip(16) }
    for ch in 0..<n where c.joint[ch] > ch || c.scaleBook[ch] == 7 || c.bitAllocationBook[ch] == 7 { return nil }

    let speakers = layout.lfe ? channels - 1 : channels
    pcm = [Float](repeating: 0, count: h.samples * channels)
    var written = 0
    for _ in 0..<c.subframes {
      guard let frames = decodeSubframe(h, c, &b, offset: written, mainChannels: min(n, speakers)) else { return nil }
      written += frames
      if written >= h.samples { break }
    }
    return written
  }

  // MARK: Subframe

  @inline(__always)
  private func index(_ ch: Int, _ band: Int) -> Int { (ch * Self.bands + band) * Self.bandStride + Self.history }

  /// One subframe (side information, VQ and LFE data, subsubframes) into [pcm] at [offset]
  /// frames; the frames it produced.
  private func decodeSubframe(_ h: DtsCoreHeader, _ c: Coding, _ b: inout NativeBits, offset: Int,
                              mainChannels: Int) -> Int? {
    let n = c.channels
    let subsubframes = Int(b.read(2)) + 1
    b.skip(3) // PSC: partial subsubframes only end termination frames
    let samples = subsubframes * 8

    var prediction = [Int](repeating: 0, count: n * 32)   // ADPCM vector per band, or −1
    for ch in 0..<n { for band in 0..<c.subbands[ch] { prediction[ch * 32 + band] = b.bit() ? 1 : -1 } }
    for ch in 0..<n {
      for band in 0..<c.subbands[ch] where prediction[ch * 32 + band] > 0 {
        prediction[ch * 32 + band] = Int(b.read(12))
      }
    }

    var abits = [Int](repeating: 0, count: n * 32)
    for ch in 0..<n {
      let book = c.bitAllocationBook[ch]
      for band in 0..<min(c.vqStart[ch], c.subbands[ch]) {
        abits[ch * 32 + band] = book < 5 ? Int(DtsCodebooks.bitAllocation[book].decode(&b)) : Int(b.read(book - 1))
        if abits[ch * 32 + band] > 26 { return nil }
      }
    }

    var transient = [Int](repeating: 0, count: n * 32)
    if subsubframes > 1 {
      for ch in 0..<n {
        let book = DtsCodebooks.transient[c.transientBook[ch]]
        for band in 0..<min(c.vqStart[ch], c.subbands[ch]) where abits[ch * 32 + band] > 0 {
          transient[ch * 32 + band] = Int(book.decode(&b))
        }
      }
    }

    var scales = [Float](repeating: 0, count: n * 64) // two per band
    for ch in 0..<n {
      let book = c.scaleBook[ch]
      let table = book == 6 ? DtsTables.scale7 : DtsTables.scale6
      var sum = 0
      func next() -> Float {
        if book < 5 { sum += Int(DtsCodebooks.scale[book].decode(&b)) } else { sum = Int(b.read(book + 1)) }
        return sum >= 0 && sum < table.count ? Float(table[sum]) : 0
      }
      let vq = min(c.vqStart[ch], c.subbands[ch])
      for band in 0..<vq where abits[ch * 32 + band] > 0 {
        scales[ch * 64 + band * 2] = next()
        if transient[ch * 32 + band] > 0 { scales[ch * 64 + band * 2 + 1] = next() }
      }
      for band in vq..<c.subbands[ch] { scales[ch * 64 + band * 2] = next() }
    }

    var jointBook = [Int](repeating: 0, count: n)
    for ch in 0..<n where c.joint[ch] > 0 { jointBook[ch] = Int(b.read(3)) }
    var jointScales = [Float](repeating: 0, count: n * 32)
    for ch in 0..<n where c.joint[ch] > 0 {
      let source = c.joint[ch] - 1, book = jointBook[ch]
      guard book != 7 else { return nil }
      for band in c.subbands[ch]..<max(c.subbands[ch], c.subbands[source]) {
        let raw = book < 5 ? Int(DtsCodebooks.scale[book].decode(&b)) : Int(b.read(book + 1))
        jointScales[ch * 32 + band] = DtsTables.jointScale[max(0, min(128, raw + 64))]
      }
    }
    if h.dynamicRange { b.skip(8) } // RANGE: dynamic range compression stays off
    if h.crcPresent { b.skip(16) }

    // High-frequency VQ subbands: 32 samples per vector address, scaled.
    for ch in 0..<n {
      for band in min(c.vqStart[ch], c.subbands[ch])..<c.subbands[ch] {
        let vector = Int(b.read(10)) * 32
        let scale = scales[ch * 64 + band * 2] / 16
        let base = index(ch, band)
        for m in 0..<samples { subband[base + m] = Float(DtsTables.highFreqVQ[vector + m]) * scale }
      }
    }

    // LFE: decimated 8-bit samples and their scale.
    var lfe: [Float] = []
    if h.lfeFlag > 0 {
      let count = 2 * h.lfeFlag * subsubframes
      var raw = [Int32](repeating: 0, count: count)
      for i in 0..<count { raw[i] = b.readSigned(8) }
      let scaleIndex = min(Int(b.read(8)), DtsTables.scale7.count - 1)
      let step = Float(DtsTables.scale7[scaleIndex]) * 0.035
      lfe = raw.map { Float($0) * step }
    }

    // Subsubframes.
    let steps = h.rateIndex == 31 ? DtsTables.stepLossless : DtsTables.stepLossy
    var audio = [Int32](repeating: 0, count: 8)
    for ssf in 0..<subsubframes {
      for ch in 0..<n {
        for band in 0..<min(c.vqStart[ch], c.subbands[ch]) {
          let a = abits[ch * 32 + band]
          let base = index(ch, band) + ssf * 8
          guard a > 0 else {
            for m in 0..<8 { subband[base + m] = 0 }
            continue
          }
          let huffman = extract(a, select: a <= 10 ? c.select[ch * 10 + a - 1] : 0, into: &audio, &b)
          let t = transient[ch * 32 + band]
          var scale = scales[ch * 64 + band * 2 + (t > 0 && ssf >= t ? 1 : 0)]
          if huffman { scale *= c.adjust[ch * 10 + a - 1] }
          let step = Float(steps[a]) / 4_194_304 * scale
          for m in 0..<8 { subband[base + m] = Float(audio[m]) * step }
        }
      }
      if ssf == subsubframes - 1 || h.syncEverySubsubframe {
        guard b.read(16) == 0xFFFF else { return nil } // DSYNC
      }
    }

    // Inverse ADPCM (C.3.3): each sample adds the prediction from the four before it.
    for ch in 0..<n {
      for band in 0..<c.subbands[ch] where prediction[ch * 32 + band] >= 0 {
        let v = prediction[ch * 32 + band] * 4
        let k0 = Float(DtsTables.adpcmVQ[v]) / 8192, k1 = Float(DtsTables.adpcmVQ[v + 1]) / 8192
        let k2 = Float(DtsTables.adpcmVQ[v + 2]) / 8192, k3 = Float(DtsTables.adpcmVQ[v + 3]) / 8192
        let base = index(ch, band)
        for m in 0..<samples {
          subband[base + m] += k0 * subband[base + m - 1] + k1 * subband[base + m - 2]
            + k2 * subband[base + m - 3] + k3 * subband[base + m - 4]
        }
      }
    }

    // Joint subband coding (C.3.4): copy scaled bands from the source channel.
    var active = Array(c.subbands.prefix(n))
    for ch in 0..<n where c.joint[ch] > 0 {
      let source = c.joint[ch] - 1
      for band in c.subbands[ch]..<max(c.subbands[ch], c.subbands[source]) {
        let s = jointScales[ch * 32 + band], to = index(ch, band), from = index(source, band)
        for m in 0..<samples { subband[to + m] = s * subband[from + m] }
      }
      active[ch] = max(active[ch], c.subbands[source])
    }
    // Bands above the active count are silent.
    for ch in 0..<n {
      for band in active[ch]..<Self.bands {
        let base = index(ch, band)
        for m in 0..<samples { subband[base + m] = 0 }
      }
    }

    // Sum/difference (C.3.5).
    if let speakers = DtsCoreHeader.speakers(amode: layout.amode, lfe: false) {
      func sumDifference(_ x: NativeSpeaker, _ y: NativeSpeaker) {
        guard let i = speakers.firstIndex(of: x), let j = speakers.firstIndex(of: y), i < n, j < n else { return }
        for band in 0..<Self.bands {
          let p = index(i, band), q = index(j, band)
          for m in 0..<samples {
            let l = subband[p + m], r = subband[q + m]
            subband[p + m] = l + r
            subband[q + m] = l - r
          }
        }
      }
      if (h.frontSumDifference && layout.amode > 0) || layout.amode == 3 { sumDifference(.left, .right) }
      if h.surroundSumDifference && layout.amode >= 8 { sumDifference(.leftSurround, .rightSurround) }
    }

    // Synthesis: 32 PCM samples per subband sample, interleaved into [pcm].
    let frames = min(samples * 32, pcm.count / channels - offset)
    guard frames > 0 else { return 0 }
    let filter = h.perfectFilter ? DtsTables.qmfPerfect : DtsTables.qmfNonPerfect
    for ch in 0..<mainChannels { synthesize(ch, samples: samples, filter: filter, offset: offset, frames: frames) }
    if !lfe.isEmpty, layout.lfe { interpolateLfe(lfe, factor: h.lfeFlag == 1 ? 128 : 64, offset: offset, frames: frames) }

    // Keep the last four samples of every band as the next subframe's ADPCM history.
    for ch in 0..<n {
      for band in 0..<Self.bands {
        let base = index(ch, band)
        for k in 1...Self.history { subband[base - k] = subband[base + samples - k] }
      }
    }
    return frames
  }

  /// Eight quantization indexes of a band with [abits] and its codebook [select]; whether a
  /// Huffman book coded them (which applies the scale adjustment).
  private func extract(_ abits: Int, select: Int, into audio: inout [Int32], _ b: inout NativeBits) -> Bool {
    if abits <= 10 {
      let books = DtsCodebooks.quant[abits]
      if select < books.count {
        let book = books[select]
        for m in 0..<8 { audio[m] = book.decode(&b) }
        return true
      }
      if abits <= 7 {
        // Block code (C.3.2): two codes of four elements, the first element least significant.
        let levels = Int32(DtsCodebooks.blockLevels[abits]), half = (levels - 1) / 2
        for block in 0..<2 {
          var code = Int32(b.read(DtsCodebooks.blockBits[abits]))
          for m in 0..<4 {
            audio[block * 4 + m] = code % levels - half
            code /= levels
          }
        }
        return false
      }
    }
    // No further encoding: two's complement words of ABITS − 3 bits.
    for m in 0..<8 { audio[m] = b.readSigned(abits - 3) }
    return false
  }

  /// The 32-band QMF of C.3.6 for channel [ch], writing [frames] samples at [offset].
  private func synthesize(_ ch: Int, samples: Int, filter: [Float], offset: Int, frames: Int) {
    let cos = Self.cosMod
    var input = [Float](repeating: 0, count: 32)
    var a = [Float](repeating: 0, count: 16), sum = a, diff = a
    let width = channels
    qmfX[ch].withUnsafeMutableBufferPointer { x in
      qmfZ[ch].withUnsafeMutableBufferPointer { z in
        for s in 0..<samples {
          for i in 0..<32 { input[i] = subband[index(ch, i) + s] }
          var j = 0
          for k in 0..<16 {
            var acc: Float = 0
            for i in 0..<16 { acc += (input[2 * i] + input[2 * i + 1]) * cos[j]; j += 1 }
            a[k] = acc
          }
          for k in 0..<16 {
            var acc = input[0] * cos[j]
            j += 1
            for i in 1..<16 { acc += (input[2 * i] + input[2 * i - 1]) * cos[j]; j += 1 }
            sum[k] = a[k] + acc
            diff[k] = a[k] - acc
          }
          for k in 0..<16 { x[k] = cos[j] * sum[k]; j += 1 }
          for k in 0..<16 { x[31 - k] = cos[j] * diff[k]; j += 1 }
          var k = 31
          for i in 0..<32 {
            var lo: Float = 0, hi: Float = 0
            var t = 0
            while t < 512 {
              lo += filter[i + t] * (x[i + t] - x[t + k])
              hi += filter[32 + i + t] * (-x[i + t] - x[t + k])
              t += 64
            }
            z[i] += lo
            z[32 + i] += hi
            k -= 1
          }
          let first = s * 32
          if first < frames {
            for i in 0..<min(32, frames - first) { pcm[(offset + first + i) * width + ch] = z[i] * Self.qmfScale }
          }
          for i in stride(from: 511, through: 32, by: -1) { x[i] = x[i - 32] }
          for i in 0..<32 {
            z[i] = z[i + 32]
            z[i + 32] = 0
          }
        }
      }
    }
  }

  /// The LFE interpolation of C.3.7 into the last channel.
  private func interpolateLfe(_ samples: [Float], factor: Int, offset: Int, frames: Int) {
    let filter = factor == 128 ? DtsTables.lfe128 : DtsTables.lfe64
    let taps = 512 / factor
    let all = lfeHistory + samples // 7 samples of history first
    let ch = channels - 1
    var out = 0
    for d in 0..<samples.count {
      for k in 0..<factor {
        var acc: Float = 0
        for j in 0..<taps { acc += all[7 + d - j] * filter[k + j * factor] }
        if out < frames { pcm[(offset + out) * channels + ch] = acc * Self.outputScale }
        out += 1
      }
    }
    lfeHistory = Array(all.suffix(7))
  }
}
