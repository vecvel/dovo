// OWNER: NAT-06
//
// The slice and macroblock layers of Dovo's own MPEG-1 / MPEG-2 video decoder (docs/v1.2/player/
// NATIVE_ENGINE.md, step 5b; ISO/IEC 13818-2 clauses 6.2.4 – 6.2.6 and 7.1 – 7.6, ISO/IEC 11172-2
// 2.4.2.7 – 2.4.4). Slices are independent (every predictor resets at a slice), so a picture's
// slices decode in parallel, each worker with its own coefficient block and predictors, writing
// disjoint macroblocks of the frame store.

import Foundation

/// What every slice of a picture shares (read-only while the slices decode).
struct Mpeg2PictureParams {
  var mpeg2 = true
  /// 1 I, 2 P, 3 B, 4 D (MPEG-1 DC-only pictures).
  var codingType = 1
  /// 1 top field, 2 bottom field, 3 frame.
  var structure = 3
  var secondField = false
  /// f_code[s][t] as s * 2 + t.
  var fcode00 = 1, fcode01 = 1, fcode10 = 1, fcode11 = 1
  /// MPEG-1 full_pel_forward_vector / full_pel_backward_vector.
  var fullPelForward = false, fullPelBackward = false
  var intraDcPrecision = 0
  var framePredFrameDct = true
  var concealment = false
  var qScaleType = false
  var intraVlc = false
  var alternateScan = false
  var topFieldFirst = true
  /// chroma_format: 1 4:2:0, 2 4:2:2, 3 4:4:4.
  var chroma = 1
  var mbWidth = 0
  /// Macroblock rows of this picture (half the frame's for a field picture).
  var mbRows = 0
  var verticalExtension = false
  /// The base partition of a data-partitioned stream: slices carry a priority_breakpoint.
  var dataPartitioning = false
  var intraQ: UnsafePointer<UInt8>
  var nonIntraQ: UnsafePointer<UInt8>
  var chromaIntraQ: UnsafePointer<UInt8>
  var chromaNonIntraQ: UnsafePointer<UInt8>
  var current: Mpeg2Frame
  var forward: Mpeg2Frame?
  var backward: Mpeg2Frame?
  /// Per macroblock of the picture, what decoding left for concealment: [status, x, y] with
  /// status 0 lost, 1 decoded, 2 decoded with a forward vector (x, y) in half samples of the
  /// picture's own lines (frame lines in a frame picture, field lines in a field picture).
  /// Slices write disjoint macroblocks, so the workers share it without locks.
  var map: UnsafeMutablePointer<Int32>? = nil

  @inline(__always) func fcode(_ s: Int, _ t: Int) -> Int {
    s == 0 ? (t == 0 ? fcode00 : fcode01) : (t == 0 ? fcode10 : fcode11)
  }

  /// The parity of a field picture (0 top, 1 bottom).
  @inline(__always) var parity: Int { structure == 2 ? 1 : 0 }

  var blockCount: Int { chroma == 1 ? 6 : (chroma == 2 ? 8 : 12) }
}

/// Decodes slices; one per worker thread, reused for every picture.
final class Mpeg2SliceWorker {
  private typealias T = Mpeg2Tables

  private let block = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
  private let scratch = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
  /// PMV[r][s][t] and the macroblock's vectors, as r * 4 + s * 2 + t.
  private let pmv = UnsafeMutablePointer<Int>.allocate(capacity: 8)
  private let mv = UnsafeMutablePointer<Int>.allocate(capacity: 8)
  /// motion_vertical_field_select[r][s] as r * 2 + s.
  private let fieldSelect = UnsafeMutablePointer<Int>.allocate(capacity: 4)
  /// DC predictors for Y, Cb and Cr.
  private let dcPredictor = UnsafeMutablePointer<Int>.allocate(capacity: 3)
  private var dmv0 = 0, dmv1 = 0
  private var quantiserScale = 2
  /// The prediction directions of the previous macroblock (repeated by skipped macroblocks in B pictures).
  private var previousFlags = 0
  /// Rows with coefficients and whether only the DC one is set (filled by [decodeBlock]).
  private var rowMask = 0
  private var dcOnly = true
  /// The coefficients (DC included) a block holds in this partition (data partitioning).
  private var coefficientLimit = Int.max
  /// The forward vector of the last decoded macroblock, for concealment (nil: none).
  private var vector: (x: Int, y: Int)?
  /// A priority_breakpoint below the coefficients (data partitioning): 2 leaves only the
  /// macroblock addresses in this partition, 3 the addresses, modes and vectors (0: neither).
  private var headersOnly = 0

  init() {
    block.initialize(repeating: 0, count: 64)
    scratch.initialize(repeating: 0, count: 64)
    pmv.initialize(repeating: 0, count: 8)
    mv.initialize(repeating: 0, count: 8)
    fieldSelect.initialize(repeating: 0, count: 4)
    dcPredictor.initialize(repeating: 0, count: 3)
  }

  deinit {
    block.deallocate()
    scratch.deallocate()
    pmv.deallocate()
    mv.deallocate()
    fieldSelect.deallocate()
    dcPredictor.deallocate()
  }

  // MARK: - Slice

  /// Decodes the slice whose start code is at byte [start]; a syntax error ends it early.
  func decodeSlice(at start: Int, code: Int, data: UnsafePointer<UInt8>, limit: Int, _ p: Mpeg2PictureParams) {
    var bits = Mpeg2Bits(data, limit: limit, byteOffset: start + 4)
    var row = code - 1
    if p.verticalExtension { row += bits.read(3) << 7 }
    coefficientLimit = .max
    headersOnly = 0
    if p.dataPartitioning {
      // priority_breakpoint (7.10, Table 7-30): 64 + n keeps the first n + 1 coefficients of each
      // block in this partition; 3 keeps the macroblock modes and vectors (no coefficients), 2 the
      // macroblock addresses, 1 the slice header alone. What the other partition holds is
      // concealed: prediction without residual where the vectors are known, else the co-located
      // macroblock of the reference.
      let breakpoint = bits.read(7)
      switch breakpoint {
      case 64...127: coefficientLimit = breakpoint - 63
      case 1:
        // In MPEG-2 a slice stays within its macroblock row.
        let first = row * p.mbWidth
        for address in first..<min(first + p.mbWidth, p.mbWidth * p.mbRows) { conceal(address, p) }
        return
      case 2, 3: headersOnly = breakpoint
      default: return
      }
    }
    quantiserScale = scale(bits.read(5), p)
    // intra_slice_flag, intra_slice and reserved bits (MPEG-2), then extra_information_slice.
    if p.mpeg2, bits.peek(1) == 1 { bits.skip(9) }
    while bits.flag() {
      bits.skip(8)
      if bits.overrun { return }
    }
    resetDc(p)
    resetVectors()
    previousFlags = 0
    let total = p.mbWidth * p.mbRows
    var increment = readIncrement(&bits)
    guard increment > 0 else { return }
    var address = row * p.mbWidth + increment - 1
    while address >= 0, address < total, !bits.overrun {
      if headersOnly == 2 {
        conceal(address, p)
      } else {
        guard decodeMacroblock(address, &bits, p) else { return }
        record(address, p)
      }
      if bits.peek(23) == 0 || bits.overrun { return }
      increment = readIncrement(&bits)
      guard increment > 0 else { return }
      if increment > 1 {
        let end = min(address + increment, total)
        var skipped = address + 1
        while skipped < end {
          // Without the modes (breakpoint 2) a B picture's skipped macroblock has no directions.
          if headersOnly == 2, p.codingType == 3 {
            conceal(skipped, p)
          } else {
            skipMacroblock(skipped, p)
            record(skipped, p)
          }
          skipped += 1
        }
      }
      address += increment
    }
  }

  private func readIncrement(_ bits: inout Mpeg2Bits) -> Int {
    var increment = 0
    while true {
      let value = T.addressIncrement.read(&bits)
      if value == Mpeg2Vlc.invalid || bits.overrun { return 0 }
      if value == T.incrementStuffing { continue }
      if value == T.incrementEscape {
        increment += 33
        continue
      }
      return increment + value
    }
  }

  @inline(__always) private func scale(_ code: Int, _ p: Mpeg2PictureParams) -> Int {
    p.mpeg2 && p.qScaleType ? T.nonLinearScale[code & 31] : (code & 31) << 1
  }

  @inline(__always) private func resetDc(_ p: Mpeg2PictureParams) {
    let value = 1 << (7 + p.intraDcPrecision)
    dcPredictor[0] = value
    dcPredictor[1] = value
    dcPredictor[2] = value
  }

  @inline(__always) private func resetVectors() {
    pmv.update(repeating: 0, count: 8)
  }

  // MARK: - Macroblock

  private func decodeMacroblock(_ address: Int, _ bits: inout Mpeg2Bits, _ p: Mpeg2PictureParams) -> Bool {
    let mbx = address % p.mbWidth, mby = address / p.mbWidth
    vector = nil
    if p.codingType == 4 {
      // D pictures (ISO/IEC 11172-2 2.4.3.6): macroblock_type '1', the DC coefficient of each
      // block, then end_of_macroblock '1'.
      guard bits.read(1) == 1 else { return false }
      for b in 0..<6 {
        guard decodeBlock(b, intra: true, &bits, p) else {
          Mpeg2Idct.clear(block)
          return false
        }
        let (dst, stride) = destination(b, mbx, mby, false, p)
        Mpeg2Idct.apply(block, rows: rowMask, dcOnly: dcOnly, scratch: scratch, dst: dst, stride: stride, add: false)
      }
      return bits.read(1) == 1 && !bits.overrun
    }
    let table = p.codingType == 1 ? T.typeI : (p.codingType == 2 ? T.typeP : T.typeB)
    let flags = table.read(&bits)
    guard flags != Mpeg2Vlc.invalid else { return false }
    let intra = flags & T.mbIntra != 0
    var forward = flags & T.mbForward != 0
    let backward = flags & T.mbBackward != 0
    // Frame-based in frame pictures, field-based in field pictures, unless signalled.
    var motionType = p.structure == 3 ? 2 : 1
    var fieldDct = false
    if p.mpeg2 {
      if forward || backward {
        if p.structure != 3 || !p.framePredFrameDct { motionType = bits.read(2) }
        guard motionType != 0 else { return false }
      }
      if p.structure == 3, !p.framePredFrameDct, flags & (T.mbIntra | T.mbPattern) != 0 { fieldDct = bits.flag() }
    }
    if flags & T.mbQuant != 0 { quantiserScale = scale(bits.read(5), p) }

    if intra {
      if p.concealment {
        // Concealment vectors only update the predictors.
        guard motionVectors(0, motionType: p.structure == 3 ? 2 : 1, &bits, p) else { return false }
        bits.skip(1)
        // Sent for exactly this: hiding the macroblock below if it is lost.
        vector = (mv[0], mv[1])
      } else {
        resetVectors()
      }
      previousFlags = 0
      if headersOnly == 3 {
        // The DC coefficient is in the other partition.
        conceal(address, p)
        return !bits.overrun
      }
    } else {
      resetDc(p)
      if forward || backward {
        if forward { guard motionVectors(0, motionType: motionType, &bits, p) else { return false } }
        if backward { guard motionVectors(1, motionType: motionType, &bits, p) else { return false } }
      } else {
        // P picture without motion compensation: a zero vector from the reference.
        resetVectors()
        zeroPrediction(p)
        motionType = p.structure == 3 ? 2 : 1
        forward = true
      }
      previousFlags = (forward ? T.mbForward : 0) | (backward ? T.mbBackward : 0)
      if forward { vector = forwardVector(motionType: motionType, p) }
      predict(mbx, mby, forward: forward, backward: backward, motionType: motionType, p)
      // The coded block pattern and the coefficients are in the other partition.
      if headersOnly == 3 { return !bits.overrun }
    }

    let count = p.blockCount
    var pattern = 0
    if intra {
      pattern = (1 << count) - 1
    } else if flags & T.mbPattern != 0 {
      var cbp = T.codedBlockPattern.read(&bits)
      guard cbp != Mpeg2Vlc.invalid else { return false }
      if p.chroma == 2 { cbp = cbp << 2 | bits.read(2) } else if p.chroma == 3 { cbp = cbp << 6 | bits.read(6) }
      pattern = cbp
    }
    guard pattern != 0 else { return !bits.overrun }
    for b in 0..<count where pattern & (1 << (count - 1 - b)) != 0 {
      guard decodeBlock(b, intra: intra, &bits, p) else {
        Mpeg2Idct.clear(block)
        return false
      }
      let (dst, stride) = destination(b, mbx, mby, fieldDct, p)
      Mpeg2Idct.apply(block, rows: rowMask, dcOnly: dcOnly, scratch: scratch, dst: dst, stride: stride, add: !intra)
    }
    return !bits.overrun
  }

  /// A macroblock whose data is in the partition this decoder doesn't have: the co-located
  /// macroblock of the nearest reference (forward, else backward), mid grey without one.
  private func conceal(_ address: Int, _ p: Mpeg2PictureParams) {
    let mbx = address % p.mbWidth, mby = address / p.mbWidth
    let source = p.forward ?? p.backward
    for b in 0..<p.blockCount {
      let (dst, stride) = destination(b, mbx, mby, false, p)
      let size = 8
      if let source {
        // The same position in the reference (same strides: same geometry).
        let offset = dst - (b < 4 ? p.current.y : ((b - 4) & 1 == 0 ? p.current.cb : p.current.cr))
        let src = (b < 4 ? source.y : ((b - 4) & 1 == 0 ? source.cb : source.cr)) + offset
        for row in 0..<size { (dst + row * stride).update(from: src + row * stride, count: size) }
      } else {
        for row in 0..<size { (dst + row * stride).update(repeating: 128, count: size) }
      }
    }
    // Filled already: the lost-macroblock pass leaves it alone.
    vector = nil
    record(address, p)
  }

  /// Notes macroblock [address] as decoded, with its forward vector.
  @inline(__always) private func record(_ address: Int, _ p: Mpeg2PictureParams) {
    guard let map = p.map else { return }
    let entry = map + address * 3
    if let v = vector {
      entry[0] = 2
      entry[1] = Int32(truncatingIfNeeded: v.x)
      entry[2] = Int32(truncatingIfNeeded: v.y)
    } else {
      entry[0] = 1
    }
  }

  /// A skipped macroblock: P repeats the reference with a zero vector, B the previous directions.
  private func skipMacroblock(_ address: Int, _ p: Mpeg2PictureParams) {
    resetDc(p)
    vector = nil
    let mbx = address % p.mbWidth, mby = address / p.mbWidth
    if p.codingType == 2 {
      resetVectors()
      zeroPrediction(p)
      vector = (0, 0)
      predict(mbx, mby, forward: true, backward: false, motionType: p.structure == 3 ? 2 : 1, p)
    } else if p.codingType == 3, previousFlags != 0 {
      // Frame (or, in field pictures, field) prediction with the predictors as vectors (7.6.6.4).
      // In a field picture both directions predict from the field of the same parity, whatever
      // field the previous macroblock chose.
      for i in 0..<4 { mv[i] = pmv[i] }
      if p.structure != 3 {
        fieldSelect[0] = p.parity
        fieldSelect[1] = p.parity
      }
      if previousFlags & T.mbForward != 0 { vector = forwardVector(motionType: p.structure == 3 ? 2 : 1, p) }
      predict(mbx, mby, forward: previousFlags & T.mbForward != 0, backward: previousFlags & T.mbBackward != 0,
              motionType: p.structure == 3 ? 2 : 1, p)
    }
  }

  /// The macroblock's forward vector in half samples of the picture's own lines (a field vector
  /// of a frame picture counts double vertically).
  @inline(__always) private func forwardVector(motionType: Int, _ p: Mpeg2PictureParams) -> (x: Int, y: Int) {
    let unit = !p.mpeg2 && p.fullPelForward ? 2 : 1
    let fieldInFrame = p.structure == 3 && p.mpeg2 && motionType != 2
    return (mv[0] * unit, mv[1] * unit * (fieldInFrame ? 2 : 1))
  }

  /// Zero vectors; a field picture predicts from the field of the same parity.
  @inline(__always) private func zeroPrediction(_ p: Mpeg2PictureParams) {
    mv.update(repeating: 0, count: 8)
    fieldSelect[0] = p.parity
  }

  // MARK: - Motion vectors (7.6.3)

  private func motionVectors(_ s: Int, motionType: Int, _ bits: inout Mpeg2Bits, _ p: Mpeg2PictureParams) -> Bool {
    var count = 1, fieldFormat = false, dualPrime = false
    if p.mpeg2 {
      if p.structure == 3 {
        switch motionType {
        case 1: (count, fieldFormat) = (2, true)
        case 3: (fieldFormat, dualPrime) = (true, true)
        default: break
        }
      } else {
        fieldFormat = true
        switch motionType {
        case 2: count = 2
        case 3: dualPrime = true
        default: break
        }
      }
    }
    let fieldInFrame = fieldFormat && p.structure == 3
    if count == 1 {
      if fieldFormat, !dualPrime { fieldSelect[s] = bits.read(1) }
      guard vector(0, s, dualPrime: dualPrime, fieldInFrame: fieldInFrame, &bits, p) else { return false }
      pmv[4 + s * 2] = pmv[s * 2]
      pmv[5 + s * 2] = pmv[s * 2 + 1]
    } else {
      fieldSelect[s] = bits.read(1)
      guard vector(0, s, dualPrime: false, fieldInFrame: fieldInFrame, &bits, p) else { return false }
      fieldSelect[2 + s] = bits.read(1)
      guard vector(1, s, dualPrime: false, fieldInFrame: fieldInFrame, &bits, p) else { return false }
    }
    return true
  }

  private func vector(_ r: Int, _ s: Int, dualPrime: Bool, fieldInFrame: Bool, _ bits: inout Mpeg2Bits,
                      _ p: Mpeg2PictureParams) -> Bool {
    for t in 0..<2 {
      let code = T.motionCode.read(&bits)
      guard code != Mpeg2Vlc.invalid else { return false }
      let rSize = min(max(p.fcode(s, t) - 1, 0), 14)
      var delta = code
      if rSize > 0, code != 0 {
        let residual = bits.read(rSize)
        delta = ((abs(code) - 1) << rSize) + residual + 1
        if code < 0 { delta = -delta }
      }
      if dualPrime {
        let d = T.dmVector.read(&bits)
        guard d != Mpeg2Vlc.invalid else { return false }
        if t == 0 { dmv0 = d } else { dmv1 = d }
      }
      let f = 1 << rSize
      let index = r * 4 + s * 2 + t
      var prediction = pmv[index]
      if fieldInFrame, t == 1 { prediction >>= 1 }
      var value = prediction + delta
      if value < -16 * f { value += 32 * f } else if value > 16 * f - 1 { value -= 32 * f }
      pmv[index] = fieldInFrame && t == 1 ? value * 2 : value
      mv[index] = value
    }
    return true
  }

  // MARK: - Prediction (7.6.4 – 7.6.7)

  private func predict(_ mbx: Int, _ mby: Int, forward: Bool, backward: Bool, motionType: Int, _ p: Mpeg2PictureParams) {
    var average = false
    if forward, let ref = p.forward {
      predictDirection(0, from: ref, mbx, mby, motionType: motionType, average: false, p)
      average = true
    }
    if backward, let ref = p.backward {
      predictDirection(1, from: ref, mbx, mby, motionType: motionType, average: average, p)
    }
  }

  private func predictDirection(_ s: Int, from ref: Mpeg2Frame, _ mbx: Int, _ mby: Int, motionType: Int, average: Bool,
                                _ p: Mpeg2PictureParams) {
    let cur = p.current
    let x = mbx * 16
    // MPEG-1 full-sample vectors in half-sample units.
    let unit = !p.mpeg2 && (s == 0 ? p.fullPelForward : p.fullPelBackward) ? 2 : 1
    @inline(__always) func vx(_ r: Int) -> Int { mv[r * 4 + s * 2] * unit }
    @inline(__always) func vy(_ r: Int) -> Int { mv[r * 4 + s * 2 + 1] * unit }
    if p.structure == 3 {
      switch motionType {
      case 1:
        for r in 0..<2 {
          Mpeg2Motion.predict(from: ref, refField: fieldSelect[r * 2 + s], into: cur, dstField: r, x: x, y: mby * 8,
                              w: 16, h: 8, mvx: vx(r), mvy: vy(r), chroma: p.chroma, average: average)
        }
      case 3:
        for parity in 0..<2 {
          Mpeg2Motion.predict(from: ref, refField: parity, into: cur, dstField: parity, x: x, y: mby * 8, w: 16, h: 8,
                              mvx: vx(0), mvy: vy(0), chroma: p.chroma, average: false)
          let m = p.topFieldFirst ? (parity == 0 ? 1 : 3) : (parity == 0 ? 3 : 1)
          let (dx, dy) = dualPrimeVector(vx(0), vy(0), m: m, e: parity == 0 ? -1 : 1)
          Mpeg2Motion.predict(from: ref, refField: 1 - parity, into: cur, dstField: parity, x: x, y: mby * 8, w: 16, h: 8,
                              mvx: dx, mvy: dy, chroma: p.chroma, average: true)
        }
      default:
        Mpeg2Motion.predict(from: ref, refField: -1, into: cur, dstField: -1, x: x, y: mby * 16, w: 16, h: 16,
                            mvx: vx(0), mvy: vy(0), chroma: p.chroma, average: average)
      }
      return
    }
    // Field pictures: the second field of a P frame may predict from the first field of its frame.
    let parity = p.parity
    @inline(__always) func fieldRef(_ select: Int) -> Mpeg2Frame {
      p.codingType == 2 && p.secondField && select != parity ? cur : ref
    }
    switch motionType {
    case 2:
      for r in 0..<2 {
        let select = fieldSelect[r * 2 + s]
        Mpeg2Motion.predict(from: fieldRef(select), refField: select, into: cur, dstField: parity, x: x,
                            y: mby * 16 + r * 8, w: 16, h: 8, mvx: vx(r), mvy: vy(r), chroma: p.chroma, average: average)
      }
    case 3:
      Mpeg2Motion.predict(from: fieldRef(parity), refField: parity, into: cur, dstField: parity, x: x, y: mby * 16,
                          w: 16, h: 16, mvx: vx(0), mvy: vy(0), chroma: p.chroma, average: false)
      let (dx, dy) = dualPrimeVector(vx(0), vy(0), m: 1, e: parity == 0 ? -1 : 1)
      Mpeg2Motion.predict(from: fieldRef(1 - parity), refField: 1 - parity, into: cur, dstField: parity, x: x,
                          y: mby * 16, w: 16, h: 16, mvx: dx, mvy: dy, chroma: p.chroma, average: true)
    default:
      let select = fieldSelect[s]
      Mpeg2Motion.predict(from: fieldRef(select), refField: select, into: cur, dstField: parity, x: x, y: mby * 16,
                          w: 16, h: 16, mvx: vx(0), mvy: vy(0), chroma: p.chroma, average: average)
    }
  }

  /// The opposite-parity vector of dual-prime prediction (7.6.3.6).
  @inline(__always) private func dualPrimeVector(_ x: Int, _ y: Int, m: Int, e: Int) -> (Int, Int) {
    (((x * m + (x > 0 ? 1 : 0)) >> 1) + dmv0, ((y * m + (y > 0 ? 1 : 0)) >> 1) + e + dmv1)
  }

  // MARK: - Blocks (7.2 – 7.4)

  /// Decodes block [b]'s coefficients, inverse-quantised, into [block] (sets [rowMask], [dcOnly]).
  private func decodeBlock(_ b: Int, intra: Bool, _ bits: inout Mpeg2Bits, _ p: Mpeg2PictureParams) -> Bool {
    let luma = b < 4
    let scan = p.alternateScan ? T.alternate : T.zigzag
    let qs = quantiserScale
    var parity = 0
    var rows = 0
    var onlyDc = true
    var i: Int
    var first: Bool
    let q: UnsafePointer<UInt8>
    let table: Mpeg2Vlc
    if intra {
      q = luma ? p.intraQ : p.chromaIntraQ
      let cc = luma ? 0 : 1 + ((b - 4) & 1)
      let size = (luma ? T.dcSizeLuma : T.dcSizeChroma).read(&bits)
      guard size != Mpeg2Vlc.invalid else { return false }
      var diff = 0
      if size > 0 {
        let v = bits.read(size)
        diff = v & (1 << (size - 1)) != 0 ? v : v - (1 << size) + 1
      }
      let predictor = dcPredictor[cc] + diff
      dcPredictor[cc] = predictor
      let dc = min(max(predictor << (3 - p.intraDcPrecision), -2048), 2047)
      block[0] = Int16(dc)
      if p.codingType == 4 {
        rowMask = 1
        dcOnly = true
        return true
      }
      parity = dc
      rows = 1
      i = 0
      first = false
      table = p.mpeg2 && p.intraVlc ? T.coefficientsOne : T.coefficientsZero
    } else {
      q = luma ? p.nonIntraQ : p.chromaNonIntraQ
      i = -1
      first = true
      table = T.coefficientsZero
    }
    // Coefficients read so far; in a partition, the rest of the block (with its end_of_block)
    // lives in the partition this decoder doesn't have.
    var taken = intra ? 1 : 0
    let limit = coefficientLimit
    while taken < limit {
      taken += 1
      var run: Int, level: Int
      if first, bits.peek(1) == 1 {
        // The first coefficient of a non-intra block: "1s" is run 0, level ±1.
        level = bits.peek(2) & 1 == 1 ? -1 : 1
        run = 0
        bits.skip(2)
      } else {
        let v = table.read(&bits)
        if v == Mpeg2Vlc.invalid { return false }
        if v == T.endOfBlock { break }
        if v == T.escape {
          run = bits.read(6)
          if p.mpeg2 {
            level = bits.read(12)
            if level >= 2048 { level -= 4096 }
            if level == 0 { return false }
          } else {
            level = bits.read(8)
            if level == 0 {
              level = bits.read(8)
            } else if level == 128 {
              level = bits.read(8) - 256
            } else if level > 128 {
              level -= 256
            }
          }
        } else {
          run = v & 63
          level = v >> 6
        }
      }
      first = false
      i += run + 1
      if i > 63 || bits.overrun { return false }
      let pos = Int(scan[i])
      let w = Int(q[pos])
      var f = intra ? (level * w * qs) / 16 : ((2 * level + (level > 0 ? 1 : -1)) * w * qs) / 32
      if !p.mpeg2, f & 1 == 0, f != 0 { f -= f > 0 ? 1 : -1 }
      f = min(max(f, -2048), 2047)
      block[pos] = Int16(f)
      parity ^= f
      rows |= 1 << (pos >> 3)
      if pos != 0 { onlyDc = false }
    }
    if p.mpeg2, parity & 1 == 0 {
      // Mismatch control: make the sum of the coefficients odd through the last one.
      block[63] ^= 1
      rows |= 0x80
      onlyDc = false
    }
    rowMask = rows
    dcOnly = onlyDc
    return true
  }

  /// Where block [b] of a macroblock lands, and the line stride (field DCT interleaves lines).
  @inline(__always)
  private func destination(_ b: Int, _ mbx: Int, _ mby: Int, _ fieldDct: Bool, _ p: Mpeg2PictureParams)
    -> (UnsafeMutablePointer<UInt8>, Int) {
    let cur = p.current
    let fieldPicture = p.structure != 3
    if b < 4 {
      let stride = fieldPicture ? cur.width * 2 : cur.width
      let base = cur.y + (p.structure == 2 ? cur.width : 0) + mbx * 16 + (b & 1) * 8
      let by = b >> 1
      return fieldDct ? (base + (mby * 16 + by) * stride, stride * 2) : (base + (mby * 16 + by * 8) * stride, stride)
    }
    let plane = (b - 4) & 1 == 0 ? cur.cb : cur.cr
    let cw = cur.chromaWidth
    let stride = fieldPicture ? cw * 2 : cw
    let base = plane + (p.structure == 2 ? cw : 0)
    let j = (b - 4) >> 1
    switch p.chroma {
    case 1:
      return (base + mby * 8 * stride + mbx * 8, stride)
    case 2:
      let x = mbx * 8
      return fieldDct ? (base + (mby * 16 + j) * stride + x, stride * 2) : (base + (mby * 16 + j * 8) * stride + x, stride)
    default:
      let x = mbx * 16 + (j >> 1) * 8, by = j & 1
      return fieldDct ? (base + (mby * 16 + by) * stride + x, stride * 2) : (base + (mby * 16 + by * 8) * stride + x, stride)
    }
  }
}
