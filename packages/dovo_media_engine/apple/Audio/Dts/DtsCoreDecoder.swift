// OWNER: NAT-05
//
// Dovo's own DTS core decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 3a): the bitstream of ETSI
// TS 102 114 V1.6.1 (§5.4.3 coding header, §5.5 side information, §5.6 audio data) and the
// integer reconstruction of the reference decoder, so the output is bit-exact: dequantization,
// inverse ADPCM, joint subbands and the synthesis filter bank in 24-bit fixed point, the 64-band
// bank for 96 kHz output, and the LFE interpolator. A whole frame of subband samples is decoded
// before synthesis so the core extensions (DtsCoreExtensions.swift: XCH, XXCH, XBR, X96) can add
// channels, residuals and the upper 32 bands first. Tables come from DtsTables.swift.

import CoreMedia
import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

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
enum DtsCodebooks {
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
  /// Bits of each SEL field and the Huffman books it chooses from, by ABITS − 1.
  static let selectBits = [1, 2, 2, 2, 2, 3, 3, 3, 3, 3]
  static let huffmanBooks = [1, 3, 3, 3, 3, 7, 7, 7, 7, 7]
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

  /// One sample of each band in [input] → [bands] PCM samples in [out]: the SIMD kernel
  /// (Simd/dovo_simd_audio_dts.c), or the Swift reference below.
  mutating func run(_ input: UnsafeMutablePointer<Int32>, window: UnsafePointer<Int32>, out: UnsafeMutablePointer<Int32>) {
    guard NativeSimd.enabled else { return runReference(input, window: window, out: out) }
    let n = bands, ring = n * 16, start = offset
    history.withUnsafeMutableBufferPointer { h in
      overlap.withUnsafeMutableBufferPointer { o in
        dovo_dts_synthesis(Int32(n), input, h.baseAddress!, Int32(start), o.baseAddress!, window, out,
                           DtsDct.kernelTables)
      }
    }
    offset = (offset - n) & (ring - 1)
  }

  /// The Swift reference of `run`.
  mutating func runReference(_ input: UnsafeMutablePointer<Int32>, window: UnsafePointer<Int32>,
                             out: UnsafeMutablePointer<Int32>) {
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
  /// The tables as the SIMD kernels read them (copies that are never freed).
  static let kernelTables: UnsafePointer<DovoDtsTables> = {
    let t = UnsafeMutablePointer<DovoDtsTables>.allocate(capacity: 1)
    t.initialize(to: DovoDtsTables(
      dctA: DtsTables.dctA.permanentCopy(), dctB: DtsTables.dctB.permanentCopy(),
      mod32a: DtsTables.modulation32a.permanentCopy(), mod32b: DtsTables.modulation32b.permanentCopy(),
      mod32c: DtsTables.modulation32c.permanentCopy(), mod64a: DtsTables.modulation64a.permanentCopy(),
      mod64b: DtsTables.modulation64b.permanentCopy(), mod64c: DtsTables.modulation64c.permanentCopy()))
    return UnsafePointer(t)
  }()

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

  // Limits of the format.
  static let maxChannels = 7
  static let bands = 32
  static let x96Bands = 64
  static let history = 4
  static let maxBlocks = 128
  /// Subband samples per band: the ADPCM history, then one frame.
  static let bandStride = history + maxBlocks
  static let maxSubframes = 16
  static let lfeHistory = 8

  /// The core extensions the last frame decoded.
  struct Extensions: OptionSet {
    let rawValue: Int
    /// In the core substream.
    static let xch = Extensions(rawValue: 1)
    static let coreXxch = Extensions(rawValue: 2)
    static let coreX96 = Extensions(rawValue: 4)
    /// In the extension substream.
    static let xxch = Extensions(rawValue: 8)
    static let xbr = Extensions(rawValue: 16)
    static let x96 = Extensions(rawValue: 32)

    static let anyXxch: Extensions = [.coreXxch, .xxch]
    static let anyX96: Extensions = [.coreX96, .x96]
    static let extraChannels: Extensions = [.xch, .coreXxch, .xxch]
  }

  /// How the synthesis treats the 96 kHz band: [auto] synthesizes it when the frame carried X96;
  /// [wide] runs the 64-band bank on the 32 core bands alone (a 96 kHz lossless stream over a
  /// 48 kHz core, which ignores X96); [off] synthesizes the core rate.
  enum X96Synthesis { case auto, wide, off }

  enum Header { case core, xch, xxch }

  // The last frame.
  private(set) var header: DtsCoreHeader?
  var extensions: Extensions = []
  /// Speaker positions of the decoded channels: the core's, the LFE and extension channels.
  var mask = 0
  /// Synthesized 24-bit PCM by speaker position (DtsSpeakerMask bit); only [mask]'s are current.
  private(set) var output = [[Int32]](repeating: [], count: 32)
  private(set) var frames = 0
  private(set) var outputRate = 0
  /// The last frame interleaved in [speakers] order at full scale ±1 (core playback).
  private(set) var pcm: [Float] = []

  // Primary audio coding header (shared by the core and its extension channels).
  var primaryChannels = 0
  var subframes = 1
  var subbandCount = [Int](repeating: 0, count: maxChannels)
  var vqStart = [Int](repeating: 0, count: maxChannels)
  var jointIndex = [Int](repeating: 0, count: maxChannels)
  var transitionBook = [Int](repeating: 0, count: maxChannels)
  var scaleBook = [Int](repeating: 0, count: maxChannels)
  var bitAllocationBook = [Int](repeating: 0, count: maxChannels)
  /// SEL and the scale adjustment by channel and ABITS − 1 (10 each).
  var quantBook = [Int](repeating: 0, count: maxChannels * 10)
  var scaleAdjust = [Int64](repeating: 4_194_304, count: maxChannels * 10)

  // Side information, by channel × 64 bands (X96 uses all 64).
  var subsubframes = [Int](repeating: 1, count: maxSubframes)
  var predictionMode = [Bool](repeating: false, count: maxChannels * x96Bands)
  var predictionVector = [Int](repeating: 0, count: maxChannels * x96Bands)
  var bitAllocation = [Int](repeating: 0, count: maxChannels * x96Bands)
  /// By subframe, channel and band.
  var transitionMode = [Int](repeating: 0, count: maxSubframes * maxChannels * bands)
  /// Two per core band (the second after a transient); one per band for X96.
  var scaleFactors = [Int32](repeating: 0, count: maxChannels * x96Bands)
  var jointBook = [Int](repeating: 0, count: maxChannels)
  var jointScales = [Int32](repeating: 0, count: maxChannels * x96Bands)

  // Samples carried from frame to frame.
  var subband = [Int32](repeating: 0, count: maxChannels * bands * bandStride)
  var x96Subband = [Int32](repeating: 0, count: maxChannels * x96Bands * bandStride)
  /// Decimated LFE samples: the history, then one frame.
  var lfeSamples = [Int32](repeating: 0, count: lfeHistory + maxBlocks / 2)
  private var synthesis = [DtsSynthesis](repeating: DtsSynthesis(bands: 32), count: maxChannels)
  private var wideFilter = false
  private var lfeUpsampleLast: Int32 = 0
  private var lfeScratch = [Int32](repeating: 0, count: maxBlocks * 32)
  /// Eight quantization indexes of the band being dequantized.
  var quantized = [Int32](repeating: 0, count: 8)

  // Extension state.
  struct ExtraChannels {
    var crcPresent = false
    var maskBits = 0
    var coreMask = 0
    var speakerMask = 0
    var downmixEmbedded = false
    var scaleInverse: Int32 = 0
    var downmixMask = [0, 0]
    var coefficients: [Int32] = []
  }
  struct HighBand {
    var revision = 0
    var crcPresent = false
    var channels = 0
    var highResolution = false
    var firstBand = 32
    /// The seed of the noise for unallocated bands, carried from frame to frame.
    var random: UInt32 = 1
  }
  var xxch = ExtraChannels()
  var x96 = HighBand()
  /// The bytes the extension being parsed reads from (header CRCs are checked on them).
  var source: [UInt8] = []

  /// A decoder for a stream of [channels] at [sampleRate] (a container's values); the first frame
  /// confirms the layout.
  init?(sampleRate: Double, channels: Int) {
    let guess = channels >= 6 ? 0x3F : channels == 5 ? 0x1F : channels == 1 ? 0x1 : 0x6
    let speakers = DtsSpeakerMask.speakers(guess)
    guard let format = NativePcm.format(rate: sampleRate, speakers: speakers) else { return nil }
    self.sampleRate = sampleRate
    self.channels = speakers.count
    outputFormat = format
    currentSpeakers = speakers
    mask = guess
  }

  func reset() {
    eraseAdpcmHistory()
    eraseX96History()
    for i in lfeSamples.indices { lfeSamples[i] = 0 }
    for c in synthesis.indices { synthesis[c].reset() }
    lfeUpsampleLast = 0
  }

  /// Core playback: the core frame alone, without extensions (as a core-only decode).
  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    guard parse(packet, coreOnly: true) != nil, synthesize(.off) != nil else { return nil }
    finishPlayback()
    configureOutput()
    interleave()
    return pcm.withUnsafeBufferPointer { NativePcm.sample($0, frames: frames, format: outputFormat, ptsNs: ptsNs) }
  }

  /// The speakers of [output] in output order (lowest position first).
  var speakers: [NativeSpeaker] { DtsSpeakerMask.speakers(mask) }

  /// The position of the core output a lossless channel at [position] adds to: side surrounds take
  /// the core's surrounds.
  func corePosition(for position: Int) -> Int? {
    guard position >= 0 else { return nil }
    if mask >> position & 1 == 1 { return position }
    if position == DtsSpeakerMask.leftSide, mask >> DtsSpeakerMask.leftSurround & 1 == 1 { return DtsSpeakerMask.leftSurround }
    if position == DtsSpeakerMask.rightSide, mask >> DtsSpeakerMask.rightSurround & 1 == 1 { return DtsSpeakerMask.rightSurround }
    return nil
  }

  /// Takes [speakers] and the output rate as this decoder's output format.
  func configureOutput() {
    let wanted = speakers
    guard !wanted.isEmpty, wanted != currentSpeakers || Double(outputRate) != sampleRate,
          let format = NativePcm.format(rate: Double(outputRate), speakers: wanted) else { return }
    currentSpeakers = wanted
    sampleRate = Double(outputRate)
    channels = wanted.count
    outputFormat = format
  }
  private var currentSpeakers: [NativeSpeaker]

  // MARK: Parsing

  /// Parses the core frame [offset] bytes into [packet] (0 for a backward-compatible core; a core
  /// carried inside the extension substream starts at its asset's core range) and, unless
  /// [coreOnly], the extensions it carries: XCH, XXCH or X96 in the core substream, and XXCH, XBR
  /// and X96 of [asset] (ranges in [packet]) in the extension substream. X96 is left out when
  /// [lossless] (an XLL frame replaces it). Nil when the core frame is damaged; a damaged
  /// extension is left out.
  @discardableResult
  func parse(_ packet: Data, at offset: Int = 0, asset packetAsset: DtsExtensionSubstream.Asset? = nil,
             coreOnly: Bool = false, lossless: Bool = false) -> DtsCoreHeader? {
    header = nil
    extensions = []
    guard offset >= 0, offset < packet.count else { return nil }
    let frame = offset == 0 ? packet : packet.subdata(in: (packet.startIndex + offset)..<packet.endIndex)
    let asset = offset == 0 ? packetAsset : packetAsset?.shifted(by: -offset)
    guard let h = DtsCoreHeader.parse(frame), h.frameSize <= frame.count, h.blocks <= Self.maxBlocks,
          h.amode < DtsSpeakerMask.core.count else { return nil }
    let bytes = [UInt8](frame)
    var b = NativeBits(bytes, bitOffset: h.headerBits)
    if !h.predictorHistory { eraseAdpcmHistory() }
    guard parseFrameData(h, .core, base: 0, &b) else { return nil }
    header = h
    guard !coreOnly else { return h }
    let found = locateExtensions(h, bytes: bytes, &b)
    parseExtensions(h, bytes: bytes, asset: asset, found: found, lossless: lossless)
    return h
  }

  /// [b] moved to bit [position], when that is not behind it and not past its end.
  func seek(_ b: inout NativeBits, to position: Int) -> Bool {
    guard position >= b.position, position <= b.bitCount else { return false }
    b.seek(toBit: position)
    return true
  }

  @inline(__always)
  func index(_ ch: Int, _ band: Int) -> Int { (ch * Self.bands + band) * Self.bandStride + Self.history }

  @inline(__always)
  func x96Index(_ ch: Int, _ band: Int) -> Int { (ch * Self.x96Bands + band) * Self.bandStride + Self.history }

  @inline(__always)
  func transitionIndex(_ sf: Int, _ ch: Int, _ band: Int) -> Int { (sf * Self.maxChannels + ch) * Self.bands + band }

  func eraseAdpcmHistory() {
    for ch in 0..<Self.maxChannels {
      for band in 0..<Self.bands {
        let o = index(ch, band)
        for k in 1...Self.history { subband[o - k] = 0 }
      }
    }
  }

  func eraseX96History() {
    for ch in 0..<Self.maxChannels {
      for band in 0..<Self.x96Bands {
        let o = x96Index(ch, band)
        for k in 1...Self.history { x96Subband[o - k] = 0 }
      }
    }
  }

  /// One frame of the core ([base] 0) or of an extension channel set (channels from [base]).
  func parseFrameData(_ h: DtsCoreHeader, _ kind: Header, base: Int, _ b: inout NativeBits) -> Bool {
    guard parseCodingHeader(h, kind, base: base, &b) else { return false }
    var position = 0, lfePosition = Self.lfeHistory
    for sf in 0..<subframes {
      guard parseSubframeHeader(h, sf, kind, base: base, &b),
            parseSubframeAudio(h, sf, kind, base: base, position: &position, lfePosition: &lfePosition, &b)
      else { return false }
    }
    for ch in base..<primaryChannels {
      var active = subbandCount[ch]
      if jointIndex[ch] > 0 { active = max(active, subbandCount[jointIndex[ch] - 1]) }
      for band in 0..<Self.bands {
        let o = index(ch, band)
        if band < active {
          // The last four samples are the next frame's ADPCM history.
          for k in 0..<Self.history { subband[o - Self.history + k] = subband[o + h.blocks - Self.history + k] }
        } else {
          for k in -Self.history..<h.blocks { subband[o + k] = 0 }
        }
      }
    }
    return true
  }

  /// The primary audio coding header (table 5-21), or an extension channel set's header.
  private func parseCodingHeader(_ h: DtsCoreHeader, _ kind: Header, base: Int, _ b: inout NativeBits) -> Bool {
    let start = b.position
    var headerSize = 0
    let coreChannels = DtsCoreHeader.amodeChannels[h.amode]
    switch kind {
    case .core:
      subframes = Int(b.read(4)) + 1
      primaryChannels = Int(b.read(3)) + 1
      guard primaryChannels == coreChannels else { return false }
      mask = DtsSpeakerMask.coreMask(amode: h.amode) | (h.lfe ? 1 << DtsSpeakerMask.lfe : 0)
    case .xch:
      primaryChannels = coreChannels + 1
      mask |= 1 << DtsSpeakerMask.centerSurround
    case .xxch:
      headerSize = Int(b.read(7)) + 1
      if xxch.crcPresent, !DtsCrc.valid(source, fromBit: start, toBit: start + headerSize * 8) { return false }
      let count = Int(b.read(3)) + 1
      guard count <= 2 else { return false }
      primaryChannels = coreChannels + count
      let speakerMask = Int(b.read(xxch.maskBits - DtsSpeakerMask.centerSurround)) << DtsSpeakerMask.centerSurround
      guard speakerMask.nonzeroBitCount == count, speakerMask & xxch.coreMask == 0 else { return false }
      xxch.speakerMask = speakerMask
      mask = xxch.coreMask | speakerMask
      xxch.downmixEmbedded = false
      if b.bit() {
        xxch.downmixEmbedded = b.bit()
        let scale = Int(b.read(6)) * 4 - 44
        guard scale >= 0, scale < DtsTables.inverseDownmix.count else { return false }
        xxch.scaleInverse = DtsTables.inverseDownmix[scale]
        for ch in 0..<count {
          let m = Int(b.read(xxch.maskBits))
          guard m & xxch.coreMask == m else { return false }
          xxch.downmixMask[ch] = m
        }
        xxch.coefficients.removeAll(keepingCapacity: true)
        for ch in 0..<count {
          for n in 0..<xxch.maskBits where xxch.downmixMask[ch] >> n & 1 == 1 {
            let code = Int(b.read(7))
            guard code & 63 > 0 else {
              xxch.coefficients.append(0)
              continue
            }
            // Every fourth DmixTable entry (the table here starts at index 1).
            let entry = (code & 63) * 4 - 4
            guard entry < DtsTables.downmix.count else { return false }
            let magnitude = DtsTables.downmix[entry]
            xxch.coefficients.append(code & 64 != 0 ? magnitude : -magnitude)
          }
        }
      }
    }

    let channels = base..<primaryChannels
    for ch in channels {
      subbandCount[ch] = Int(b.read(5)) + 2
      guard subbandCount[ch] <= Self.bands else { return false }
    }
    for ch in channels { vqStart[ch] = Int(b.read(5)) + 1 }
    for ch in channels {
      var n = Int(b.read(3))
      if n > 0, kind == .xxch { n += base - 1 }
      guard n <= primaryChannels else { return false }
      jointIndex[ch] = n
    }
    for ch in channels { transitionBook[ch] = Int(b.read(2)) }
    for ch in channels {
      scaleBook[ch] = Int(b.read(3))
      guard scaleBook[ch] != 7 else { return false }
    }
    for ch in channels {
      bitAllocationBook[ch] = Int(b.read(3))
      guard bitAllocationBook[ch] != 7 else { return false }
    }
    for n in 0..<10 {
      for ch in channels { quantBook[ch * 10 + n] = Int(b.read(DtsCodebooks.selectBits[n])) }
    }
    for n in 0..<10 {
      for ch in channels where quantBook[ch * 10 + n] < DtsCodebooks.huffmanBooks[n] {
        scaleAdjust[ch * 10 + n] = DtsCodebooks.adjustment[Int(b.read(2))]
      }
    }
    if kind == .xxch { return seek(&b, to: start + headerSize * 8) }
    if h.crcPresent { b.skip(16) }
    return true
  }

  /// A scale factor index (a Huffman difference on [index], or a plain index) and its value.
  func scale(_ index: inout Int, book: Int, _ b: inout NativeBits) -> Int32? {
    let table = book > 5 ? DtsTables.scale7 : DtsTables.scale6
    if book < 5 { index += Int(DtsCodebooks.scale[book].decode(&b)) } else { index = Int(b.read(book + 1)) }
    return index >= 0 && index < table.count ? table[index] : nil
  }

  /// A joint subband scale factor (always absolute, biased by 64).
  func jointScale(book: Int, _ b: inout NativeBits) -> Int32? {
    let index = (book < 5 ? Int(DtsCodebooks.scale[book].decode(&b)) : Int(b.read(book + 1))) + 64
    return index >= 0 && index < DtsTables.jointScale.count ? DtsTables.jointScale[index] : nil
  }

  /// Joint subband scale factors of the channels in [channels], for bands up to their source's.
  func parseJointScales(_ channels: Range<Int>, _ b: inout NativeBits) -> Bool {
    for ch in channels where jointIndex[ch] > 0 {
      jointBook[ch] = Int(b.read(3))
      guard jointBook[ch] != 7 else { return false }
    }
    for ch in channels where jointIndex[ch] > 0 {
      let source = jointIndex[ch] - 1
      for band in subbandCount[ch]..<max(subbandCount[ch], subbandCount[source]) {
        guard let s = jointScale(book: jointBook[ch], &b) else { return false }
        jointScales[ch * Self.x96Bands + band] = s
      }
    }
    return true
  }

  /// Side information of subframe [sf] (§5.5.1).
  private func parseSubframeHeader(_ h: DtsCoreHeader, _ sf: Int, _ kind: Header, base: Int,
                                   _ b: inout NativeBits) -> Bool {
    guard b.bitsLeft >= 0 else { return false }
    if kind == .core {
      subsubframes[sf] = Int(b.read(2)) + 1
      b.skip(3) // PSC: partial subsubframes only end termination frames
    }
    let channels = base..<primaryChannels
    for ch in channels {
      for band in 0..<subbandCount[ch] { predictionMode[ch * Self.x96Bands + band] = b.bit() }
    }
    for ch in channels {
      for band in 0..<subbandCount[ch] where predictionMode[ch * Self.x96Bands + band] {
        predictionVector[ch * Self.x96Bands + band] = Int(b.read(12))
      }
    }
    for ch in channels {
      let book = bitAllocationBook[ch]
      for band in 0..<vqStart[ch] {
        let abits = book < 5 ? Int(DtsCodebooks.bitAllocation[book].decode(&b)) : Int(b.read(book - 1))
        guard abits <= 26 else { return false }
        bitAllocation[ch * Self.x96Bands + band] = abits
      }
    }
    for ch in channels {
      let row = transitionIndex(sf, ch, 0)
      for band in 0..<Self.bands { transitionMode[row + band] = 0 }
      guard subsubframes[sf] > 1 else { continue }
      let book = DtsCodebooks.transient[transitionBook[ch]]
      for band in 0..<vqStart[ch] where bitAllocation[ch * Self.x96Bands + band] > 0 {
        transitionMode[row + band] = Int(book.decode(&b))
      }
    }
    for ch in channels {
      let book = scaleBook[ch], row = ch * Self.x96Bands
      var index = 0
      for band in 0..<vqStart[ch] {
        guard bitAllocation[row + band] > 0 else {
          scaleFactors[row + band * 2] = 0
          continue
        }
        guard let s0 = scale(&index, book: book, &b) else { return false }
        scaleFactors[row + band * 2] = s0
        if transitionMode[transitionIndex(sf, ch, band)] > 0 {
          guard let s1 = scale(&index, book: book, &b) else { return false }
          scaleFactors[row + band * 2 + 1] = s1
        }
      }
      for band in vqStart[ch]..<max(vqStart[ch], subbandCount[ch]) {
        guard let s0 = scale(&index, book: book, &b) else { return false }
        scaleFactors[row + band * 2] = s0
      }
    }
    guard parseJointScales(channels, &b) else { return false }
    if h.dynamicRange && kind == .core { b.skip(8) } // RANGE: dynamic range compression stays off
    if h.crcPresent { b.skip(16) }
    return true
  }

  /// Audio data of subframe [sf] (§5.6) into the subband samples at [position].
  private func parseSubframeAudio(_ h: DtsCoreHeader, _ sf: Int, _ kind: Header, base: Int, position: inout Int,
                                  lfePosition: inout Int, _ b: inout NativeBits) -> Bool {
    let samples = subsubframes[sf] * 8
    guard position + samples <= h.blocks, b.bitsLeft >= 0 else { return false }
    let channels = base..<primaryChannels

    // High-frequency VQ subbands: a vector address per band, scaled (scale / 16).
    for ch in channels {
      for band in vqStart[ch]..<max(vqStart[ch], subbandCount[ch]) {
        let vector = Int(b.read(10)) * 32
        let scale = Int64(scaleFactors[ch * Self.x96Bands + band * 2])
        let o = index(ch, band) + position
        for j in 0..<samples {
          subband[o + j] = DtsFixed.clip23((Int64(DtsTables.highFreqVQ[vector + j]) * scale + 8) >> 4)
        }
      }
    }

    // LFE: decimated 8-bit samples and their scale (step 0.035 in Q27).
    if h.lfeFlag > 0, kind == .core {
      let count = 2 * h.lfeFlag * subsubframes[sf]
      guard lfePosition + count <= lfeSamples.count else { return false }
      for i in 0..<count { lfeSamples[lfePosition + i] = b.readSigned(8) }
      let scaleIndex = Int(b.read(8))
      guard scaleIndex < DtsTables.scale7.count else { return false }
      let step = Int64(DtsFixed.mul(4_697_620, DtsTables.scale7[scaleIndex], 23))
      for i in lfePosition..<(lfePosition + count) { lfeSamples[i] = DtsFixed.clip23((Int64(lfeSamples[i]) * step) >> 4) }
      lfePosition += count
    }

    // Subsubframes: dequantized samples.
    let steps = h.rateIndex == 31 ? DtsTables.stepLossless : DtsTables.stepLossy
    var o = position
    for ssf in 0..<subsubframes[sf] {
      for ch in channels {
        guard b.bitsLeft >= 0 else { return false }
        let row = ch * Self.x96Bands
        for band in 0..<vqStart[ch] {
          let abits = bitAllocation[row + band]
          guard let huffman = extract(abits, channel: ch, &b) else { return false }
          let t = transitionMode[transitionIndex(sf, ch, band)]
          var scale = scaleFactors[row + band * 2 + (t == 0 || ssf < t ? 0 : 1)]
          if huffman { scale = DtsFixed.clip23((scaleAdjust[ch * 10 + abits - 1] * Int64(scale)) >> 22) }
          Self.dequantize(quantized, step: steps[abits], scale: scale, into: &subband, at: index(ch, band) + o,
                          residual: false)
        }
      }
      if ssf == subsubframes[sf] - 1 || h.syncEverySubsubframe {
        guard b.read(16) == 0xFFFF else { return false } // DSYNC
      }
      o += 8
    }

    // Inverse ADPCM, then joint subbands copied from their source channel.
    for ch in channels {
      for band in 0..<subbandCount[ch] where predictionMode[ch * Self.x96Bands + band] {
        Self.inverseAdpcm(&subband, at: index(ch, band) + position, count: samples,
                          vector: predictionVector[ch * Self.x96Bands + band])
      }
    }
    for ch in channels where jointIndex[ch] > 0 {
      let source = jointIndex[ch] - 1
      for band in subbandCount[ch]..<max(subbandCount[ch], subbandCount[source]) {
        Self.joint(&subband, to: index(ch, band) + position, from: index(source, band) + position, count: samples,
                   scale: jointScales[ch * Self.x96Bands + band])
      }
    }
    position = o
    return true
  }

  /// The eight quantization indexes of a band with [abits] into [quantized]; whether a Huffman book
  /// coded them (which applies the scale adjustment), or nil on an invalid block code.
  func extract(_ abits: Int, channel ch: Int, _ b: inout NativeBits) -> Bool? {
    guard abits > 0 else {
      for m in 0..<8 { quantized[m] = 0 }
      return false
    }
    if abits <= 10 {
      let books = DtsCodebooks.quant[abits], select = quantBook[ch * 10 + abits - 1]
      if select < books.count {
        let book = books[select]
        for m in 0..<8 { quantized[m] = book.decode(&b) }
        return true
      }
      if abits <= 7 { return blockCode(abits, &b) ? false : nil }
    }
    // No further encoding: two's complement words of ABITS − 3 bits.
    for m in 0..<8 { quantized[m] = b.readSigned(abits - 3) }
    return false
  }

  /// Two block codes of four elements each (C.3.2), the first element least significant; false
  /// when a code is out of range.
  func blockCode(_ abits: Int, _ b: inout NativeBits) -> Bool {
    let levels = Int32(DtsCodebooks.blockLevels[abits]), half = (levels - 1) / 2
    var rest: Int32 = 0
    for block in 0..<2 {
      var code = Int32(b.read(DtsCodebooks.blockBits[abits]))
      for m in 0..<4 {
        quantized[block * 4 + m] = code % levels - half
        code /= levels
      }
      rest |= code
    }
    return rest == 0
  }

  /// Eight samples of [quantized] × step × scale (22-bit precision, rounded) into [buffer] at [at];
  /// added to what is there when [residual].
  static func dequantize(_ quantized: [Int32], step: Int32, scale: Int32, into buffer: inout [Int32], at: Int,
                         residual: Bool) {
    var stepScale = Int64(step) * Int64(scale)
    var shift = 0
    if stepScale > 1 << 23 {
      shift = 64 - (stepScale >> 23).leadingZeroBitCount
      stepScale >>= shift
    }
    for m in 0..<8 {
      let v = DtsFixed.clip23(DtsFixed.norm(Int64(quantized[m]) * stepScale, 22 - shift))
      if residual { buffer[at + m] &+= v } else { buffer[at + m] = v }
    }
  }

  /// Inverse ADPCM: each sample adds the Q13 prediction from the four before it.
  static func inverseAdpcm(_ buffer: inout [Int32], at o: Int, count: Int, vector: Int) {
    let v = vector * 4
    let k0 = Int64(DtsTables.adpcmVQ[v]), k1 = Int64(DtsTables.adpcmVQ[v + 1])
    let k2 = Int64(DtsTables.adpcmVQ[v + 2]), k3 = Int64(DtsTables.adpcmVQ[v + 3])
    for m in o..<(o + count) {
      let p = k0 * Int64(buffer[m - 1]) + k1 * Int64(buffer[m - 2]) + k2 * Int64(buffer[m - 3]) + k3 * Int64(buffer[m - 4])
      buffer[m] = DtsFixed.clip23(buffer[m] &+ DtsFixed.clip23(DtsFixed.norm(p, 13)))
    }
  }

  /// A joint subband: the source band scaled (Q17).
  static func joint(_ buffer: inout [Int32], to: Int, from: Int, count: Int, scale: Int32) {
    for m in 0..<count { buffer[to + m] = DtsFixed.clip23(DtsFixed.mul(buffer[from + m], scale, 17)) }
  }

  // MARK: Synthesis

  /// The speaker position primary channel [ch] feeds.
  func position(ofChannel ch: Int) -> Int? {
    guard let h = header else { return nil }
    let core = DtsSpeakerMask.core[h.amode]
    if ch < core.count {
      let position = core[ch]
      guard !extensions.isDisjoint(with: .anyXxch) else { return position }
      if xxch.coreMask >> position & 1 == 1 { return position }
      if position == DtsSpeakerMask.leftSurround, xxch.coreMask >> DtsSpeakerMask.leftSide & 1 == 1 { return DtsSpeakerMask.leftSide }
      if position == DtsSpeakerMask.rightSurround, xxch.coreMask >> DtsSpeakerMask.rightSide & 1 == 1 { return DtsSpeakerMask.rightSide }
      return nil
    }
    if extensions.contains(.xch), ch == core.count { return DtsSpeakerMask.centerSurround }
    if !extensions.isDisjoint(with: .anyXxch) {
      var k = core.count
      for position in DtsSpeakerMask.centerSurround..<max(DtsSpeakerMask.centerSurround, xxch.maskBits)
      where xxch.speakerMask >> position & 1 == 1 {
        if k == ch { return position }
        k += 1
      }
    }
    return nil
  }

  /// Synthesizes the parsed frame into [output]; the frames per channel, or nil.
  @discardableResult
  func synthesize(_ mode: X96Synthesis) -> Int? {
    guard let h = header else { return nil }
    var wide = mode == .wide, x96Channels = 0
    if mode == .auto, !extensions.isDisjoint(with: .anyX96) {
      wide = true
      x96Channels = x96.channels
    }
    if wide != wideFilter {
      wideFilter = wide
      synthesis = [DtsSynthesis](repeating: DtsSynthesis(bands: wide ? 64 : 32), count: Self.maxChannels)
      lfeUpsampleLast = 0
    }
    let count = h.samples << (wide ? 1 : 0)
    for bit in 0..<32 where mask >> bit & 1 == 1 && output[bit].count != count {
      output[bit] = [Int32](repeating: 0, count: count)
    }
    let window = wide ? DtsTables.qmf64 : h.perfectFilter ? DtsTables.qmfPerfect : DtsTables.qmfNonPerfect
    for ch in 0..<primaryChannels {
      guard let position = position(ofChannel: ch), mask >> position & 1 == 1 else { return nil }
      synthesize(ch, into: position, blocks: h.blocks, high: ch < x96Channels, window: window)
    }
    if h.lfe { interpolateLfe(h, wide: wide) }
    frames = count
    outputRate = h.sampleRate << (wide ? 1 : 0)
    return count
  }

  /// The integer synthesis of primary channel [ch] into [output] at [position]; [high] adds the
  /// channel's X96 bands.
  private func synthesize(_ ch: Int, into position: Int, blocks: Int, high: Bool, window: [Int32]) {
    let n = synthesis[ch].bands
    withUnsafeTemporaryAllocation(of: Int32.self, capacity: 64) { t in
      let input = t.baseAddress!
      for i in 0..<64 { input[i] = 0 }
      window.withUnsafeBufferPointer { w in
        subband.withUnsafeBufferPointer { lo in
          x96Subband.withUnsafeBufferPointer { hi in
            output[position].withUnsafeMutableBufferPointer { o in
              for j in 0..<blocks {
                for i in 0..<32 { input[i] = lo[index(ch, i) + j] }
                if high {
                  for i in 0..<32 { input[i] &+= hi[x96Index(ch, i) + j] }
                  for i in 32..<64 { input[i] = hi[x96Index(ch, i) + j] }
                }
                synthesis[ch].run(input, window: w.baseAddress!, out: o.baseAddress! + j * n)
              }
            }
          }
        }
      }
    }
  }

  /// LFE interpolation in integer arithmetic: 64× (LFF 2, eight taps per phase) or 128× (LFF 1,
  /// four taps per phase), each a symmetric Q23 filter whose 256 stored coefficients give the
  /// lower half of the phases and, mirrored, the upper half; at 96 kHz the result is upsampled 2×.
  private func interpolateLfe(_ h: DtsCoreHeader, wide: Bool) {
    let factor = h.lfeFlag == 2 ? 64 : 128
    let decimated = h.blocks * 32 / factor
    let produced = h.samples
    let history = Self.lfeHistory
    let f = h.lfeFlag == 2 ? DtsTables.lfe : DtsTables.lfe128
    if NativeSimd.enabled {
      f.withUnsafeBufferPointer { f in
        lfeSamples.withUnsafeBufferPointer { s in
          lfeScratch.withUnsafeMutableBufferPointer { out in
            dovo_dts_lfe_interpolate(s.baseAddress!, Int32(history), Int32(decimated), f.baseAddress!, Int32(factor),
                                     out.baseAddress!)
          }
        }
      }
    } else {
      f.withUnsafeBufferPointer { f in
        lfeSamples.withUnsafeBufferPointer { s in
          lfeScratch.withUnsafeMutableBufferPointer { out in
            Self.interpolateLfeReference(s.baseAddress!, history: history, decimated: decimated, filter: f.baseAddress!,
                                         factor: factor, out: out.baseAddress!)
          }
        }
      }
    }
    // The next frame's history (copied from the top down, as the reference decoder does).
    for k in stride(from: history - 1, through: 0, by: -1) { lfeSamples[k] = lfeSamples[decimated + k] }

    let bit = DtsSpeakerMask.lfe
    output[bit].withUnsafeMutableBufferPointer { o in
      if wide {
        // 2× upsampling (two taps, Q23).
        let t0 = Int64(DtsTables.lfeUpsample[0]), t1 = Int64(DtsTables.lfeUpsample[1])
        var previous = lfeUpsampleLast
        for i in 0..<min(produced, o.count / 2) {
          let s = lfeScratch[i]
          o[2 * i] = DtsFixed.clip23(DtsFixed.norm(t0 * Int64(s) + t1 * Int64(previous), 23))
          o[2 * i + 1] = DtsFixed.clip23(DtsFixed.norm(t1 * Int64(s) + t0 * Int64(previous), 23))
          previous = s
        }
        lfeUpsampleLast = previous
      } else {
        for i in 0..<min(produced, o.count) { o[i] = lfeScratch[i] }
      }
    }
  }

  /// The Swift reference of the LFE interpolation (the kernel checks compare against it).
  static func interpolateLfeReference(_ s: UnsafePointer<Int32>, history: Int, decimated: Int, filter f: UnsafePointer<Int32>,
                                      factor: Int, out: UnsafeMutablePointer<Int32>) {
    let taps = 512 / factor, half = factor / 2
    for d in 0..<decimated {
      let cur = history + d, o = d * factor
      for j in 0..<half {
        var a: Int64 = 0, c: Int64 = 0
        for k in 0..<taps {
          let x = Int64(s[cur - k])
          a += Int64(f[j * taps + k]) * x
          c += Int64(f[255 - j * taps - k]) * x
        }
        out[o + j] = DtsFixed.clip23(DtsFixed.norm(a, 23))
        out[o + half + j] = DtsFixed.clip23(DtsFixed.norm(c, 23))
      }
    }
  }

  // MARK: Playback

  /// Turns the synthesized channels into the speaker feeds of core playback: undoes the downmix of
  /// an XCH channel into the surrounds (ES mastering) and of XXCH channels into the core, else the
  /// sum/difference coding of the front or surround pair.
  func finishPlayback() {
    guard let h = header else { return }
    let n = frames
    if h.extendedSurround, extensions.contains(.xch), h.amode >= 8 {
      let cs = output[DtsSpeakerMask.centerSurround]
      for i in 0..<n {
        let v = DtsFixed.mul(cs[i], 5_931_520, 23) // Cs × √½
        output[DtsSpeakerMask.leftSurround][i] &-= v
        output[DtsSpeakerMask.rightSurround][i] &-= v
      }
    }
    if !extensions.isDisjoint(with: .anyXxch), xxch.downmixEmbedded {
      let inverse = xxch.scaleInverse
      for bit in 0..<xxch.maskBits where xxch.coreMask >> bit & 1 == 1 {
        for i in 0..<n { output[bit][i] = DtsFixed.mul(output[bit][i], inverse, 16) }
      }
      var k = 0
      let base = DtsCoreHeader.amodeChannels[h.amode]
      for ch in base..<primaryChannels {
        guard let source = position(ofChannel: ch) else { return }
        let feed = output[source]
        for bit in 0..<xxch.maskBits where xxch.downmixMask[ch - base] >> bit & 1 == 1 {
          guard k < xxch.coefficients.count else { return }
          let coefficient = DtsFixed.mul(xxch.coefficients[k], inverse, 16)
          k += 1
          guard coefficient != 0 else { continue }
          for i in 0..<n { output[bit][i] &-= DtsFixed.mul(feed[i], coefficient, 15) }
        }
      }
    }
    if extensions.isDisjoint(with: .extraChannels) {
      if (h.frontSumDifference && h.amode > 0) || h.amode == 3 { butterfly(DtsSpeakerMask.left, DtsSpeakerMask.right) }
      if h.surroundSumDifference && h.amode >= 8 { butterfly(DtsSpeakerMask.leftSurround, DtsSpeakerMask.rightSurround) }
    }
  }

  private func butterfly(_ x: Int, _ y: Int) {
    guard mask >> x & 1 == 1, mask >> y & 1 == 1 else { return }
    for i in 0..<frames {
      let a = output[x][i], b = output[y][i]
      output[x][i] = a &+ b
      output[y][i] = a &- b
    }
  }

  /// [output] interleaved into [pcm] in [speakers] order at full scale ±1.
  func interleave() {
    let positions = DtsSpeakerMask.positions(mask)
    let width = positions.count
    if pcm.count != frames * width { pcm = [Float](repeating: 0, count: frames * width) }
    let scale = 1 / Float(8_388_608)
    for (c, position) in positions.enumerated() {
      let samples = output[position]
      for i in 0..<min(frames, samples.count) { pcm[i * width + c] = Float(DtsFixed.clip23(samples[i])) * scale }
    }
  }
}
