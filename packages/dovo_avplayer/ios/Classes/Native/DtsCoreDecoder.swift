// OWNER: NAT-05
//
// Dovo's own DTS core decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): the bitstream of ETSI
// TS 102 114 V1.6.1 (§5.4.3 coding header, §5.5 side information, §5.6 audio data) and the
// integer reconstruction of the reference decoder, so the output is bit-exact: dequantization,
// inverse ADPCM, joint subbands and the synthesis filter bank in 24-bit fixed point, the 64-band
// bank for 96 kHz lossless streams, and the LFE interpolator. Up to 5.1 channels. Tables come from
// DtsTables.swift.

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
  /// Scale factor adjustments (Q22): 1, 1.125, 1.25, 1.4375.
  static let adjustment: [Int64] = [4_194_304, 4_718_592, 5_242_880, 6_029_312]
}

/// 24-bit fixed-point helpers of the integer reconstruction.
enum DtsFixed {
  @inline(__always) static func clip23(_ v: Int64) -> Int32 { Int32(max(-8_388_608, min(8_388_607, v))) }
  @inline(__always) static func clip23(_ v: Int32) -> Int32 { max(-8_388_608, min(8_388_607, v)) }
  /// [v] / 2^bits, rounded half up.
  @inline(__always) static func norm(_ v: Int64, _ bits: Int) -> Int64 { bits > 0 ? (v + (1 << (bits - 1))) >> bits : v }
  @inline(__always) static func mul(_ a: Int32, _ b: Int32, _ bits: Int) -> Int32 {
    Int32(truncatingIfNeeded: norm(Int64(a) * Int64(b), bits))
  }
}

/// The integer synthesis filter bank of one channel: a half-length inverse DCT feeding a windowed
/// overlap-add (32 bands, or 64 for 96 kHz output).
struct DtsSynthesis {
  let bands: Int
  private var history: [Int32]
  private var overlap: [Int32]
  private var offset = 0

  init(bands: Int) {
    self.bands = bands
    history = [Int32](repeating: 0, count: bands * 32)
    overlap = [Int32](repeating: 0, count: bands)
  }

  mutating func reset() {
    for i in history.indices { history[i] = 0 }
    for i in overlap.indices { overlap[i] = 0 }
    offset = 0
  }

  /// One sample of each band in [input] → [bands] PCM samples in [out].
  mutating func run(_ input: UnsafeMutablePointer<Int32>, window: UnsafePointer<Int32>, out: UnsafeMutablePointer<Int32>) {
    let n = bands, ring = n * 16, half = n / 2
    let shift = n == 32 ? 21 : 20
    history.withUnsafeMutableBufferPointer { h in
      let buffer = h.baseAddress! + offset
      if n == 32 { DtsDct.half32(input, buffer) } else { DtsDct.half64(input, buffer) }
      overlap.withUnsafeMutableBufferPointer { o in
        for i in 0..<half {
          var a = Int64(o[i]) << shift, b = Int64(o[i + half]) << shift
          var c: Int64 = 0, d: Int64 = 0
          var j = 0
          while j < ring {
            let base = j < ring - offset ? 0 : -ring
            a += Int64(window[i + j]) * Int64(buffer[i + j + base])
            b += Int64(window[i + j + half]) * Int64(buffer[half - 1 - i + j + base])
            c += Int64(window[i + j + n]) * Int64(buffer[half + i + j + base])
            d += Int64(window[i + j + n + half]) * Int64(buffer[n - 1 - i + j + base])
            j += 2 * n
          }
          out[i] = DtsFixed.clip23(DtsFixed.norm(a, shift))
          out[i + half] = DtsFixed.clip23(DtsFixed.norm(b, shift))
          o[i] = Int32(truncatingIfNeeded: DtsFixed.norm(c, shift))
          o[i + half] = Int32(truncatingIfNeeded: DtsFixed.norm(d, shift))
        }
      }
    }
    offset = (offset - n) & (ring - 1)
  }
}

/// The half-length inverse DCTs of the integer synthesis (32 and 64 points).
enum DtsDct {
  private static func sumA(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ n: Int) {
    for i in 0..<n { y[i] = x[2 * i] &+ x[2 * i + 1] }
  }
  private static func sumB(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ n: Int) {
    y[0] = x[0]
    for i in 1..<n { y[i] = x[2 * i] &+ x[2 * i - 1] }
  }
  private static func sumC(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ n: Int) {
    for i in 0..<n { y[i] = x[2 * i] }
  }
  private static func sumD(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ n: Int) {
    y[0] = x[1]
    for i in 1..<n { y[i] = x[2 * i - 1] &+ x[2 * i + 1] }
  }
  private static func clip(_ x: UnsafeMutablePointer<Int32>, _ n: Int) {
    for i in 0..<n { x[i] = DtsFixed.clip23(x[i]) }
  }
  private static func dctA(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>) {
    let m = DtsTables.dctA
    for i in 0..<8 {
      var r: Int64 = 0
      for j in 0..<8 { r += Int64(m[i * 8 + j]) * Int64(x[j]) }
      y[i] = Int32(truncatingIfNeeded: DtsFixed.norm(r, 23))
    }
  }
  private static func dctB(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>) {
    let m = DtsTables.dctB
    for i in 0..<8 {
      var r = Int64(x[0]) << 23
      for j in 0..<7 { r += Int64(m[i * 7 + j]) * Int64(x[1 + j]) }
      y[i] = Int32(truncatingIfNeeded: DtsFixed.norm(r, 23))
    }
  }
  /// Sum/difference butterfly with a modulation constant per output ([table] of 2n entries).
  private static func modulate(_ x: UnsafePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ table: [Int32]) {
    let n = table.count / 2
    for i in 0..<n { y[i] = DtsFixed.mul(table[i], x[i] &+ x[n + i], 23) }
    var k = n - 1
    for i in n..<(2 * n) {
      y[i] = DtsFixed.mul(table[i], x[k] &- x[n + k], 23)
      k -= 1
    }
  }
  /// The second-half scaling butterfly ([table] of n entries over 2n values; [x] is scaled in place).
  private static func scaleAndFold(_ x: UnsafeMutablePointer<Int32>, _ y: UnsafeMutablePointer<Int32>, _ table: [Int32]) {
    let n = table.count
    for i in 0..<n { x[n + i] = DtsFixed.mul(table[i], x[n + i], 23) }
    for i in 0..<n { y[i] = x[i] &+ x[n + i] }
    var k = n - 1
    for i in n..<(2 * n) {
      y[i] = x[k] &- x[n + k]
      k -= 1
    }
  }

  private static func prepare(_ input: UnsafePointer<Int32>, _ a: UnsafeMutablePointer<Int32>, _ n: Int) -> Int {
    var magnitude = 0
    for i in 0..<n { magnitude += abs(Int(input[i])) }
    let shift = magnitude > 0x40_0000 ? 2 : 0
    let round: Int32 = shift > 0 ? 1 << (shift - 1) : 0
    for i in 0..<n { a[i] = (input[i] &+ round) >> Int32(shift) }
    return shift
  }

  private static func finish(_ b: UnsafeMutablePointer<Int32>, _ out: UnsafeMutablePointer<Int32>, _ n: Int, _ shift: Int) {
    for i in 0..<n { b[i] = DtsFixed.clip23(Int64(b[i]) << shift) }
    var k = n - 1
    for i in 0..<(n / 2) {
      out[i] = DtsFixed.clip23(b[i] &- b[k])
      out[n / 2 + i] = DtsFixed.clip23(b[i] &+ b[k])
      k -= 1
    }
  }

  static func half32(_ input: UnsafePointer<Int32>, _ out: UnsafeMutablePointer<Int32>) {
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: 64) { t in
      let a = t.baseAddress!, b = a + 32
      let shift = prepare(input, a, 32)
      sumA(a, b, 16); sumB(a, b + 16, 16); clip(b, 32)
      sumA(b, a, 8); sumB(b, a + 8, 8); sumC(b + 16, a + 16, 8); sumD(b + 16, a + 24, 8); clip(a, 32)
      dctA(a, b); dctB(a + 8, b + 8); dctB(a + 16, b + 16); dctB(a + 24, b + 24); clip(b, 32)
      modulate(b, a, DtsTables.modulation32a); scaleAndFold(b + 16, a + 16, DtsTables.modulation32b); clip(a, 32)
      modulate(a, b, DtsTables.modulation32c)
      finish(b, out, 32, shift)
    }
  }

  static func half64(_ input: UnsafePointer<Int32>, _ out: UnsafeMutablePointer<Int32>) {
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { t in
      let a = t.baseAddress!, b = a + 64
      let shift = prepare(input, a, 64)
      sumA(a, b, 32); sumB(a, b + 32, 32); clip(b, 64)
      sumA(b, a, 16); sumB(b, a + 16, 16); sumC(b + 32, a + 32, 16); sumD(b + 32, a + 48, 16); clip(a, 64)
      sumA(a, b, 8); sumB(a, b + 8, 8); sumC(a + 16, b + 16, 8); sumD(a + 16, b + 24, 8)
      sumC(a + 32, b + 32, 8); sumD(a + 32, b + 40, 8); sumC(a + 48, b + 48, 8); sumD(a + 48, b + 56, 8); clip(b, 64)
      dctA(b, a)
      for k in 1..<8 { dctB(b + 8 * k, a + 8 * k) }
      clip(a, 64)
      modulate(a, b, DtsTables.modulation32a)
      for k in 1..<4 { scaleAndFold(a + 16 * k, b + 16 * k, DtsTables.modulation32b) }
      clip(b, 64)
      modulate(b, a, DtsTables.modulation64a); scaleAndFold(b + 32, a + 32, DtsTables.modulation64b); clip(a, 64)
      modulate(a, b, DtsTables.modulation64c)
      finish(b, out, 64, shift)
    }
  }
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
  private static let lfeHistory = 8

  // State carried from frame to frame.
  private var subband: [Int32]
  private var synthesis: [DtsSynthesis]
  private var lfeSamples = [Int32](repeating: 0, count: DtsCoreDecoder.lfeHistory)
  private var lfeUpsampleLast: Int32 = 0
  private var wide = false
  /// The last decoded frame: one array per channel in [speakers] order, 24-bit samples.
  private(set) var output: [[Int32]] = []
  /// The last frame interleaved at full scale ±1 (core playback).
  private(set) var pcm: [Float] = []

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
    subband = [Int32](repeating: 0, count: Self.maxChannels * Self.bands * Self.bandStride)
    synthesis = [DtsSynthesis](repeating: DtsSynthesis(bands: 32), count: Self.maxChannels)
  }

  func reset() {
    for i in subband.indices { subband[i] = 0 }
    for c in synthesis.indices { synthesis[c].reset() }
    for i in lfeSamples.indices { lfeSamples[i] = 0 }
    lfeUpsampleLast = 0
  }

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard let (header, frames) = decodeCore(packet) else { return nil }
    sumDifference(header, frames: frames)
    interleave(frames: frames)
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// Decodes the core frame at the start of [packet] into [output]; its header and frame count.
  /// [wide] synthesizes at twice the rate with the 64-band bank (a 96 kHz lossless stream over a
  /// 48 kHz core).
  func decodeCore(_ packet: Data, wide: Bool = false) -> (header: DtsCoreHeader, frames: Int)? {
    guard let header = DtsCoreHeader.parse(packet), header.frameSize <= packet.count else { return nil }
    configure(header, wide: wide)
    var b = NativeBits([UInt8](packet.prefix(header.frameSize)), bitOffset: header.headerBits)
    guard let frames = decodeFrame(header, &b), frames > 0 else { return nil }
    return (header, frames)
  }

  /// The core's speakers in [output] order.
  var speakers: [NativeSpeaker] { DtsCoreHeader.speakers(amode: layout.amode, lfe: layout.lfe) ?? [] }

  /// [output] interleaved into [pcm] at full scale ±1.
  func interleave(frames: Int) {
    let width = output.count
    pcm = [Float](repeating: 0, count: frames * width)
    let scale = 1 / Float(8_388_608)
    for (c, samples) in output.enumerated() {
      for n in 0..<min(frames, samples.count) { pcm[n * width + c] = Float(samples[n]) * scale }
    }
  }

  private func configure(_ h: DtsCoreHeader, wide: Bool) {
    let rate = Double(h.sampleRate << (wide ? 1 : 0))
    if wide != self.wide {
      self.wide = wide
      synthesis = [DtsSynthesis](repeating: DtsSynthesis(bands: wide ? 64 : 32), count: Self.maxChannels)
      lfeUpsampleLast = 0
    }
    guard h.amode != layout.amode || h.lfe != layout.lfe || rate != sampleRate,
          let speakers = DtsCoreHeader.speakers(amode: h.amode, lfe: h.lfe),
          let format = NativePcm.format(rate: rate, speakers: speakers) else { return }
    layout = (h.amode, h.lfe)
    sampleRate = rate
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
    var adjust = [Int64](repeating: 4_194_304, count: 50)
  }

  /// Decodes the frame into [output]; the number of frames, or nil on a damaged frame.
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

    let mains = min(n, layout.lfe ? channels - 1 : channels)
    let factor = wide ? 2 : 1
    output = [[Int32]](repeating: [Int32](repeating: 0, count: h.samples * factor), count: channels)
    var written = 0
    for _ in 0..<c.subframes {
      guard let frames = decodeSubframe(h, c, &b, offset: written, mainChannels: mains) else { return nil }
      written += frames
      if written >= h.samples * factor { break }
    }
    return written
  }

  // MARK: Subframe

  @inline(__always)
  private func index(_ ch: Int, _ band: Int) -> Int { (ch * Self.bands + band) * Self.bandStride + Self.history }

  /// One subframe (side information, VQ and LFE data, subsubframes) into [output] at [offset]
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

    var scales = [Int32](repeating: 0, count: n * 64) // two per band
    for ch in 0..<n {
      let book = c.scaleBook[ch]
      let table = book == 6 ? DtsTables.scale7 : DtsTables.scale6
      var sum = 0
      func next() -> Int32? {
        if book < 5 { sum += Int(DtsCodebooks.scale[book].decode(&b)) } else { sum = Int(b.read(book + 1)) }
        return sum >= 0 && sum < table.count ? table[sum] : nil
      }
      let vq = min(c.vqStart[ch], c.subbands[ch])
      for band in 0..<vq where abits[ch * 32 + band] > 0 {
        guard let s0 = next() else { return nil }
        scales[ch * 64 + band * 2] = s0
        if transient[ch * 32 + band] > 0 {
          guard let s1 = next() else { return nil }
          scales[ch * 64 + band * 2 + 1] = s1
        }
      }
      for band in vq..<c.subbands[ch] {
        guard let s0 = next() else { return nil }
        scales[ch * 64 + band * 2] = s0
      }
    }

    var jointBook = [Int](repeating: 0, count: n)
    for ch in 0..<n where c.joint[ch] > 0 { jointBook[ch] = Int(b.read(3)) }
    var jointScales = [Int32](repeating: 0, count: n * 32)
    for ch in 0..<n where c.joint[ch] > 0 {
      let source = c.joint[ch] - 1, book = jointBook[ch]
      guard book != 7 else { return nil }
      for band in c.subbands[ch]..<max(c.subbands[ch], c.subbands[source]) {
        let index = (book < 5 ? Int(DtsCodebooks.scale[book].decode(&b)) : Int(b.read(book + 1))) + 64
        guard index >= 0, index < DtsTables.jointScale.count else { return nil }
        jointScales[ch * 32 + band] = DtsTables.jointScale[index]
      }
    }
    if h.dynamicRange { b.skip(8) } // RANGE: dynamic range compression stays off
    if h.crcPresent { b.skip(16) }

    // High-frequency VQ subbands: 32 samples per vector address, scaled (scale / 16).
    for ch in 0..<n {
      for band in min(c.vqStart[ch], c.subbands[ch])..<c.subbands[ch] {
        let vector = Int(b.read(10)) * 32
        let scale = Int64(scales[ch * 64 + band * 2])
        let base = index(ch, band)
        for m in 0..<samples {
          subband[base + m] = DtsFixed.clip23((Int64(DtsTables.highFreqVQ[vector + m]) * scale + 8) >> 4)
        }
      }
    }

    // LFE: decimated 8-bit samples and their scale (step 0.035 in Q27).
    var lfe: [Int32] = []
    if h.lfeFlag > 0 {
      let count = 2 * h.lfeFlag * subsubframes
      var raw = [Int32](repeating: 0, count: count)
      for i in 0..<count { raw[i] = b.readSigned(8) }
      let scaleIndex = Int(b.read(8))
      guard scaleIndex < DtsTables.scale7.count else { return nil }
      let step = Int64(DtsFixed.mul(4_697_620, DtsTables.scale7[scaleIndex], 23))
      lfe = raw.map { DtsFixed.clip23((Int64($0) * step) >> 4) }
    }

    // Subsubframes: dequantized samples (22-bit step × scale, rounded).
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
          var scale = Int64(scales[ch * 64 + band * 2 + (t > 0 && ssf >= t ? 1 : 0)])
          if huffman { scale = Int64(DtsFixed.clip23((c.adjust[ch * 10 + a - 1] * scale) >> 22)) }
          var stepScale = Int64(steps[a]) * scale
          var shift = 0
          if stepScale > 1 << 23 {
            shift = 64 - (stepScale >> 23).leadingZeroBitCount
            stepScale >>= shift
          }
          for m in 0..<8 { subband[base + m] = DtsFixed.clip23(DtsFixed.norm(Int64(audio[m]) * stepScale, 22 - shift)) }
        }
      }
      if ssf == subsubframes - 1 || h.syncEverySubsubframe {
        guard b.read(16) == 0xFFFF else { return nil } // DSYNC
      }
    }

    // Inverse ADPCM: each sample adds the Q13 prediction from the four before it.
    for ch in 0..<n {
      for band in 0..<c.subbands[ch] where prediction[ch * 32 + band] >= 0 {
        let v = prediction[ch * 32 + band] * 4
        let k0 = Int64(DtsTables.adpcmVQ[v]), k1 = Int64(DtsTables.adpcmVQ[v + 1])
        let k2 = Int64(DtsTables.adpcmVQ[v + 2]), k3 = Int64(DtsTables.adpcmVQ[v + 3])
        let base = index(ch, band)
        for m in 0..<samples {
          let p = k0 * Int64(subband[base + m - 1]) + k1 * Int64(subband[base + m - 2])
            + k2 * Int64(subband[base + m - 3]) + k3 * Int64(subband[base + m - 4])
          let predicted = DtsFixed.clip23(DtsFixed.norm(p, 13))
          subband[base + m] = DtsFixed.clip23(subband[base + m] &+ predicted)
        }
      }
    }

    // Joint subband coding: copy bands from the source channel, scaled (Q17).
    var active = Array(c.subbands.prefix(n))
    for ch in 0..<n where c.joint[ch] > 0 {
      let source = c.joint[ch] - 1
      for band in c.subbands[ch]..<max(c.subbands[ch], c.subbands[source]) {
        let s = jointScales[ch * 32 + band], to = index(ch, band), from = index(source, band)
        for m in 0..<samples { subband[to + m] = DtsFixed.clip23(DtsFixed.mul(subband[from + m], s, 17)) }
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

    // Synthesis.
    let factor = wide ? 2 : 1
    let frames = min(samples * 32 * factor, (output.first?.count ?? 0) - offset * 1)
    guard frames > 0 else { return 0 }
    for ch in 0..<mainChannels { synthesize(ch, samples: samples, perfect: h.perfectFilter, offset: offset) }
    if !lfe.isEmpty, layout.lfe { interpolateLfe(lfe, flag: h.lfeFlag, offset: offset) }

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

  /// The integer synthesis of channel [ch] into [output] at [offset].
  private func synthesize(_ ch: Int, samples: Int, perfect: Bool, offset: Int) {
    let bands = synthesis[ch].bands
    let window = bands == 64 ? DtsTables.qmf64 : perfect ? DtsTables.qmfPerfect : DtsTables.qmfNonPerfect
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { t in
      let input = t.baseAddress!, out = input + 64
      for i in 32..<64 { input[i] = 0 }
      window.withUnsafeBufferPointer { w in
        output[ch].withUnsafeMutableBufferPointer { o in
          for s in 0..<samples {
            for i in 0..<32 { input[i] = subband[index(ch, i) + s] }
            synthesis[ch].run(input, window: w.baseAddress!, out: out)
            let first = offset + s * bands
            for i in 0..<min(bands, o.count - first) { o[first + i] = out[i] }
          }
        }
      }
    }
  }

  /// LFE interpolation into the last channel: 64× (LFF 2) with the integer filter, 128× (LFF 1)
  /// with the D.8 filter; at 96 kHz the 48 kHz result is upsampled 2×.
  private func interpolateLfe(_ samples: [Int32], flag: Int, offset: Int) {
    let ch = channels - 1
    let all = lfeSamples + samples
    var produced: [Int32] = []
    produced.reserveCapacity(samples.count * 128)
    if flag == 2 {
      let f = DtsTables.lfe
      for d in 0..<samples.count {
        let cur = Self.lfeHistory + d
        var low = [Int32](repeating: 0, count: 64)
        for j in 0..<32 {
          var a: Int64 = 0, bb: Int64 = 0
          for k in 0..<8 {
            a += Int64(f[j * 8 + k]) * Int64(all[cur - k])
            bb += Int64(f[255 - j * 8 - k]) * Int64(all[cur - k])
          }
          low[j] = DtsFixed.clip23(DtsFixed.norm(a, 23))
          low[32 + j] = DtsFixed.clip23(DtsFixed.norm(bb, 23))
        }
        produced += low
      }
    } else {
      let f = DtsTables.lfe128
      for d in 0..<samples.count {
        let cur = Self.lfeHistory + d
        for k in 0..<128 {
          var acc: Float = 0
          for j in 0..<4 { acc += Float(all[cur - j]) * f[k + j * 128] }
          produced.append(DtsFixed.clip23(Int64(acc.rounded())))
        }
      }
    }
    lfeSamples = Array(all.suffix(Self.lfeHistory))
    if wide {
      // 2× upsampling of the 48 kHz LFE (two taps, Q23).
      let t0 = Int64(DtsTables.lfeUpsample[0]), t1 = Int64(DtsTables.lfeUpsample[1])
      var up: [Int32] = []
      up.reserveCapacity(produced.count * 2)
      var previous = lfeUpsampleLast
      for s in produced {
        up.append(DtsFixed.clip23(DtsFixed.norm(t0 * Int64(s) + t1 * Int64(previous), 23)))
        up.append(DtsFixed.clip23(DtsFixed.norm(t1 * Int64(s) + t0 * Int64(previous), 23)))
        previous = s
      }
      lfeUpsampleLast = previous
      produced = up
    }
    output[ch].withUnsafeMutableBufferPointer { o in
      for (i, v) in produced.enumerated() where offset + i < o.count { o[offset + i] = v }
    }
  }

  /// Sum/difference decoding of the front or surround pair on the output (core playback).
  func sumDifference(_ h: DtsCoreHeader, frames: Int) {
    let speakers = self.speakers
    func butterfly(_ x: NativeSpeaker, _ y: NativeSpeaker) {
      guard let i = speakers.firstIndex(of: x), let j = speakers.firstIndex(of: y) else { return }
      for n in 0..<frames {
        let a = output[i][n], b = output[j][n]
        output[i][n] = a &+ b
        output[j][n] = a &- b
      }
    }
    if (h.frontSumDifference && layout.amode > 0) || layout.amode == 3 { butterfly(.left, .right) }
    if h.surroundSumDifference && layout.amode >= 8 { butterfly(.leftSurround, .rightSurround) }
  }
}
