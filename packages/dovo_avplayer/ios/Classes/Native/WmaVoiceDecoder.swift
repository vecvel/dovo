// OWNER: NAT-09
//
// Dovo's own WMA 9 Voice decoder (docs/v1.2/player/NATIVE_ENGINE.md, step 5d): a CELP speech
// codec, mono, 8–22 kHz. A packet (block align bytes) holds superframes of three 160-sample
// frames; the last superframe of a packet continues in the next one. A superframe carries the
// frames' line spectral pairs (10 or 16, coded per frame or once as a superframe residual) and per
// frame a type that picks its block count and excitation: comfort noise, a hardcoded codebook, or
// an adaptive codebook (pitch per frame, interpolated per sample, or per block) plus fixed
// codebook pulses (pitch-adaptive windows or pulse tracks) with predicted gains. Each block's
// excitation runs through the LPC synthesis filter of its interpolated LSPs. Streams that ask for
// it get the post-filter: pitch smoothing of the residual, re-synthesis, a Wiener-style spectral
// denoiser built per half frame from the LPC envelope (vDSP real DFTs), gain control and DC
// removal.
//
// Output is Float32 mono at the stream's sample rate.

import Accelerate
import CoreMedia
import Foundation

final class WmaVoiceDecoder: NativePcmDecoder {
  let sampleRate: Double
  let channels = 1
  let outputFormat: CMAudioFormatDescription

  // Limits of the format.
  private static let frameSize = 160
  private static let halfFrame = 80
  private static let superframeSize = 480
  private static let maxLsps = 16
  private static let maxHistory = 416
  /// Bytes kept of a superframe that continues in the next packet.
  private static let cacheBytes = 256
  /// The post-filter's DFT length.
  private static let dftSize = 128
  private static let bins = dftSize / 2 + 1

  private enum Adaptive { case none, perFrame, perBlock }
  private enum Fixed: Int { case silence, hardcoded, windowPulses, pulseTracks }

  private struct FrameType {
    let blocks: Int
    let log2Blocks: Int
    let adaptive: Adaptive
    let fixed: Fixed
    /// Pulse tracks (of five) that carry a second pulse.
    let pairs: Int
  }

  /// The frame types a frame header selects (through the stream's own symbol order).
  private static let frameTypes: [FrameType] = [
    FrameType(blocks: 1, log2Blocks: 0, adaptive: .none, fixed: .silence, pairs: 0),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .none, fixed: .hardcoded, pairs: 0),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perFrame, fixed: .windowPulses, pairs: 0),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perFrame, fixed: .pulseTracks, pairs: 2),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perFrame, fixed: .pulseTracks, pairs: 5),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perFrame, fixed: .pulseTracks, pairs: 0),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perFrame, fixed: .pulseTracks, pairs: 2),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perFrame, fixed: .pulseTracks, pairs: 5),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perBlock, fixed: .pulseTracks, pairs: 0),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perBlock, fixed: .pulseTracks, pairs: 2),
    FrameType(blocks: 2, log2Blocks: 1, adaptive: .perBlock, fixed: .pulseTracks, pairs: 5),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perBlock, fixed: .pulseTracks, pairs: 0),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perBlock, fixed: .pulseTracks, pairs: 2),
    FrameType(blocks: 4, log2Blocks: 2, adaptive: .perBlock, fixed: .pulseTracks, pairs: 5),
    FrameType(blocks: 8, log2Blocks: 3, adaptive: .perBlock, fixed: .pulseTracks, pairs: 0),
    FrameType(blocks: 8, log2Blocks: 3, adaptive: .perBlock, fixed: .pulseTracks, pairs: 2),
    FrameType(blocks: 8, log2Blocks: 3, adaptive: .perBlock, fixed: .pulseTracks, pairs: 5),
  ]

  /// Code lengths of the frame header's 22 symbols, assigned in order.
  private static let frameCodeLengths: [UInt8] = [2, 2, 2, 4, 4, 4, 6, 6, 6, 8, 8, 8, 10, 10, 10, 12, 12, 12,
                                                  14, 14, 14, 14]

  // Stream parameters (from the codec-specific bytes and the sample rate).
  private let blockAlign: Int
  private let spilloverBits: Int
  private let lspCount: Int
  private let lspSecondInterp: Bool
  private let meanLsf: [Double]
  private let postfilterOn: Bool
  private let tiltCorrection: Bool
  private let dcRemoval: Bool
  /// Frame header symbol → frame type (-1: unused).
  private let symbolTypes: [Int]
  private let frameTypeVlc: NativeVlc
  private let minPitch: Int
  private let maxPitch: Int
  private let pitchBits: Int
  /// Excitation history the adaptive codebook reaches back into.
  private let historyLength: Int
  /// Per-block pitch: where the semi-logarithmic code changes resolution.
  private let blockPitchSteps: (Int, Int, Int, Int)
  private let blockPitchBits: Int
  private let blockPitchRange: Int
  private let blockDeltaBits: Int
  private let blockDeltaHalfRange: Int

  // Packet state.
  private var hasResidualLsps = false
  private let cache = NativeBitReservoir(capacity: WmaVoiceDecoder.cacheBytes)

  // Frame state.
  private var lastPitch = 40
  private var lastAdaptive = Adaptive.none
  /// (current pitch - last pitch) / 160 in 16.16 fixed point.
  private var pitchSlope = 0
  private var silenceGain: Float = 0
  private var frameCounter = 0
  private var gainErrors = [Float](repeating: 0, count: 6)
  private var blockPitch = [Int](repeating: 0, count: 8)

  // Pitch-adaptive window pulses.
  private var windowWideIndex = false
  private var windowRange = 16
  private var windowPulseCount = [0, 0]
  private var windowFirstPulse = [0, 0]
  private var windowNextPulse = 0
  private var windowMask = [UInt16](repeating: 0, count: 9)

  // The fixed codebook vector being built: pulse positions and signs.
  private var pulseX = [Int](repeating: 0, count: 10)
  private var pulseY = [Float](repeating: 0, count: 10)
  private var pulseCount = 0
  private var pulseNoRepeat = 0

  // Working memory: one Double and one Float allocation, carved up in init.
  private let doubleSlab: UnsafeMutablePointer<Double>
  private let floatSlab: UnsafeMutablePointer<Float>
  // LSPs: the previous superframe's, this superframe's three frames, the residual decoding's
  // interpolation and residuals, and the LSP → LPC scratch.
  private let prevLsps, frameLsps, residualA, residualB, lspScratch, polyP, polyQ: UnsafeMutablePointer<Double>
  private let lpcs: UnsafeMutablePointer<Float>
  // Signal buffers; excitation, synth and residual start with the history the filters reach back
  // into.
  private let excitation, synth, pulses, superframe: UnsafeMutablePointer<Float>

  // Post-filter.
  private let denoisePower: [Float]
  private let cosTable: [Float]
  private let sinTable: [Float]
  private let dctMatrix: [Float]
  private let dstMatrix: [Float]
  private let dftForward: vDSP_DFT_Setup?
  private let dftInverse: vDSP_DFT_Setup?
  private var gainMemory: Float = 0
  private var dcMemory: (Float, Float) = (0, 0)
  private var denoiseTailCount = 0
  /// The residual (speech through the inverse LPC filter) with its history, the pitch-smoothed
  /// residual, the re-synthesized half frame (after maxLsps of filter history, padded to the DFT
  /// length) and what the denoiser rings into the next half frame.
  private let residual, smoothed, resynth, denoiseTail: UnsafeMutablePointer<Float>
  private let tiltedLpcs, filterTaps: UnsafeMutablePointer<Float>
  private let specRe, specIm, tapRe, tapIm, levels, gains, angles, cepstrum, phases: UnsafeMutablePointer<Float>
  private let dftEven, dftOdd, dftOutEven, dftOutOdd: UnsafeMutablePointer<Float>

  /// Mono PCM of the packet being decoded.
  private var pcm: [Float] = []

  init?(format f: WmaFormat) {
    guard f.codec == .voice, f.extra.count >= 46, f.blockAlign > 0, f.blockAlign <= 1 << 22,
          f.sampleRate > 0, f.sampleRate < Int(Int32.max) / (256 * 37),
          let outFormat = NativePcm.format(rate: Double(f.sampleRate), speakers: [.center]),
          let flags = f.extra32(18).map(Int.init) else { return nil }
    sampleRate = Double(f.sampleRate)
    outputFormat = outFormat
    blockAlign = f.blockAlign
    spilloverBits = 3 + Self.ceilLog2(f.blockAlign)

    // Flags: bit 0 post-filter, bits 2–5 denoise strength, bit 6 tilt correction, bits 7–10 DC
    // level, bit 12 sixteen LSPs, bit 13 second interpolation set, bit 14 second mean set.
    postfilterOn = flags & 0x1 != 0
    let strength = (flags >> 2) & 0xF
    guard strength < 12 else { return nil }
    tiltCorrection = flags & 0x40 != 0
    dcRemoval = (flags >> 7) & 0xF > 8
    lspSecondInterp = flags & 0x2000 != 0
    let secondMean = flags & 0x4000 != 0 ? 1 : 0
    lspCount = flags & 0x1000 != 0 ? 16 : 10
    meanLsf = lspCount == 16 ? WmaVoiceTables.meanLsf16[secondMean] : WmaVoiceTables.meanLsf10[secondMean]

    // The frame header symbol order: 17 three-bit groups place each frame type in a group of the
    // prefix code.
    var types = [Int](repeating: -1, count: 25)
    var groupFill = [Int](repeating: 0, count: 8)
    var treeOk = true
    f.extra.withUnsafeBufferPointer { raw in
      var bits = NativeMsbBits(raw.baseAddress! + 22, count: raw.count - 22)
      for type in 0..<17 {
        let group = bits.int(3)
        guard groupFill[group] <= 3 else {
          treeOk = false
          return
        }
        types[group * 3 + groupFill[group]] = type
        groupFill[group] += 1
      }
    }
    guard treeOk else { return nil }
    symbolTypes = types
    frameTypeVlc = NativeVlc(lengthsInOrder: Self.frameCodeLengths, symbols: (0..<22).map { Int32($0) }, bits: 7)

    // Pitch ranges: 2.5 ms to 18.5 ms.
    let rate = f.sampleRate
    minPitch = ((rate << 8) / 400 + 50) >> 8
    maxPitch = ((rate << 8) * 37 / 2000 + 50) >> 8
    let range = maxPitch - minPitch
    guard range > 0, minPitch >= 1, maxPitch + 8 <= Self.maxHistory else { return nil }
    pitchBits = Self.ceilLog2(range)
    historyLength = maxPitch + 8
    let steps = (minPitch, (range * 25) >> 6, (range * 44) >> 6, maxPitch - 1)
    blockPitchSteps = steps
    blockDeltaHalfRange = (range >> 3) & ~0xF
    blockDeltaBits = 1 + Self.ceilLog2(blockDeltaHalfRange)
    blockPitchRange = steps.2 + steps.3 + 1 + 2 * (steps.1 - 2 * minPitch)
    blockPitchBits = Self.ceilLog2(blockPitchRange)
    guard blockDeltaHalfRange > 0, blockPitchRange - blockDeltaHalfRange >= blockDeltaHalfRange else { return nil }

    // Post-filter tables: the denoiser's level curve for this strength, the phase lookup (511
    // steps of π/512 around zero) and the cosine / sine transforms of the phase computation.
    let exponent = 0.025 * Double(strength + 1)
    denoisePower = (0..<64).map { Float(pow((Double($0) + 6.9) / 64, exponent)) }
    cosTable = (0..<511).map { Float(sin((255.5 - Double(abs($0 - 255))) * Double.pi / 512)) }
    sinTable = (0..<511).map { i in
      let k = i - 255, value = Float(sin((Double(abs(k)) + 0.5) * Double.pi / 512))
      return k < 0 ? -value : value
    }
    if postfilterOn {
      dctMatrix = Self.cosineMatrix()
      dstMatrix = Self.sineMatrix()
      guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(Self.dftSize), .FORWARD),
            let inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(Self.dftSize), .INVERSE) else { return nil }
      dftForward = forward
      dftInverse = inverse
    } else {
      dctMatrix = []
      dstMatrix = []
      dftForward = nil
      dftInverse = nil
    }
    let lsps = Self.maxLsps, half = Self.halfFrame, bins = Self.bins, dft = Self.dftSize
    let doubleSizes = [lsps, 3 * lsps, 2 * lsps, 2 * lsps, lsps, lsps / 2 + 1, lsps / 2 + 1]
    doubleSlab = .allocate(capacity: doubleSizes.reduce(0, +))
    doubleSlab.initialize(repeating: 0, count: doubleSizes.reduce(0, +))
    var d = doubleSlab
    func doubles(_ n: Int) -> UnsafeMutablePointer<Double> {
      defer { d += n }
      return d
    }
    (prevLsps, frameLsps) = (doubles(lsps), doubles(3 * lsps))
    (residualA, residualB) = (doubles(2 * lsps), doubles(2 * lsps))
    (lspScratch, polyP, polyQ) = (doubles(lsps), doubles(lsps / 2 + 1), doubles(lsps / 2 + 1))

    let floatSizes = [lsps, Self.maxHistory + Self.superframeSize + 16, lsps + Self.superframeSize, half,
                      Self.superframeSize, Self.maxHistory + Self.superframeSize, half, lsps + dft + 2,
                      Self.frameSize, dft, dft]
      + [Int](repeating: bins, count: 9) + [Int](repeating: dft / 2, count: 4)
    floatSlab = .allocate(capacity: floatSizes.reduce(0, +))
    floatSlab.initialize(repeating: 0, count: floatSizes.reduce(0, +))
    var f = floatSlab
    func floats(_ n: Int) -> UnsafeMutablePointer<Float> {
      defer { f += n }
      return f
    }
    lpcs = floats(lsps)
    excitation = floats(Self.maxHistory + Self.superframeSize + 16)
    synth = floats(lsps + Self.superframeSize)
    pulses = floats(half)
    superframe = floats(Self.superframeSize)
    residual = floats(Self.maxHistory + Self.superframeSize)
    smoothed = floats(half)
    resynth = floats(lsps + dft + 2)
    denoiseTail = floats(Self.frameSize)
    (tiltedLpcs, filterTaps) = (floats(dft), floats(dft))
    (specRe, specIm, tapRe, tapIm) = (floats(bins), floats(bins), floats(bins), floats(bins))
    (levels, gains, angles, cepstrum, phases) = (floats(bins), floats(bins), floats(bins), floats(bins), floats(bins))
    (dftEven, dftOdd, dftOutEven, dftOutOdd) = (floats(dft / 2), floats(dft / 2), floats(dft / 2), floats(dft / 2))
    pcm.reserveCapacity(Self.superframeSize * 8)
    reset()
  }

  deinit {
    if let dftForward { vDSP_DFT_DestroySetup(dftForward) }
    if let dftInverse { vDSP_DFT_DestroySetup(dftInverse) }
    doubleSlab.deallocate()
    floatSlab.deallocate()
  }

  /// ⌈log2(v)⌉ (0 for v ≤ 1).
  private static func ceilLog2(_ v: Int) -> Int { v <= 1 ? 0 : Int.bitWidth - (v - 1).leadingZeroBitCount }

  /// The 64-point cosine transform (type I, period 126, scaled by 1/64) that turns the log gains
  /// into a cepstrum.
  private static func cosineMatrix() -> [Float] {
    var m = [Float](repeating: 0, count: 64 * 64)
    for k in 0..<64 {
      for n in 0..<64 {
        let weight: Double = n == 0 || n == 63 ? 1 : 2
        m[k * 64 + n] = Float(weight * cos(Double.pi * Double(n * k) / 63) / 64)
      }
    }
    return m
  }

  /// The 64-point sine transform (type I, period 130, scaled by 1/64) that turns the cepstrum into
  /// phases, plus a 65th row: the format's alternating phase term, a sine sum over the cepstrum
  /// with the odd terms at full weight.
  private static func sineMatrix() -> [Float] {
    var m = [Float](repeating: 0, count: 65 * 64)
    for k in 0..<64 {
      for n in 0..<64 {
        m[k * 64 + n] = Float(2 * sin(Double.pi * Double((n + 1) * (k + 1)) / 65) / 64)
      }
    }
    for n in 0..<64 {
      let a = Double.pi / 65
      m[64 * 64 + n] = Float(n & 1 == 1 ? -2 * sin(a * Double(n + 1)) : cos(a * Double(n + 2)) - cos(a * Double(n)))
    }
    return m
  }

  func reset() {
    resetHistory()
    lastPitch = 40
    lastAdaptive = .none
    pitchSlope = 0
    silenceGain = 0
    frameCounter = 0
    windowNextPulse = 0
    denoiseTailCount = 0
    // Until the first spectral filter is built the denoiser passes the signal through.
    vDSP_vclr(filterTaps, 1, vDSP_Length(Self.dftSize))
    filterTaps[0] = 1.0 / 64
  }

  /// Forgets the signal history (a seek, or a bitstream error that leaves it unusable).
  private func resetHistory() {
    gainMemory = 0
    cache.reset()
    for n in 0..<lspCount { prevLsps[n] = Double.pi * Double(n + 1) / Double(lspCount + 1) }
    vDSP_vclr(excitation, 1, vDSP_Length(Self.maxHistory))
    vDSP_vclr(synth, 1, vDSP_Length(Self.maxLsps))
    for i in 0..<6 { gainErrors[i] = 0 }
    vDSP_vclr(resynth, 1, vDSP_Length(Self.maxLsps))
    dcMemory = (0, 0)
    vDSP_vclr(residual, 1, vDSP_Length(Self.maxHistory))
    vDSP_vclr(denoiseTail, 1, vDSP_Length(Self.frameSize))
  }

  // MARK: - Packets

  func decode(_ packet: Data, ptsNs: Int64) -> CMSampleBuffer? {
    pcm.removeAll(keepingCapacity: true)
    packet.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        let size = min(blockAlign, raw.count - offset)
        decodePacket(base + offset, size)
        offset += size
      }
    }
    guard !pcm.isEmpty else { return nil }
    return pcm.withUnsafeBufferPointer {
      NativePcm.sample($0, frames: pcm.count, format: outputFormat, ptsNs: ptsNs)
    }
  }

  /// One packet: a header (sequence number, LSP mode, superframe count, how many bits finish the
  /// previous packet's last superframe), then the superframes that start here.
  private func decodePacket(_ buf: UnsafePointer<UInt8>, _ size: Int) {
    var gb = NativeMsbBits(buf, count: size)
    gb.skip(4)
    hasResidualLsps = gb.bit()
    var superframes = 0, count = 0
    repeat {
      guard gb.bitsLeft >= 6 + spilloverBits else {
        cache.reset()
        return
      }
      count = gb.int(6)
      superframes += count
    } while count == 0x3F
    let spillover = gb.int(spilloverBits)
    let headerEnd = gb.position

    // Finish the superframe the previous packet began.
    if cache.bitCount > 0 {
      let tail = min(spillover, gb.bitsLeft)
      if cache.fits(tail) { cache.append(&gb, tail) }
      var reader = cache.reader(from: 0)
      _ = decodeSuperframe(&reader)
    }
    cache.reset()
    gb.seek(toBit: headerEnd + spillover)

    for index in 0..<superframes {
      if index < superframes - 1 {
        guard decodeSuperframe(&gb) else { return }
      } else {
        // The last one continues in the next packet: keep what is here.
        let left = gb.bitsLeft
        if left > 0, cache.fits(left) { cache.append(&gb, left) }
      }
    }
  }

  // MARK: - Superframes

  /// One superframe: up to 480 samples into [pcm]; false on a bitstream error.
  private func decodeSuperframe(_ gb: inout NativeMsbBits) -> Bool {
    // The first bit tells speech from music superframes (WMA Professional coding inside the voice
    // stream, which encoders do not produce in practice).
    guard gb.bit() else { return false }
    var samples = Self.superframeSize
    if gb.bit() {
      samples = gb.int(12)
      guard samples <= Self.superframeSize else { return false }
    }
    let n = lspCount
    if hasResidualLsps {
      // One set for the superframe: the last frame's LSPs coded on their own, the first two as
      // residuals against an interpolation from the previous superframe.
      for i in 0..<n { lspScratch[i] = prevLsps[i] - meanLsf[i] }
      decodeResidualLsps(&gb, last: frameLsps + 2 * Self.maxLsps)
      for i in 0..<n {
        frameLsps[i] = meanLsf[i] + residualA[i] - residualB[2 * i]
        frameLsps[Self.maxLsps + i] = meanLsf[i] + residualA[n + i] - residualB[2 * i + 1]
        frameLsps[2 * Self.maxLsps + i] += meanLsf[i]
      }
      for frame in 0..<3 { stabilize(frameLsps + frame * Self.maxLsps) }
    }
    for frame in 0..<3 {
      let lsps = frameLsps + frame * Self.maxLsps
      if !hasResidualLsps {
        decodeIndependentLsps(&gb, into: lsps)
        for i in 0..<n { lsps[i] += meanLsf[i] }
        stabilize(lsps)
      }
      let previous = frame == 0 ? UnsafePointer(prevLsps) : UnsafePointer(lsps - Self.maxLsps)
      guard decodeFrame(&gb, index: frame, lsps: lsps, previous: previous) else { return false }
    }
    // Optional statistics the decoder does not need.
    if gb.bit() {
      let words = gb.int(4) + 1
      gb.skip(10 * words)
    }
    guard !gb.exhausted else {
      resetHistory()
      return false
    }

    // Keep the tails as the next superframe's history.
    memcpy(prevLsps, frameLsps + 2 * Self.maxLsps, n * MemoryLayout<Double>.size)
    memmove(synth, synth + Self.superframeSize, Self.maxLsps * MemoryLayout<Float>.size)
    memmove(excitation, excitation + Self.superframeSize, historyLength * MemoryLayout<Float>.size)
    if postfilterOn {
      memmove(residual, residual + Self.superframeSize, historyLength * MemoryLayout<Float>.size)
    }
    pcm.append(contentsOf: UnsafeBufferPointer(start: superframe, count: samples))
    return true
  }

  // MARK: - LSPs

  /// A multi-stage vector quantizer: each stage's index width (its vectors follow the previous
  /// stage's in the table) and the first of its steps / offsets in the scale and base tables.
  private struct LspQuantizer {
    let table: [UInt8]
    let count: Int
    let widths: [Int]
    let scale: [Double]
    let basePi: [Double]
    let firstStage: Int
  }

  private static let lsp10Independent = LspQuantizer(
    table: WmaVoiceTables.lsp10Independent, count: 10, widths: [8, 6, 5, 5],
    scale: WmaVoiceTables.lsp10IndependentScale, basePi: WmaVoiceTables.lsp10IndependentBase, firstStage: 0)
  /// 16 LSPs on their own: LSPs 0–4, 5–9 and 10–15 quantized apart.
  private static let lsp16Independent = [
    LspQuantizer(table: WmaVoiceTables.lsp16Independent1, count: 5, widths: [8, 6],
                 scale: WmaVoiceTables.lsp16IndependentScale, basePi: WmaVoiceTables.lsp16IndependentBase,
                 firstStage: 0),
    LspQuantizer(table: WmaVoiceTables.lsp16Independent2, count: 5, widths: [7, 6],
                 scale: WmaVoiceTables.lsp16IndependentScale, basePi: WmaVoiceTables.lsp16IndependentBase,
                 firstStage: 2),
    LspQuantizer(table: WmaVoiceTables.lsp16Independent3, count: 6, widths: [7],
                 scale: WmaVoiceTables.lsp16IndependentScale, basePi: WmaVoiceTables.lsp16IndependentBase,
                 firstStage: 4),
  ]
  private static let lsp10Residual = LspQuantizer(
    table: WmaVoiceTables.lsp10Residual, count: 20, widths: [7, 6, 6],
    scale: WmaVoiceTables.lsp10ResidualScale, basePi: WmaVoiceTables.lsp10ResidualBase, firstStage: 0)
  /// 16-LSP residuals: values 0–9, 10–19 and 20–31 quantized apart.
  private static let lsp16Residual = [
    LspQuantizer(table: WmaVoiceTables.lsp16Residual1, count: 10, widths: [7],
                 scale: WmaVoiceTables.lsp16ResidualScale, basePi: WmaVoiceTables.lsp16ResidualBase, firstStage: 0),
    LspQuantizer(table: WmaVoiceTables.lsp16Residual2, count: 10, widths: [7],
                 scale: WmaVoiceTables.lsp16ResidualScale, basePi: WmaVoiceTables.lsp16ResidualBase, firstStage: 1),
    LspQuantizer(table: WmaVoiceTables.lsp16Residual3, count: 12, widths: [7],
                 scale: WmaVoiceTables.lsp16ResidualScale, basePi: WmaVoiceTables.lsp16ResidualBase, firstStage: 2),
  ]

  /// Sets out[m] = Σ over the stages of base + step × vector[m], each stage's vector index read
  /// in turn.
  private static func dequantize(_ gb: inout NativeMsbBits, _ q: LspQuantizer, into out: UnsafeMutablePointer<Double>) {
    for m in 0..<q.count { out[m] = 0 }
    var start = 0
    for (k, width) in q.widths.enumerated() {
      let index = gb.int(width)
      let step = q.scale[q.firstStage + k], base = Double.pi * q.basePi[q.firstStage + k]
      let entry = start + index * q.count
      for m in 0..<q.count { out[m] += base + step * Double(q.table[entry + m]) }
      start += (1 << width) * q.count
    }
  }

  private func decodeIndependentLsps(_ gb: inout NativeMsbBits, into lsps: UnsafeMutablePointer<Double>) {
    if lspCount == 10 {
      Self.dequantize(&gb, Self.lsp10Independent, into: lsps)
    } else {
      Self.dequantize(&gb, Self.lsp16Independent[0], into: lsps)
      Self.dequantize(&gb, Self.lsp16Independent[1], into: lsps + 5)
      Self.dequantize(&gb, Self.lsp16Independent[2], into: lsps + 10)
    }
  }

  /// The superframe's LSPs: the last frame's into [last]; the interpolation towards the previous
  /// superframe ([lspScratch], mean removed) into [residualA] (frame 0, then frame 1) and the
  /// residuals, interleaved per LSP, into [residualB].
  private func decodeResidualLsps(_ gb: inout NativeMsbBits, last: UnsafeMutablePointer<Double>) {
    let n = lspCount
    decodeIndependentLsps(&gb, into: last)
    let interp = gb.int(5)
    let weights: [Float]
    if n == 10 {
      weights = lspSecondInterp ? WmaVoiceTables.lsp10InterpB : WmaVoiceTables.lsp10InterpA
    } else {
      weights = lspSecondInterp ? WmaVoiceTables.lsp16InterpB : WmaVoiceTables.lsp16InterpA
    }
    for i in 0..<n {
      let delta = lspScratch[i] - last[i]
      residualA[i] = Double(weights[(interp * 2) * n + i]) * delta + last[i]
      residualA[n + i] = Double(weights[(interp * 2 + 1) * n + i]) * delta + last[i]
    }
    if n == 10 {
      Self.dequantize(&gb, Self.lsp10Residual, into: residualB)
    } else {
      Self.dequantize(&gb, Self.lsp16Residual[0], into: residualB)
      Self.dequantize(&gb, Self.lsp16Residual[1], into: residualB + 10)
      Self.dequantize(&gb, Self.lsp16Residual[2], into: residualB + 20)
    }
  }

  /// Keeps the LSFs inside (0, π), at least 0.0125 π apart and in ascending order.
  private func stabilize(_ lsps: UnsafeMutablePointer<Double>) {
    let n = lspCount
    lsps[0] = max(lsps[0], 0.0015 * Double.pi)
    for i in 1..<n { lsps[i] = max(lsps[i], lsps[i - 1] + 0.0125 * Double.pi) }
    lsps[n - 1] = min(lsps[n - 1], 0.9985 * Double.pi)
    for i in 1..<n where lsps[i] < lsps[i - 1] {
      // Out of order (only possible through the upper clamp): one insertion sort pass.
      for m in 1..<n {
        let value = lsps[m]
        var l = m - 1
        while l >= 0, lsps[l] > value {
          lsps[l + 1] = lsps[l]
          l -= 1
        }
        lsps[l + 1] = value
      }
      break
    }
  }

  /// LSFs → LPC coefficients (the filter 1 + Σ a[i] z^-(i+1)) via the sum and difference
  /// polynomials of the LSPs (cosines of [lsfs], which the caller has already taken).
  private func lspToLpc(_ lsp: UnsafePointer<Double>, into lpc: UnsafeMutablePointer<Float>) {
    let half = lspCount / 2
    func polynomial(_ first: Int, _ f: UnsafeMutablePointer<Double>) {
      f[0] = 1
      f[1] = -2 * lsp[first]
      guard half >= 2 else { return }
      for i in 2...half {
        let v = -2 * lsp[first + 2 * (i - 1)]
        f[i] = v * f[i - 1] + 2 * f[i - 2]
        var j = i - 1
        while j > 1 {
          f[j] += f[j - 1] * v + f[j - 2]
          j -= 1
        }
        f[1] += v
      }
    }
    polynomial(0, polyP)
    polynomial(1, polyQ)
    for k in stride(from: half - 1, through: 0, by: -1) {
      let p = polyP[k + 1] + polyP[k], q = polyQ[k + 1] - polyQ[k]
      lpc[k] = Float(0.5 * (p + q))
      lpc[2 * half - 1 - k] = Float(0.5 * (p - q))
    }
  }

  /// The LPCs at fraction [t] between [previous] and [lsps].
  private func interpolatedLpcs(_ lsps: UnsafePointer<Double>, _ previous: UnsafePointer<Double>, at t: Double) {
    for i in 0..<lspCount { lspScratch[i] = cos(previous[i] + t * (lsps[i] - previous[i])) }
    lspToLpc(lspScratch, into: lpcs)
  }

  // MARK: - Frames

  /// One 160-sample frame into [superframe] at [index] × 160.
  private func decodeFrame(_ gb: inout NativeMsbBits, index: Int, lsps: UnsafePointer<Double>,
                           previous: UnsafePointer<Double>) -> Bool {
    let symbol = frameTypeVlc.read(&gb)
    guard symbol >= 0, Int(symbol) < symbolTypes.count, symbolTypes[Int(symbol)] >= 0 else { return false }
    let type = Self.frameTypes[symbolTypes[Int(symbol)]]
    let blockSize = Self.frameSize / type.blocks
    blockPitch[0] = Int.max

    // Per-frame pitch: the pitch at the frame's end, moving linearly from the previous frame's.
    var framePitch = 0
    if type.adaptive == .perFrame {
      framePitch = min(minPitch + gb.int(pitchBits), maxPitch - 1)
      if lastAdaptive == .none || 20 * abs(framePitch - lastPitch) > framePitch + lastPitch {
        lastPitch = framePitch
      }
      let span = type.blocks << 1
      for n in 0..<type.blocks {
        let w = 2 * n + 1
        blockPitch[n] = (w * framePitch + (span - w) * lastPitch + type.blocks) >> (type.log2Blocks + 1)
      }
      pitchSlope = (framePitch - lastPitch) * (1 << 16) / Self.frameSize
    }

    switch type.fixed {
    case .silence:
      silenceGain = WmaVoiceTables.silenceGain[gb.int(8)]
    case .windowPulses:
      guard decodeWindowPositions(&gb) else { return false }
    default:
      break
    }

    var lastCode = 0
    for n in 0..<type.blocks {
      var pitchQ2 = 0
      switch type.adaptive {
      case .perBlock:
        // The first block's pitch is absolute, the others a delta from it; the code is
        // semi-logarithmic (quarter, half, then whole samples).
        var code = n == 0 ? gb.int(blockPitchBits) : lastCode - blockDeltaHalfRange + gb.int(blockDeltaBits)
        lastCode = min(max(code, blockDeltaHalfRange), blockPitchRange - blockDeltaHalfRange)
        let s = blockPitchSteps
        let t1 = (s.1 - s.0) << 2, t2 = (s.2 - s.1) << 1, t3 = s.3 - s.2 + 1
        if code < t1 {
          pitchQ2 = (s.0 << 2) + code
        } else {
          code -= t1
          if code < t2 {
            pitchQ2 = (s.1 << 2) + (code << 1)
          } else {
            code -= t2
            pitchQ2 = code < t3 ? (s.2 + code) << 2 : s.3 << 2
          }
        }
        blockPitch[n] = pitchQ2 >> 2
      case .perFrame:
        pitchQ2 = blockPitch[n] << 2
      case .none:
        pitchQ2 = 0
      }
      let offset = index * Self.frameSize + n * blockSize
      guard decodeBlock(&gb, type: type, index: n, size: blockSize, pitchQ2: pitchQ2,
                        excitation: excitation + historyLength + offset) else { return false }
      interpolatedLpcs(lsps, previous, at: Double(Float(Double(n) + 0.5) / Float(type.blocks)))
      Self.synthesize(synth + Self.maxLsps + offset, lpcs, excitation + historyLength + offset, blockSize, lspCount)
    }

    let out = superframe + index * Self.frameSize
    let speech = synth + Self.maxLsps + index * Self.frameSize
    if postfilterOn {
      if type.fixed.rawValue >= Fixed.windowPulses.rawValue, blockPitch[0] == Int.max { return false }
      let tail = residual + historyLength + index * Self.frameSize
      interpolatedLpcs(lsps, previous, at: 0.5)
      postfilter(speech, out, residual: tail, fixed: type.fixed, pitch: blockPitch[0])
      interpolatedLpcs(lsps, previous, at: 1)
      postfilter(speech + Self.halfFrame, out + Self.halfFrame, residual: tail + Self.halfFrame, fixed: type.fixed,
                 pitch: blockPitch[0])
    } else {
      memcpy(out, speech, Self.frameSize * MemoryLayout<Float>.size)
    }

    frameCounter += 1
    if frameCounter >= 0xFFFF { frameCounter -= 0xFFFF }
    lastAdaptive = type.adaptive
    switch type.adaptive {
    case .none: lastPitch = 0
    case .perFrame: lastPitch = framePitch
    case .perBlock: lastPitch = blockPitch[type.blocks - 1]
    }
    return true
  }

  /// out[n] = in[n] - Σ a[i] out[n - 1 - i] (out has [order] samples of history before it).
  private static func synthesize(_ out: UnsafeMutablePointer<Float>, _ a: UnsafePointer<Float>,
                                 _ input: UnsafePointer<Float>, _ count: Int, _ order: Int) {
    for n in 0..<count {
      var v = input[n]
      for i in 0..<order { v -= a[i] * out[n - 1 - i] }
      out[n] = v
    }
  }

  /// out[n] = in[n] + Σ a[i] in[n - 1 - i] (the inverse filter: speech back to its residual).
  private static func analyze(_ out: UnsafeMutablePointer<Float>, _ a: UnsafePointer<Float>,
                              _ input: UnsafePointer<Float>, _ count: Int, _ order: Int) {
    for n in 0..<count {
      var v = input[n]
      for i in 0..<order { v += a[i] * input[n - 1 - i] }
      out[n] = v
    }
  }

  // MARK: - Blocks

  /// One block's excitation into [exc]; false on a bitstream error.
  private func decodeBlock(_ gb: inout NativeMsbBits, type: FrameType, index: Int, size: Int, pitchQ2: Int,
                           excitation exc: UnsafeMutablePointer<Float>) -> Bool {
    if type.adaptive == .none {
      // Comfort noise (a pseudo-random stretch of the fixed codebook at the frame's gain) or a
      // coded stretch with its own gain.
      let start: Int, gain: Float
      if type.fixed == .silence {
        start = Self.noiseStart(frame: frameCounter, block: index, size: size)
        gain = silenceGain
      } else {
        start = gb.int(8)
        gain = WmaVoiceTables.hardcodedGain[gb.int(6)]
      }
      for i in 0..<6 { gainErrors[i] = 0 }
      fillFromCodebook(exc, start: start, count: size, gain: gain)
      return true
    }

    let pitchLag = pitchQ2 >> 2
    guard pitchLag > 0, pitchLag + 8 <= historyLength, size <= Self.halfFrame else { return false }
    vDSP_vclr(pulses, 1, vDSP_Length(size))
    pulseCount = 0
    pulseNoRepeat = 0
    if type.fixed == .windowPulses {
      decodeWindowPulses(&gb, block: index, pitchLag: pitchLag)
      guard decodeWindowExtraPulse(&gb, block: index, pitchLag: pitchLag) else {
        // No free position left: conceal the block with comfort noise and skip its gain index
        // and sign.
        fillFromCodebook(exc, start: Self.noiseStart(frame: frameCounter, block: index, size: size), count: size,
                         gain: silenceGain)
        gb.skip(8)
        return true
      }
    } else {
      // Five interleaved tracks, one pulse each (two on the first [pairs] tracks); the second
      // pulse's sign follows from the order of the positions.
      let positionBits = 5 - type.log2Blocks
      pulseNoRepeat = -1
      for track in 0..<5 {
        let sign: Float = gb.bit() ? 1 : -1
        let first = gb.int(positionBits)
        addPulse(track + 5 * first, sign)
        if track < type.pairs {
          let second = gb.int(positionBits)
          addPulse(track + 5 * second, first < second ? -sign : sign)
        }
      }
    }
    // Place the pulses, repeated at the pitch lag unless marked otherwise.
    for i in 0..<pulseCount {
      var x = pulseX[i]
      let repeats = (pulseNoRepeat >> i) & 1 == 0
      guard x >= 0, x < size else { continue }
      repeat {
        pulses[x] += pulseY[i]
        x += pitchLag
      } while x < size && repeats
    }

    // Gains: the adaptive gain from the codebook, the fixed gain predicted from the previous
    // blocks' errors (in the log domain) and corrected by the codebook.
    let gainIndex = gb.int(7)
    var prediction: Float = 0
    WmaVoiceTables.gainPrediction.withUnsafeBufferPointer { w in
      gainErrors.withUnsafeBufferPointer { e in vDSP_dotpr(e.baseAddress!, 1, w.baseAddress!, 1, &prediction, 6) }
    }
    let correction = WmaVoiceTables.fixedGainLog[gainIndex]
    let fixedGain = expf(Float(Double(prediction) - 5.2409161640 + Double(correction)))
    let adaptiveGain = WmaVoiceTables.adaptiveGain[gainIndex]
    let error = min(max(correction, -2.9957322736), 1.6094379124)
    let weight = 8 >> type.log2Blocks
    for i in stride(from: 5, through: weight, by: -1) { gainErrors[i] = gainErrors[i - weight] }
    for i in 0..<weight { gainErrors[i] = error }

    // The adaptive codebook: the past excitation at the pitch lag.
    if type.adaptive == .perFrame {
      // The lag moves sample by sample; each run of equal integer lag uses one fractional phase.
      var n = 0
      while n < size {
        let position = index * size + n
        let lagQ16 = (lastPitch << 16) + pitchSlope * position
        let lag = (lagQ16 + 0x6FFF) >> 16
        let phaseQ16 = ((lag << 16) - lagQ16) * 8 + 0x58000
        let phase = min(max(phaseQ16 >> 16, 1), 8)
        var run = size
        if pitchSlope != 0 {
          let next = pitchSlope > 0 ? phaseQ16 & ~0xFFFF : (phaseQ16 + 0x10000) & ~0xFFFF
          run = min(max((phaseQ16 - next) / pitchSlope / 8, 1), size - n)
        }
        guard lag > 0, lag + 9 <= historyLength else { return false }
        Self.interpolate(exc + n, exc + n - lag, WmaVoiceTables.pitchInterpFrame, precision: 17, phase: phase,
                         taps: 9, count: run)
        n += run
      }
    } else {
      let phase = pitchQ2 & 3
      if phase != 0 {
        Self.interpolate(exc, exc - pitchLag, WmaVoiceTables.pitchInterpBlock, precision: 4, phase: phase, taps: 8,
                         count: size)
      } else {
        for i in 0..<size { exc[i] = exc[i - pitchLag] }
      }
    }
    var a = adaptiveGain, b = fixedGain
    vDSP_vsmsma(exc, 1, &a, pulses, 1, &b, exc, 1, vDSP_Length(size))
    return true
  }

  private func addPulse(_ x: Int, _ y: Float) {
    guard pulseCount < pulseX.count else { return }
    pulseX[pulseCount] = x
    pulseY[pulseCount] = y
    pulseCount += 1
  }

  private func fillFromCodebook(_ out: UnsafeMutablePointer<Float>, start: Int, count: Int, gain: Float) {
    let book = WmaVoiceTables.fixedCodebook
    for i in 0..<count { out[i] = start + i < book.count ? book[start + i] * gain : 0 }
  }

  /// The comfort noise start in the 1000-entry codebook: a hash of the frame counter and block.
  private static func noiseStart(frame: Int, block: Int, size: Int) -> Int {
    var x = UInt32(block * 1877 + frame)
    if x >= 0xFFFF { x -= 0xFFFF }
    let (whole, fraction) = noiseDivisors[Int(x % 9)]
    let z = UInt16(truncatingIfNeeded: x &* whole &+ UInt32(truncatingIfNeeded: (UInt64(x) * UInt64(fraction)) >> 32))
    return Int(z) % (1000 - size)
  }

  /// x × 49995 / (5 (x mod 9) + 6) as a whole part and a 32-bit reciprocal fraction per divisor.
  private static let noiseDivisors: [(UInt32, UInt32)] = (0..<9).map { k in
    let d = UInt64(5 * k + 6)
    let reciprocal = ((UInt64(1) << 32) + d - 1) / d
    return (UInt32(49995 / d), UInt32(truncatingIfNeeded: (49995 % d) * reciprocal))
  }

  /// Fractional delay: out[n] = Σ in[n + i] c[i·precision + phase] + in[n - 1 - i] c[(i + 1)·precision - phase].
  private static func interpolate(_ out: UnsafeMutablePointer<Float>, _ input: UnsafePointer<Float>, _ c: [Float],
                                  precision: Int, phase: Int, taps: Int, count: Int) {
    c.withUnsafeBufferPointer { c in
      for n in 0..<count {
        var v: Float = 0
        var idx = 0
        for i in 0..<taps {
          v += input[n + i] * c[idx + phase]
          idx += precision
          v += input[n - i - 1] * c[idx - phase]
        }
        out[n] = v
      }
    }
  }

  // MARK: - Pitch-adaptive window pulses

  /// Where the window pulses start, and how many fall into each of the frame's two blocks.
  private func decodeWindowPositions(_ gb: inout NativeMsbBits) -> Bool {
    let p0 = blockPitch[0], p1 = blockPitch[1]
    guard p0 > 0, p1 > 0 else { return false }
    var code = gb.int(6)
    windowWideIndex = false
    if code >= 54 {
      windowWideIndex = true
      code += (code - 54) * 3 + gb.int(2)
    }
    let start = WmaVoiceTables.pulseStart[code]
    windowRange = min(p0, p1) > 32 ? 24 : 16
    var offset = start
    while offset < 0 { offset += p0 }
    windowPulseCount[0] = (p0 - 1 + Self.halfFrame - offset) / p0
    windowFirstPulse[0] = offset - windowRange / 2
    offset += windowPulseCount[0] * p0
    windowPulseCount[1] = (p1 - 1 + Self.frameSize - offset) / p1
    windowFirstPulse[1] = offset - (Self.frameSize + windowRange) / 2
    // Continuing from before a block: move back to its start (allowing for the spread).
    if start < Self.halfFrame {
      while windowFirstPulse[1] - p1 + windowRange > 0 { windowFirstPulse[1] -= p1 }
      if start < 0 {
        while windowFirstPulse[0] - p0 + windowRange > 0 { windowFirstPulse[0] -= p0 }
      }
    }
    return true
  }

  /// The block's window pulses: three or four signed pulses spread around the first position (or,
  /// with no window in the block, a pulse pair).
  private func decodeWindowPulses(_ gb: inout NativeMsbBits, block: Int, pitchLag: Int) {
    var value = gb.int(12 - (windowWideIndex && block == 0 ? 2 : 0))
    if windowPulseCount[block] > 0 {
      let wide = windowRange == 24
      let count = wide ? 3 : 4, signBit = wide ? 8 : 4, indexMask = wide ? 7 : 3, shift = wide ? 4 : 3
      for n in stride(from: count - 1, through: 0, by: -1) {
        var x = (value & indexMask) * count + n + windowFirstPulse[block]
        while x < 0 { x += pitchLag }
        if x < Self.halfFrame { addPulse(x, value & signBit != 0 ? -1 : 1) }
        value >>= shift
      }
    } else {
      let code = (value & 0x1FF) >> 1
      let delta: Int, position: Int
      if code < 79 {
        (delta, position) = (1, code + 1)
      } else if code < 156 {
        (delta, position) = (3, code + 1 - 77)
      } else if code < 231 {
        (delta, position) = (5, code + 1 - 152)
      } else {
        (delta, position) = (7, code + 1 - 225)
      }
      let sign: Float = value & 0x200 != 0 ? -1 : 1
      pulseNoRepeat |= 3 << pulseCount
      addPulse(position - delta, sign)
      addPulse(position, value & 1 != 0 ? -sign : sign)
    }
  }

  /// One more pulse at the n-th position the window pulses leave free; false when none is left.
  private func decodeWindowExtraPulse(_ gb: inout NativeMsbBits, block: Int, pitchLag: Int) -> Bool {
    var pulseAt = windowFirstPulse[block]
    let hasWindows = windowPulseCount[block] > 0
    if hasWindows {
      while pulseAt + windowRange < 1 { pulseAt += pitchLag }
    }
    let range: Int
    if windowPulseCount[0] > 0 {
      if block == 0 {
        range = 32
      } else {
        range = 8
        if hasWindows { pulseAt = windowNextPulse }
      }
    } else {
      range = 16
    }
    var start = hasWindows ? pulseAt - range / 2 : 0

    // An 80-bit map of free positions (16 bits per word, most significant first) with two zero
    // words either side; the positions the windows cover are taken.
    let base = 2
    for i in 0..<9 { windowMask[i] = 0 }
    for i in 0..<5 { windowMask[base + i] = 0xFFFF }
    if hasWindows {
      var idx = pulseAt
      while idx < Self.halfFrame {
        var word = base + (idx >> 4)
        guard word >= 0 else { break }
        let firstShift = 16 - (idx & 15)
        windowMask[word] &= UInt16(truncatingIfNeeded: UInt32(0xFFFF) << UInt32(firstShift))
        word += 1
        let rest = windowRange - firstShift
        if rest >= 16 {
          windowMask[word] = 0
          word += 1
          windowMask[word] &= UInt16(0xFFFF >> (rest - 16))
        } else {
          windowMask[word] &= UInt16(0xFFFF >> rest)
        }
        idx += pitchLag
      }
    }

    let target = gb.int(windowPulseCount[0] > 0 ? 5 - 2 * block : 4)
    var found = 0, position = 0
    while found <= target {
      var idx = start
      while idx < 0 { idx += pitchLag }
      if idx >= Self.halfFrame {
        // Past the block: the first free position from its start.
        guard let word = (0..<5).first(where: { windowMask[base + $0] != 0 }) else { return false }
        let bits = windowMask[base + word]
        idx = word * 16 + bits.leadingZeroBitCount
      }
      let bit = UInt16(0x8000) >> UInt16(idx & 15)
      if windowMask[base + (idx >> 4)] & bit != 0 {
        windowMask[base + (idx >> 4)] &= ~bit
        found += 1
        position = idx
      }
      start += 1
    }
    addPulse(position, gb.bit() ? -1 : 1)
    let rest = (Self.halfFrame - position) % pitchLag
    windowNextPulse = rest != 0 ? pitchLag - rest : 0
    return true
  }

  // MARK: - Post-filter

  /// Post-filters one half frame of [speech] into [out] with the LPCs in [lpcs].
  private func postfilter(_ speech: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>,
                          residual tail: UnsafeMutablePointer<Float>, fixed: Fixed, pitch: Int) {
    let size = Self.halfFrame, order = lspCount
    // Back to the residual; smooth it along the pitch; synthesize again.
    Self.analyze(tail, lpcs, speech, size, order)
    var source = UnsafePointer(tail)
    if fixed.rawValue >= Fixed.windowPulses.rawValue, smoothAlongPitch(tail, pitch: pitch) {
      source = UnsafePointer(smoothed)
    }
    let filtered = resynth + Self.maxLsps
    Self.synthesize(filtered, lpcs, source, size, order)
    memcpy(filtered - order, filtered + size - order, order * MemoryLayout<Float>.size)

    denoise(filtered, size: size, fixed: fixed)

    // Gain control: follow the unfiltered speech's level (sum of magnitudes), smoothed.
    var speechLevel: Float = 0, filteredLevel: Float = 0
    vDSP_svemg(speech, 1, &speechLevel, vDSP_Length(size))
    vDSP_svemg(filtered, 1, &filteredLevel, vDSP_Length(size))
    let alpha: Float = 0.99
    let scale = filteredLevel == 0 ? 0 : Float((1.0 - Double(alpha)) * Double(speechLevel) / Double(filteredLevel))
    var memory = gainMemory
    for i in 0..<size {
      memory = alpha * memory + scale
      out[i] = filtered[i] * memory
    }
    gainMemory = memory

    if dcRemoval {
      // A second-order high-pass against DC and rumble.
      var (m0, m1) = dcMemory
      for i in 0..<size {
        let v = 0.93980580475 * out[i] - (-1.9330735188) * m0 - 0.93589198496 * m1
        out[i] = v + (-1.99997) * m0 + m1
        m1 = m0
        m0 = v
      }
      dcMemory = (m0, m1)
    }
  }

  /// Replaces the residual by a blend with its best match one pitch period (± 3) back, into
  /// [smoothed]; false when nothing correlates.
  private func smoothAlongPitch(_ input: UnsafePointer<Float>, pitch: Int) -> Bool {
    let size = vDSP_Length(Self.halfFrame)
    let nearest = min(max(minPitch, pitch - 3), historyLength)
    let farthest = min(min(maxPitch, pitch + 3), historyLength)
    var best: UnsafePointer<Float>?
    var bestDot: Float = 0
    var lag = nearest
    repeat {
      var dot: Float = 0
      vDSP_dotpr(input, 1, input - lag, 1, &dot, size)
      if dot > bestDot {
        bestDot = dot
        best = input - lag
      }
      lag += 1
    } while lag <= farthest
    guard bestDot > 0, let match = best else { return false }
    var energy: Float = 0
    vDSP_dotpr(match, 1, match, 1, &energy, size)
    guard energy > 0 else { return false }
    let blend = bestDot <= energy ? Float(Double(energy) / (Double(energy) + 0.6 * Double(bestDot))) : 0.625
    for n in 0..<Self.halfFrame { smoothed[n] = match[n] + blend * (input[n] - match[n]) }
    return true
  }

  /// rh1 / rh0 of the filter 1 + Σ c[i] z^-(i+1): how much it tilts the spectrum.
  private static func tiltFactor(_ c: UnsafePointer<Float>, _ count: Int) -> Float {
    var rh0: Float = 0, rh1: Float = 0
    vDSP_dotpr(c, 1, c, 1, &rh0, vDSP_Length(count))
    if count > 1 { vDSP_dotpr(c, 1, c + 1, 1, &rh1, vDSP_Length(count - 1)) }
    return (c[0] + rh1) / (1 + rh0)
  }

  /// x[i] -= tilt · x[i - 1], from a zero start.
  private static func compensateTilt(_ x: UnsafeMutablePointer<Float>, _ count: Int, tilt: Float) {
    for i in stride(from: count - 1, to: 0, by: -1) { x[i] -= tilt * x[i - 1] }
  }

  /// The Wiener-style denoiser: a short filter built from the LPC envelope (gains per frequency
  /// that keep the strong bands and lower the weak ones, made minimum phase), applied by DFT,
  /// with the part that rings past the half frame added to the next one.
  private func denoise(_ x: UnsafeMutablePointer<Float>, size: Int, fixed: Fixed) {
    let rings = min(Self.dftSize - 1 - size, size - 1)
    if fixed != .silence {
      tiltedLpcs[0] = 1
      for i in 0..<lspCount { tiltedLpcs[1 + i] = lpcs[i] }
      vDSP_vclr(tiltedLpcs + lspCount + 1, 1, vDSP_Length(Self.dftSize - lspCount - 1))
      Self.compensateTilt(tiltedLpcs, lspCount + 2, tilt: Float(0.7 * Double(Self.tiltFactor(lpcs, lspCount))))
      buildDenoiseFilter(hardcoded: fixed == .hardcoded, taps: rings)

      vDSP_vclr(x + size, 1, vDSP_Length(Self.dftSize - size))
      forwardDft(x, re: specRe, im: specIm)
      forwardDft(filterTaps, re: tapRe, im: tapIm)
      var spectrum = DSPSplitComplex(realp: specRe, imagp: specIm)
      var taps = DSPSplitComplex(realp: tapRe, imagp: tapIm)
      vDSP_zvmul(&spectrum, 1, &taps, 1, &spectrum, 1, vDSP_Length(Self.bins), 1)
      inverseDft(re: specRe, im: specIm, into: x)
    }

    // Add what the previous half frames rang into this one.
    if denoiseTailCount > 0 {
      let n = min(denoiseTailCount, size)
      vDSP_vadd(x, 1, denoiseTail, 1, x, 1, vDSP_Length(n))
      denoiseTailCount -= n
      if denoiseTailCount > 0 {
        memmove(denoiseTail, denoiseTail + size, denoiseTailCount * MemoryLayout<Float>.size)
      }
    }
    // Keep what this one rings into the next.
    if fixed != .silence {
      let n = min(rings, denoiseTailCount)
      vDSP_vadd(denoiseTail, 1, x + size, 1, denoiseTail, 1, vDSP_Length(n))
      if n < rings {
        memcpy(denoiseTail + n, x + size + n, (rings - n) * MemoryLayout<Float>.size)
        denoiseTailCount = rings
      }
    }
  }

  /// The denoiser's taps (first [count] of [filterTaps]) from the tilted LPCs.
  private func buildDenoiseFilter(hardcoded: Bool, taps count: Int) {
    // The envelope's power per bin, in log10. (The format takes the top bin's level from the
    // middle bin's real part, and gives the top bin no gain below; kept so the output matches
    // the established decoders.)
    forwardDft(tiltedLpcs, re: specRe, im: specIm)
    let middle = Self.bins / 2
    levels[0] = log10f(specRe[0] * specRe[0])
    for n in 1..<(Self.bins - 1) { levels[n] = log10f(specRe[n] * specRe[n] + specIm[n] * specIm[n]) }
    levels[Self.bins - 1] = log10f(specRe[middle] * specRe[middle])
    var low: Float = 15, high: Float = -15
    for n in 0..<Self.bins {
      low = min(low, levels[n])
      high = max(high, levels[n])
    }
    let range = high - low
    guard range.isFinite, range > 0 else { return }

    // Gains: a power curve of each bin's distance below the peak, as a magnitude (steps of
    // 1.0331663) and as a log-magnitude to derive the phase from.
    let steps = 64 / range
    let gainScale = Float(Double(range) * (hardcoded ? 5.0 / 13.0 : 5.0 / 14.7))
    let angleScale = Float(Double(gainScale) * (8.0 * M_LN10 / Double.pi))
    let energy = WmaVoiceTables.energy
    for n in 0..<Self.bins {
      let level = ((high - levels[n]) * steps - 1).rounded(.toNearestOrEven)
      let power = denoisePower[level.isFinite ? Int(min(max(level, 0), 63)) : 0]
      angles[n] = angleScale * power
      let step = min(max((Double(power * gainScale) - 0.0295) * 70.570526123, 0), 4000)
      let index = Int(step)
      gains[n] = index > 127 ? energy[127] * powf(1.0331663, Float(index - 127)) : energy[index]
    }

    // Minimum phase from the log-magnitude: cepstrum, then the sine series.
    dctMatrix.withUnsafeBufferPointer { m in
      vDSP_mmul(m.baseAddress!, 1, angles, 1, cepstrum, 1, 64, 1, 64)
    }
    dstMatrix.withUnsafeBufferPointer { m in
      vDSP_mmul(m.baseAddress!, 1, cepstrum, 1, phases, 1, 65, 1, 64)
    }
    func step(_ angle: Float) -> Int {
      255 + (angle.isFinite ? Int(min(max(angle, -255), 255)) : 0)
    }
    let alternating = phases[64]
    tapRe[0] = gains[0] * cosTable[step(alternating)]
    tapIm[0] = 0
    let top = gains[64] * cosTable[step(alternating - 2 * phases[63])]
    for n in 1..<64 {
      let i = step((n & 1 == 1 ? -alternating : alternating) - 2 * phases[n - 1])
      tapRe[n] = gains[n] * cosTable[i]
      tapIm[n] = gains[n] * sinTable[i]
    }
    tapRe[middle] = top
    tapRe[64] = 0
    tapIm[64] = 0
    inverseDft(re: tapRe, im: tapIm, into: filterTaps)

    // Truncate, optionally flatten the tilt, and normalize.
    vDSP_vclr(filterTaps + count, 1, vDSP_Length(Self.dftSize - count))
    if tiltCorrection {
      filterTaps[count - 1] = 0
      Self.compensateTilt(filterTaps, count, tilt: Float(-1.8 * Double(Self.tiltFactor(filterTaps, count - 1))))
    }
    var energySum: Float = 0
    vDSP_dotpr(filterTaps, 1, filterTaps, 1, &energySum, vDSP_Length(count))
    guard energySum > 0, energySum.isFinite else {
      vDSP_vclr(filterTaps, 1, vDSP_Length(Self.dftSize))
      filterTaps[0] = 1.0 / 64
      return
    }
    var norm = Float((1.0 / 64.0) * Double(sqrtf(1 / energySum)))
    vDSP_vsmul(filterTaps, 1, &norm, filterTaps, 1, vDSP_Length(count))
  }

  /// The 128-point real DFT of [x] (X[k] = Σ x[n] e^(-2πikn/128), bins 0–64).
  private func forwardDft(_ x: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
    guard let dftForward else { return }
    var split = DSPSplitComplex(realp: dftEven, imagp: dftOdd)
    x.withMemoryRebound(to: DSPComplex.self, capacity: Self.dftSize / 2) {
      vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.dftSize / 2))
    }
    vDSP_DFT_Execute(dftForward, dftEven, dftOdd, re, im)
    // The packed result holds the Nyquist bin in the DC slot's imaginary part, all twice over.
    re[64] = im[0]
    im[0] = 0
    im[64] = 0
    var half: Float = 0.5
    vDSP_vsmul(re, 1, &half, re, 1, vDSP_Length(Self.bins))
    vDSP_vsmul(im, 1, &half, im, 1, vDSP_Length(Self.bins))
  }

  /// The inverse of [forwardDft] without the 1/128: x[n] = Σ X[k] e^(2πikn/128) over all 128 bins.
  private func inverseDft(re: UnsafePointer<Float>, im: UnsafePointer<Float>, into x: UnsafeMutablePointer<Float>) {
    guard let dftInverse else { return }
    memcpy(dftEven, re, (Self.dftSize / 2) * MemoryLayout<Float>.size)
    memcpy(dftOdd, im, (Self.dftSize / 2) * MemoryLayout<Float>.size)
    dftOdd[0] = re[64]
    vDSP_DFT_Execute(dftInverse, dftEven, dftOdd, dftOutEven, dftOutOdd)
    var split = DSPSplitComplex(realp: dftOutEven, imagp: dftOutOdd)
    x.withMemoryRebound(to: DSPComplex.self, capacity: Self.dftSize / 2) {
      vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(Self.dftSize / 2))
    }
  }
}
