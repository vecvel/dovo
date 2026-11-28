// OWNER: NAT-06
//
// X8 intra coding: the alternative I picture coding of Windows Media Video 9 Main profile streams
// (sequence flag RES_X8, picture flag X8). The picture is coded as 8x8 blocks in raster order,
// each predicted spatially from its decoded neighbours along one of twelve orientations, with a
// DC/AC residual through the 8-point integer DCT of Windows Media Video 8 and its own deblocking
// filter applied block by block. Chroma blocks follow the last luma block of each macroblock.

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

/// The X8 code tables, built once.
final class Vc1IntraX8Codes {
  static let shared = Vc1IntraX8Codes()

  /// [quant < 13][0 intra / 1 inter mode pair][table]
  let ac: [[[VideoVlc]]]
  /// [quant < 13][table]
  let dc: [[VideoVlc]]
  /// [quant < 13][table]: two high-quant, four low-quant tables.
  let orient: [[VideoVlc]]

  private init() {
    func tables(_ data: [UInt8], count: Int, symbols: Int) -> [VideoVlc] {
      (0..<count).map { t in
        var codes = [UInt32](), lengths = [UInt8](), values = [Int]()
        var code: UInt64 = 0
        for k in 0..<symbols {
          let symbol = data[(t * symbols + k) * 2], length = data[(t * symbols + k) * 2 + 1]
          codes.append(UInt32(code >> (32 - UInt64(length))))
          lengths.append(length)
          values.append(Int(symbol))
          code += 1 << (32 - UInt64(length))
        }
        return VideoVlc(codes: codes, lengths: lengths, symbols: values, rootBits: 9)
      }
    }
    let acAll = tables(Vc1IntraX8Tables.ac, count: 32, symbols: 77)
    ac = (0..<2).map { q in (0..<2).map { m in Array(acAll[(q * 2 + m) * 8..<(q * 2 + m) * 8 + 8]) } }
    let dcAll = tables(Vc1IntraX8Tables.dc, count: 16, symbols: 34)
    dc = [Array(dcAll[0..<8]), Array(dcAll[8..<16])]
    orient = [tables(Vc1IntraX8Tables.orientHighQuant, count: 2, symbols: 12),
              tables(Vc1IntraX8Tables.orientLowQuant, count: 4, symbols: 12)]
  }
}

/// Per-picture state of an X8 decode.
struct Vc1IntraX8State {
  var quant = 1
  var dquant = 2
  var qsum = 0
  var quantDcChroma = 1
  var divideQuantDcLuma = 0
  var divideQuantDcChroma = 0
  var useQuantMatrix = false
  var loopFilter = false
  /// Code tables chosen at their first use in the picture.
  var acTable: [VideoVlc?] = [nil, nil, nil, nil]
  var dcTable: [VideoVlc?] = [nil, nil, nil]
  var orientTable: VideoVlc?
  /// Two block rows of prediction state per block column: (run estimate << 2) | direction bits.
  var prediction: [UInt8] = []
  // The block being decoded.
  var bx = 0
  var by = 0
  var edges = 0
  var orient = 0
  var rawOrient = 0
  var chromaOrient = 0
  var estRun = 0
  var flatDc = false
  var predictedDc = 0
}

extension Vc1Context {
  // MARK: Picture

  /// Decodes an X8 coded I picture into the current picture's samples.
  func decodeX8Picture() -> Bool {
    var st = Vc1IntraX8State()
    st.dquant = 2 * pq + halfpq
    st.quant = st.dquant >> 1
    st.qsum = pquantizer == 0 ? pq : 0
    st.loopFilter = seq.loopFilter
    st.useQuantMatrix = bits.flag()
    st.divideQuantDcLuma = ((1 << 16) + (st.quant >> 1)) / st.quant
    if st.quant < 5 {
      st.quantDcChroma = st.quant
      st.divideQuantDcChroma = st.divideQuantDcLuma
    } else {
      st.quantDcChroma = st.quant + ((st.quant + 3) >> 3)
      st.divideQuantDcChroma = ((1 << 16) + (st.quantDcChroma >> 1)) / st.quantDcChroma
    }
    st.prediction = [UInt8](repeating: 0, count: mbWidth * 4)
    let planes = [cur.frame.luma, cur.frame.cb, cur.frame.cr]
    let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 48)
    defer { scratch.deallocate() }
    for by in 0..<(mbHeight * 2) {
      st.by = by
      guard bits.bitsLeft > 0 else { return false }
      for bx in 0..<(mbWidth * 2) {
        st.bx = bx
        x8LumaPrediction(&st)
        let luma = planes[0].data + by * 8 * planes[0].stride + bx * 8
        guard x8SpatialPredictor(&st, dest: luma, stride: planes[0].stride, chroma: 0, scratch: scratch),
              x8DecodeBlock(&st, dest: luma, stride: planes[0].stride, chroma: 0, scratch: scratch) else { return false }
        if bx & by & 1 != 0 {
          x8ChromaPrediction(&st)
          for c in 1...2 {
            let p = planes[c]
            let dest = p.data + (by >> 1) * 8 * p.stride + (bx >> 1) * 8
            _ = x8SpatialPredictor(&st, dest: dest, stride: p.stride, chroma: c, scratch: scratch)
            guard x8DecodeBlock(&st, dest: dest, stride: p.stride, chroma: c, scratch: scratch) else { return false }
          }
        }
      }
    }
    return true
  }

  // MARK: Codes

  private func x8SelectAc(_ st: inout Vc1IntraX8State, _ mode: Int) {
    guard st.acTable[mode] == nil else { return }
    st.acTable[mode] = Vc1IntraX8Codes.shared.ac[st.quant < 13 ? 1 : 0][mode >> 1][bits.read(3)]
  }

  /// (run, level, last) of the next AC coefficient; nil on a bad code.
  private func x8AcCoefficient(_ st: inout Vc1IntraX8State, _ mode: Int) -> (run: Int, level: Int, last: Bool)? {
    guard let table = st.acTable[mode] else { return nil }
    var i = bits.vlc(table)
    guard i >= 0 else { return nil }
    if i < 46 {
      // 0–22: run/level of a coefficient that is not the last, 23–45 the same for the last one.
      let last = i > 22
      if last { i -= 23 }
      let level = (0xE50000 >> (i & 0x1E)) & 3
      let mask = 0x01030F >> (level << 3)
      return (i & mask, level, last)
    }
    if i < 73 {
      let entry = Self.x8AcExtra[i - 46]
      let extra = bits.read(Int(entry.bits))
      let runMask = entry.extraRun ? 0xFF : 0
      return (Int(entry.run) + (extra & runMask), Int(entry.level) + (extra & ~runMask), i - 46 > 12)
    }
    if i < 75 {
      let mixed = Self.x8RunLevelMix[bits.read(5)]
      return (Int(mixed >> 4), Int(mixed & 0x0F), i & 1 == 0)
    }
    let level = bits.read(7 - 3 * (i & 1))
    let run = bits.read(6)
    return (run, level, bits.flag())
  }

  /// The DC level and whether it is the only coefficient; nil on a bad code.
  private func x8DcLevel(_ st: inout Vc1IntraX8State, _ mode: Int) -> (level: Int, last: Bool)? {
    if st.dcTable[mode] == nil {
      st.dcTable[mode] = Vc1IntraX8Codes.shared.dc[st.quant < 13 ? 1 : 0][bits.read(3)]
    }
    var i = bits.vlc(st.dcTable[mode]!)
    guard i >= 0 else { return nil }
    let last = i > 16
    if last { i -= 17 }
    if i == 0 { return (0, last) }
    var c = (i + 1) >> 1
    if c > 1 { c -= 1 }
    let extra = bits.read(c)
    let magnitude = Self.x8DcOffset[i] + (extra >> 1)
    return (extra & 1 != 0 ? -magnitude : magnitude, last)
  }

  private func x8Orientation(_ st: inout Vc1IntraX8State) -> Int {
    if st.orientTable == nil {
      let low = st.quant < 13
      st.orientTable = Vc1IntraX8Codes.shared.orient[low ? 1 : 0][bits.read(low ? 2 : 1)]
    }
    return bits.vlc(st.orientTable!)
  }

  private struct X8AcExtra {
    let bits: UInt8
    let extraRun: Bool
    let run: UInt8
    let level: UInt8
  }

  /// AC symbols 46–72: extra bits added to the run or the level.
  private static let x8AcExtra: [X8AcExtra] = [
    X8AcExtra(bits: 3, extraRun: true, run: 16, level: 0), X8AcExtra(bits: 3, extraRun: true, run: 24, level: 0),
    X8AcExtra(bits: 2, extraRun: true, run: 4, level: 1), X8AcExtra(bits: 3, extraRun: true, run: 8, level: 1),
    X8AcExtra(bits: 5, extraRun: true, run: 32, level: 0), X8AcExtra(bits: 4, extraRun: true, run: 16, level: 1),
    X8AcExtra(bits: 2, extraRun: false, run: 0, level: 4), X8AcExtra(bits: 2, extraRun: false, run: 0, level: 8),
    X8AcExtra(bits: 2, extraRun: false, run: 0, level: 12), X8AcExtra(bits: 3, extraRun: false, run: 0, level: 16),
    X8AcExtra(bits: 3, extraRun: false, run: 0, level: 24), X8AcExtra(bits: 2, extraRun: false, run: 1, level: 3),
    X8AcExtra(bits: 3, extraRun: false, run: 1, level: 7),
    X8AcExtra(bits: 2, extraRun: true, run: 16, level: 0), X8AcExtra(bits: 2, extraRun: true, run: 20, level: 0),
    X8AcExtra(bits: 2, extraRun: true, run: 24, level: 0), X8AcExtra(bits: 2, extraRun: true, run: 28, level: 0),
    X8AcExtra(bits: 4, extraRun: true, run: 32, level: 0), X8AcExtra(bits: 4, extraRun: true, run: 48, level: 0),
    X8AcExtra(bits: 2, extraRun: true, run: 4, level: 1), X8AcExtra(bits: 3, extraRun: true, run: 8, level: 1),
    X8AcExtra(bits: 4, extraRun: true, run: 16, level: 1), X8AcExtra(bits: 2, extraRun: false, run: 0, level: 4),
    X8AcExtra(bits: 3, extraRun: false, run: 0, level: 8), X8AcExtra(bits: 4, extraRun: false, run: 0, level: 16),
    X8AcExtra(bits: 2, extraRun: false, run: 1, level: 3), X8AcExtra(bits: 3, extraRun: false, run: 1, level: 7),
  ]

  /// AC symbols 73–74: five extra bits pick (run << 4 | level).
  private static let x8RunLevelMix: [UInt8] = [
    0x22, 0x32, 0x33, 0x53, 0x23, 0x42, 0x43, 0x63, 0x24, 0x52, 0x34, 0x73, 0x25, 0x62, 0x44, 0x83,
    0x26, 0x72, 0x35, 0x54, 0x27, 0x82, 0x45, 0x64, 0x28, 0x92, 0x36, 0x74, 0x29, 0xA2, 0x46, 0x84,
  ]

  private static let x8DcOffset = [0, 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193]

  /// The dequantisation weights of the optional quantisation matrix, by scan position.
  private static let x8QuantMatrix: [Int] = [
    256, 256, 256, 256, 256, 256, 259, 262, 265, 269, 272, 275, 278, 282, 285, 288,
    292, 295, 299, 303, 306, 310, 314, 317, 321, 325, 329, 333, 337, 341, 345, 349,
    353, 358, 362, 366, 371, 375, 379, 384, 389, 393, 398, 403, 408, 413, 417, 422,
    428, 433, 438, 443, 448, 454, 459, 465, 470, 476, 482, 488, 493, 499, 505, 511,
  ]

  // MARK: Prediction

  private func x8LumaPrediction(_ st: inout Vc1IntraX8State) {
    let bx = st.bx, by = st.by
    st.edges = (bx == 0 ? 1 : 0) | (by == 0 ? 2 : 0) | (bx >= 2 * mbWidth - 1 ? 4 : 0)
    let odd = by & 1
    switch st.edges & 3 {
    case 1:
      st.estRun = Int(st.prediction[1 - odd]) >> 2
      st.orient = 1
      return
    case 2:
      st.estRun = Int(st.prediction[2 * bx - 2]) >> 2
      st.orient = 2
      return
    case 3:
      st.estRun = 16
      st.orient = 0
      return
    default:
      break
    }
    var b = Int(st.prediction[2 * bx + 1 - odd]) // above
    var a = Int(st.prediction[2 * bx - 2 + odd]) // left
    var c = Int(st.prediction[2 * bx - 2 + 1 - odd]) // above-left
    var run = min(a, b)
    if bx & by != 0 { run = min(c, run) }
    st.estRun = run >> 2
    a &= 3; b &= 3; c &= 3
    let i = (0xFFEA_F4C4 >> (2 * b + 8 * a)) & 3
    st.orient = i != 3 ? i : (0xFFEAD8 >> (2 * c + 8 * (st.quant > 12 ? 1 : 0))) & 3
  }

  private func x8ChromaPrediction(_ st: inout Vc1IntraX8State) {
    let bx = st.bx, by = st.by
    st.edges = (bx >> 1 == 0 ? 1 : 0) | (by >> 1 == 0 ? 2 : 0) | (bx >= 2 * mbWidth - 1 ? 4 : 0)
    st.rawOrient = 0
    if st.edges & 3 != 0 {
      st.chromaOrient = 4 << ((0xCC >> st.edges) & 1)
      return
    }
    st.chromaOrient = (Int(st.prediction[2 * bx - 2]) & 3) << 2
  }

  /// Collects the edge samples of the block at [dest] into [s] (areas: 0–7 the column two left,
  /// 8–15 the column left, 16 the corner, 17–32 the line above and its right neighbour, 33–40
  /// the line two above) and picks the orientation. False on a bad orientation code.
  private func x8SpatialPredictor(_ st: inout Vc1IntraX8State, dest: UnsafeMutablePointer<UInt8>, stride: Int,
                                  chroma: Int, scratch s: UnsafeMutablePointer<UInt8>) -> Bool {
    let area1 = 0, area2 = 8, area3 = 16, area4 = 17, area5 = 25, area6 = 33
    var range = 0, sum = 0
    let edges = st.edges
    if edges & 3 == 3 {
      sum = 0x80 * (8 + 1 + 8 + 2)
      (s + 0).update(repeating: 0x80, count: 41)
    } else {
      var minPix = 256, maxPix = -1
      if edges & 1 == 0 {
        var p = UnsafePointer(dest) - 1
        for i in (0..<8).reversed() {
          s[area1 + i] = p[-1]
          let v = p[0]
          sum += Int(v)
          minPix = min(minPix, Int(v)); maxPix = max(maxPix, Int(v))
          s[area2 + i] = v
          p += stride
        }
      }
      if edges & 2 == 0 {
        let p = UnsafePointer(dest) - stride
        var last: UInt8 = 0
        for i in 0..<8 {
          last = p[i]
          sum += Int(last)
          minPix = min(minPix, Int(last)); maxPix = max(maxPix, Int(last))
        }
        if edges & 4 != 0 {
          (s + area5).update(repeating: last, count: 8)
          (s + area4).update(from: p, count: 8)
        } else {
          (s + area4).update(from: p, count: 16)
        }
        (s + area6).update(from: p - stride, count: 8)
      }
      if edges & 3 != 0 {
        let avg = UInt8(truncatingIfNeeded: (sum + 4) >> 3)
        if edges & 1 != 0 { (s + area1).update(repeating: avg, count: 17) } else { (s + area3).update(repeating: avg, count: 25) }
        sum += Int(avg) * 9
      } else {
        let corner = dest[-1 - stride]
        s[area3] = corner
        sum += Int(corner)
      }
      range = maxPix - minPix
      sum += Int(s[area5]) + Int(s[area5 + 1])
    }
    let quant: Int
    if chroma != 0 {
      st.orient = st.chromaOrient
      quant = st.quantDcChroma
    } else {
      quant = st.quant
    }
    st.flatDc = false
    if range < quant || range < 3 {
      st.orient = 0
      if range < 3 {
        st.flatDc = true
        st.predictedDc = ((sum + 9) * 6899) >> 17
      }
    }
    if chroma != 0 { return true }
    if range < 2 * st.quant {
      if edges & 3 == 0 {
        if st.orient == 1 { st.orient = 11 } else if st.orient == 2 { st.orient = 10 }
      } else {
        st.orient = 0
      }
      st.rawOrient = 0
    } else {
      let raw = x8Orientation(&st)
      guard raw >= 0, raw < 12 else { return false }
      st.rawOrient = raw
      st.orient = Int(Self.x8OrientMap[st.orient][raw])
    }
    return true
  }

  private static let x8OrientMap: [[UInt8]] = [
    [0, 8, 4, 10, 11, 2, 6, 9, 1, 3, 5, 7],
    [4, 0, 8, 11, 10, 3, 5, 2, 6, 9, 1, 7],
    [8, 0, 4, 10, 11, 1, 7, 2, 6, 9, 3, 5],
  ]

  // MARK: Blocks

  private func x8DecodeBlock(_ st: inout Vc1IntraX8State, dest: UnsafeMutablePointer<UInt8>, stride: Int,
                             chroma: Int, scratch: UnsafeMutablePointer<UInt8>) -> Bool {
    let block = blocks
    block.update(repeating: 0, count: 64)
    let dcMode = chroma != 0 ? 2 : (st.estRun != 0 ? 1 : 0)
    guard var (dcLevel, last) = x8DcLevel(&st, dcMode) else { return false }
    var n = 0
    var zerosOnly = false
    var placed = false
    if !last {
      var useMatrix = st.useQuantMatrix
      var acMode: Int, estRun: Int
      if chroma != 0 {
        acMode = 1; estRun = 64
      } else {
        if st.rawOrient < 3 { useMatrix = false }
        if st.rawOrient > 4 {
          acMode = 0; estRun = 64
        } else if st.estRun > 1 {
          acMode = 2; estRun = st.estRun
        } else {
          acMode = 3; estRun = 64
        }
      }
      x8SelectAc(&st, acMode)
      let scanIndex = (0x928548 >> (2 * st.orient)) & 3
      let scan = Vc1Tables.scan8x8[scanIndex == 0 ? 0 : scanIndex + 1]
      var pos = 0
      repeat {
        n += 1
        if n >= estRun {
          acMode = 3
          x8SelectAc(&st, 3)
        }
        guard let coef = x8AcCoefficient(&st, acMode) else { return false }
        pos += coef.run + 1
        guard pos <= 63 else { return false }
        var level = (coef.level + 1) * st.dquant + st.qsum
        if bits.flag() { level = -level }
        if useMatrix { level = (level * Self.x8QuantMatrix[pos]) >> 8 }
        block[Int(scan[pos])] = Int16(truncatingIfNeeded: level)
        last = coef.last
      } while !last
    } else {
      if st.flatDc && dcLevel >= -1 && dcLevel <= 1 {
        let divide = chroma == 0 ? st.divideQuantDcLuma : st.divideQuantDcChroma
        let dcQuant = chroma == 0 ? st.quant : st.quantDcChroma
        // The intent is predicted / quant, as the bitstream rounds it.
        dcLevel += (st.predictedDc * divide + (1 << 12)) >> 13
        x8Fill(dest, stride: stride, UInt8(clamping: (dcLevel * dcQuant + 4) >> 3))
        placed = true
      } else {
        zerosOnly = dcLevel == 0
      }
    }
    if !placed {
      block[0] = Int16(truncatingIfNeeded: dcLevel * (chroma == 0 ? st.quant : st.quantDcChroma))
      if (dcLevel < -1 || dcLevel > 1) && st.edges & 3 != 3 {
        let direction = (0x6A017C >> (st.orient * 2)) & 3
        if direction != 3 { x8AcCompensation(block, direction: direction, dc: Int(block[0])) }
      }
      if st.flatDc {
        x8Fill(dest, stride: stride, UInt8(truncatingIfNeeded: st.predictedDc))
      } else {
        x8SpatialCompensation(st.orient, src: scratch, dst: dest, stride: stride)
      }
      if !zerosOnly { Vc1IntraX8Transform.add(block, to: dest, stride: stride) }
    }
    if chroma == 0 {
      let o = st.orient
      st.prediction[st.bx * 2 + (st.by & 1)] = UInt8(truncatingIfNeeded: (n << 2) + (o == 4 ? 1 : 0) + (o == 8 ? 2 : 0))
    }
    if st.loopFilter {
      if !(st.edges & 2 != 0 || (zerosOnly && (st.orient | 4) == 4)) {
        Vc1IntraX8Transform.loopFilter(dest, across: stride, along: 1, quant: st.quant)
      }
      if !(st.edges & 1 != 0 || (zerosOnly && (st.orient | 8) == 8)) {
        Vc1IntraX8Transform.loopFilter(dest, across: 1, along: stride, quant: st.quant)
      }
    }
    return true
  }

  private func x8Fill(_ dest: UnsafeMutablePointer<UInt8>, stride: Int, _ value: UInt8) {
    for y in 0..<8 { (dest + y * stride).update(repeating: value, count: 8) }
  }

  /// Removes the AC energy the spatial prediction already carries, by direction (0 both, 1
  /// vertical, 2 horizontal) and the dequantised DC.
  private func x8AcCompensation(_ b: UnsafeMutablePointer<Int16>, direction: Int, dc: Int) {
    @inline(__always) func t(_ k: Int) -> Int16 { Int16(truncatingIfNeeded: (k * dc + 0x8000) >> 16) }
    @inline(__always) func at(_ x: Int, _ y: Int) -> Int { x + y * 8 }
    switch direction {
    case 0:
      var v = t(3811); b[at(1, 0)] &-= v; b[at(0, 1)] &-= v
      v = t(487); b[at(2, 0)] &-= v; b[at(0, 2)] &-= v
      v = t(506); b[at(3, 0)] &-= v; b[at(0, 3)] &-= v
      v = t(135); b[at(4, 0)] &-= v; b[at(0, 4)] &-= v
      b[at(2, 1)] &+= v; b[at(1, 2)] &+= v; b[at(3, 1)] &+= v; b[at(1, 3)] &+= v
      v = t(173); b[at(5, 0)] &-= v; b[at(0, 5)] &-= v
      v = t(61); b[at(6, 0)] &-= v; b[at(0, 6)] &-= v; b[at(5, 1)] &+= v; b[at(1, 5)] &+= v
      v = t(42); b[at(7, 0)] &-= v; b[at(0, 7)] &-= v
      b[at(4, 1)] &+= v; b[at(1, 4)] &+= v; b[at(4, 4)] &+= v
      b[at(1, 1)] &+= t(1084)
    case 1:
      b[at(0, 1)] &-= t(6269); b[at(0, 3)] &-= t(708); b[at(0, 5)] &-= t(172); b[at(0, 7)] &-= t(73)
    default:
      b[at(1, 0)] &-= t(6269); b[at(3, 0)] &-= t(708); b[at(5, 0)] &-= t(172); b[at(7, 0)] &-= t(73)
    }
  }

  /// The twelve spatial predictors, from the edge areas in [src] to the 8x8 block at [dst].
  private func x8SpatialCompensation(_ orient: Int, src: UnsafeMutablePointer<UInt8>,
                                     dst: UnsafeMutablePointer<UInt8>, stride: Int) {
    let area1 = 0, area2 = 8, area3 = 16, area4 = 17, area6 = 33
    @inline(__always) func s(_ i: Int) -> Int { Int(src[i]) }
    @inline(__always) func put(_ x: Int, _ y: Int, _ v: Int) { dst[y * stride + x] = UInt8(truncatingIfNeeded: v) }
    switch orient {
    case 0:
      var left = [[Int]](repeating: [Int](repeating: 0, count: 8), count: 2)
      var top = left
      for i in 0..<8 {
        let a = s(area2 + 7 - i) << 4
        for j in 0..<8 { let p = abs(i - j); left[p & 1][j] += a >> (p >> 1) }
      }
      for i in 0..<12 {
        let a = s(area4 + i) << 4
        let first = i < 8 ? 0 : (i < 10 ? 5 : 7)
        for j in first..<8 { let p = abs(i - j); top[p & 1][j] += a >> (p >> 1) }
      }
      for i in 0..<8 {
        // The 16-bit sums of the original wrap like this too.
        top[0][i] = (top[0][i] + ((top[1][i] * 181 + 128) >> 8)) & 0xFFFF
        left[0][i] = (left[0][i] + ((left[1][i] * 181 + 128) >> 8)) & 0xFFFF
      }
      for y in 0..<8 {
        for x in 0..<8 {
          let w = Self.x8ZeroWeights
          put(x, y, (top[0][x] * w[y * 16 + x * 2] + left[0][y] * w[y * 16 + x * 2 + 1] + 0x8000) >> 16)
        }
      }
    case 1:
      for y in 0..<8 { for x in 0..<8 { put(x, y, s(area4 + min(2 * y + x + 2, 15))) } }
    case 2:
      for y in 0..<8 { for x in 0..<8 { put(x, y, s(area4 + 1 + y + x)) } }
    case 3:
      for y in 0..<8 { for x in 0..<8 { put(x, y, s(area4 + ((y + 1) >> 1) + x)) } }
    case 4:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (s(area4 + x) + s(area6 + x) + 1) >> 1) } }
    case 5:
      for y in 0..<8 {
        for x in 0..<8 {
          put(x, y, 2 * x - y < 0 ? s(area2 + 9 + 2 * x - y) : s(area4 + x - ((y + 1) >> 1)))
        }
      }
    case 6:
      for y in 0..<8 { for x in 0..<8 { put(x, y, s(area3 + x - y)) } }
    case 7:
      for y in 0..<8 {
        for x in 0..<8 {
          if x - 2 * y > 0 {
            put(x, y, (s(area3 - 1 + x - 2 * y) + s(area3 + x - 2 * y) + 1) >> 1)
          } else {
            put(x, y, s(area2 + 8 - y + (x >> 1)))
          }
        }
      }
    case 8:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (s(area1 + 7 - y) + s(area2 + 7 - y) + 1) >> 1) } }
    case 9:
      for y in 0..<8 { for x in 0..<8 { put(x, y, s(area2 + 6 - min(x + y, 6))) } }
    case 10:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (s(area2 + 7 - y) * (8 - x) + s(area4 + x) * x + 4) >> 3) } }
    default:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (s(area2 + 7 - y) * y + s(area4 + x) * (8 - y) + 4) >> 3) } }
    }
  }

  /// Weights of the orientation-free predictor: (top, left) per sample.
  private static let x8ZeroWeights: [Int] = [
    640, 640, 669, 480, 708, 354, 748, 257, 792, 198, 760, 143, 808, 101, 772, 72,
    480, 669, 537, 537, 598, 416, 661, 316, 719, 250, 707, 185, 768, 134, 745, 97,
    354, 708, 416, 598, 488, 488, 564, 388, 634, 317, 642, 241, 716, 179, 706, 132,
    257, 748, 316, 661, 388, 564, 469, 469, 543, 395, 571, 311, 655, 238, 660, 180,
    198, 792, 250, 719, 317, 634, 395, 543, 469, 469, 507, 380, 597, 299, 616, 231,
    161, 855, 206, 788, 266, 710, 340, 623, 411, 548, 455, 455, 548, 366, 576, 288,
    122, 972, 159, 914, 211, 842, 276, 758, 341, 682, 389, 584, 483, 483, 520, 390,
    110, 1172, 144, 1107, 193, 1028, 254, 932, 317, 846, 366, 731, 458, 611, 499, 499,
  ]
}

/// The 8-point integer inverse DCT of X8 blocks (11-bit cosines, an exact butterfly for the odd
/// part) and the X8 deblocking filter.
enum Vc1IntraX8Transform {
  private static let w0: Int32 = 2048, w1: Int32 = 2841, w2: Int32 = 2676, w3: Int32 = 2408
  private static let w5: Int32 = 1609, w6: Int32 = 1108, w7: Int32 = 565

  /// Inverse transforms [block] (natural order) and adds it to [dst].
  @inline(__always)
  static func add(_ block: UnsafeMutablePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int) {
    if NativeSimd.enabled { dovo_x8_idct_add(block, dst, stride) } else { addReference(block, to: dst, stride: stride) }
  }

  static func addReference(_ block: UnsafeMutablePointer<Int16>, to dst: UnsafeMutablePointer<UInt8>, stride: Int) {
    for r in 0..<8 {
      let b = block + r * 8
      let s0 = Int32(b[0]), s1 = Int32(b[1]), s2 = Int32(b[2]), s3 = Int32(b[3])
      let s4 = Int32(b[4]), s5 = Int32(b[5]), s6 = Int32(b[6]), s7 = Int32(b[7])
      let a1 = w1 &* s1 &+ w7 &* s7, a7 = w7 &* s1 &- w1 &* s7
      let a5 = w5 &* s5 &+ w3 &* s3, a3 = w3 &* s5 &- w5 &* s3
      let a2 = w2 &* s2 &+ w6 &* s6, a6 = w6 &* s2 &- w2 &* s6
      let a0 = w0 &* s0 &+ w0 &* s4, a4 = w0 &* s0 &- w0 &* s4
      let t1 = (181 &* (a1 &- a5 &+ a7 &- a3) &+ 128) &>> 8
      let t2 = (181 &* (a1 &- a5 &- a7 &+ a3) &+ 128) &>> 8
      @inline(__always) func out(_ v: Int32) -> Int16 { Int16(truncatingIfNeeded: (v &+ 128) &>> 8) }
      b[0] = out(a0 &+ a2 &+ a1 &+ a5); b[1] = out(a4 &+ a6 &+ t1)
      b[2] = out(a4 &- a6 &+ t2); b[3] = out(a0 &- a2 &+ a7 &+ a3)
      b[4] = out(a0 &- a2 &- a7 &- a3); b[5] = out(a4 &- a6 &- t2)
      b[6] = out(a4 &+ a6 &- t1); b[7] = out(a0 &+ a2 &- a1 &- a5)
    }
    for c in 0..<8 {
      let b = block + c
      let s0 = Int32(b[0]), s1 = Int32(b[8]), s2 = Int32(b[16]), s3 = Int32(b[24])
      let s4 = Int32(b[32]), s5 = Int32(b[40]), s6 = Int32(b[48]), s7 = Int32(b[56])
      let a1 = (w1 &* s1 &+ w7 &* s7 &+ 4) &>> 3, a7 = (w7 &* s1 &- w1 &* s7 &+ 4) &>> 3
      let a5 = (w5 &* s5 &+ w3 &* s3 &+ 4) &>> 3, a3 = (w3 &* s5 &- w5 &* s3 &+ 4) &>> 3
      let a2 = (w2 &* s2 &+ w6 &* s6 &+ 4) &>> 3, a6 = (w6 &* s2 &- w2 &* s6 &+ 4) &>> 3
      let a0 = (w0 &* s0 &+ w0 &* s4) &>> 3, a4 = (w0 &* s0 &- w0 &* s4) &>> 3
      let t1 = (181 &* (a1 &- a5 &+ a7 &- a3) &+ 128) &>> 8
      let t2 = (181 &* (a1 &- a5 &- a7 &+ a3) &+ 128) &>> 8
      let v: [Int32] = [a0 &+ a2 &+ a1 &+ a5, a4 &+ a6 &+ t1, a4 &- a6 &+ t2, a0 &- a2 &+ a7 &+ a3,
                        a0 &- a2 &- a7 &- a3, a4 &- a6 &- t2, a4 &+ a6 &- t1, a0 &+ a2 &- a1 &- a5]
      for y in 0..<8 {
        let r = Int32(Int16(truncatingIfNeeded: (v[y] &+ (1 << 13)) &>> 14))
        let d = dst + y * stride + c
        d[0] = UInt8(clamping: Int32(d[0]) &+ r)
      }
    }
  }

  /// Filters the edge before [p] over eight lines: [across] steps over the edge (stride for the
  /// top edge, 1 for the left one), [along] to the next line.
  static func loopFilter(_ p: UnsafeMutablePointer<UInt8>, across a: Int, along: Int, quant: Int) {
    if NativeSimd.enabled { dovo_x8_loop_filter(p, a, along, Int32(clamping: quant)) } else {
      loopFilterReference(p, across: a, along: along, quant: quant)
    }
  }

  static func loopFilterReference(_ p: UnsafeMutablePointer<UInt8>, across a: Int, along: Int, quant: Int) {
    let ql = (quant + 10) >> 3
    var q = p
    for _ in 0..<8 {
      defer { q += along }
      @inline(__always) func v(_ k: Int) -> Int { Int(q[k * a]) }
      let p0 = v(-5), p1 = v(-4), p2 = v(-3), p3 = v(-2), p4 = v(-1)
      let p5 = v(0), p6 = v(1), p7 = v(2), p8 = v(3), p9 = v(4)
      @inline(__always) func near(_ x: Int, _ y: Int) -> Int { abs(x - y) <= ql ? 1 : 0 }
      var t = near(p1, p2) + near(p2, p3) + near(p3, p4) + near(p4, p5)
      if t > 0 {
        t += near(p5, p6) + near(p6, p7) + near(p7, p8) + near(p8, p9) + near(p0, p1)
        if t >= 6 {
          var lo = min(p1, p3, p5, p8), hi = max(p1, p3, p5, p8)
          if hi - lo < 2 * quant {
            lo = min(lo, p2, p4, p6, p7)
            hi = max(hi, p2, p4, p6, p7)
            if hi - lo < 2 * quant {
              q[-2 * a] = UInt8(truncatingIfNeeded: (4 * p2 + 3 * p3 + 1 * p7 + 4) >> 3)
              q[-a] = UInt8(truncatingIfNeeded: (3 * p2 + 3 * p4 + 2 * p7 + 4) >> 3)
              q[0] = UInt8(truncatingIfNeeded: (2 * p2 + 3 * p5 + 3 * p7 + 4) >> 3)
              q[a] = UInt8(truncatingIfNeeded: (1 * p2 + 3 * p6 + 4 * p7 + 4) >> 3)
              continue
            }
          }
        }
      }
      let x0 = (2 * p3 - 5 * p4 + 5 * p5 - 2 * p6 + 4) >> 3
      guard abs(x0) < quant else { continue }
      let x1 = (2 * p1 - 5 * p2 + 5 * p3 - 2 * p4 + 4) >> 3
      let x2 = (2 * p5 - 5 * p6 + 5 * p7 - 2 * p8 + 4) >> 3
      var x = abs(x0) - min(abs(x1), abs(x2))
      let m = p4 - p5
      guard x > 0, (m ^ x0) < 0 else { continue }
      x = min((5 * x) >> 3, abs(m) >> 1)
      if m < 0 { x = -x }
      q[-a] = UInt8(truncatingIfNeeded: p4 - x)
      q[0] = UInt8(truncatingIfNeeded: p5 + x)
    }
  }
}
