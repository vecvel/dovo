// OWNER: NAT-08
//
// J-frames of Windows Media Video 8 (WmvDecoder): key frames coded 8×8 block by block with a
// spatial predictor. Each luma block picks one of twelve directional predictions from the decoded
// pixels around it (a predicted orientation corrected by a code), codes its DC and AC levels with
// table sets chosen once per picture by quantiser and mode, and gets an AC compensation from its DC
// along the chosen direction; chroma follows its luma's orientation once per macroblock. Flat
// blocks become a solid colour, and an optional filter smooths block edges.

import Foundation

final class WmvJFrame {
  private let mbW: Int
  private let mbH: Int
  /// Two entries per block column: (estimated run << 2) | orientation class, for rows y & 1.
  private var predictionTable: [Int]
  private let block = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
  private let edgeBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 48)

  // Picture state.
  private var quant = 1, dquant = 2, qsum = 1
  private var quantDcChroma = 1
  private var divideDcLuma = 0, divideDcChroma = 0
  private var useQuantMatrix = false
  private var loopFilter = false
  private var acTables = [WmvVlc?](repeating: nil, count: 4)
  private var dcTables = [WmvVlc?](repeating: nil, count: 3)
  private var orientTable: WmvVlc?
  // Block state.
  private var x = 0, y = 0
  private var edges = 0
  private var orient = 0, rawOrient = 0, chromaOrient = 0
  private var estRun = 0
  private var flatDc = false
  private var predictedDc = 0

  init(mbWidth: Int, mbHeight: Int) {
    mbW = mbWidth
    mbH = mbHeight
    predictionTable = [Int](repeating: 0, count: mbWidth * 4)
  }

  deinit {
    block.deallocate()
    edgeBuffer.deallocate()
  }

  func decode(_ r: inout M4vBitReader, frame: M4vFrame, qscale: Int, loopFilter: Bool) {
    dquant = 2 * qscale
    quant = qscale
    qsum = (qscale - 1) | 1
    self.loopFilter = loopFilter
    useQuantMatrix = r.flag()
    divideDcLuma = ((1 << 16) + (quant >> 1)) / quant
    if quant < 5 {
      quantDcChroma = quant
      divideDcChroma = divideDcLuma
    } else {
      quantDcChroma = quant + ((quant + 3) >> 3)
      divideDcChroma = ((1 << 16) + (quantDcChroma >> 1)) / quantDcChroma
    }
    acTables = [nil, nil, nil, nil]
    dcTables = [nil, nil, nil]
    orientTable = nil
    for i in predictionTable.indices { predictionTable[i] = 0 }
    for by in 0..<(mbH * 2) {
      y = by
      for bx in 0..<(mbW * 2) {
        x = bx
        guard r.bitsLeft > 0 else { return }
        let luma = frame.y.pointer(bx * 8, by * 8)
        lumaPrediction()
        guard setupPredictor(luma, frame.y.stride, chroma: 0, &r),
              decodeBlock(&r, chroma: 0, dst: luma, stride: frame.y.stride) else { return }
        if bx & by & 1 == 1 {
          chromaPrediction()
          let cb = frame.cb.pointer((bx >> 1) * 8, (by >> 1) * 8), cr = frame.cr.pointer((bx >> 1) * 8, (by >> 1) * 8)
          _ = setupPredictor(cb, frame.cb.stride, chroma: 1, &r)
          guard decodeBlock(&r, chroma: 1, dst: cb, stride: frame.cb.stride) else { return }
          _ = setupPredictor(cr, frame.cr.stride, chroma: 2, &r)
          guard decodeBlock(&r, chroma: 2, dst: cr, stride: frame.cr.stride) else { return }
        }
      }
    }
  }

  // MARK: - Tables

  private func acTable(_ mode: Int, _ r: inout M4vBitReader) -> WmvVlc {
    if let t = acTables[mode] { return t }
    let t = WmvJCodes.shared.ac[quant < 13 ? 1 : 0][mode >> 1][r.read(3)]
    acTables[mode] = t
    return t
  }

  private func dcTable(_ mode: Int, _ r: inout M4vBitReader) -> WmvVlc {
    if let t = dcTables[mode] { return t }
    let t = WmvJCodes.shared.dc[quant < 13 ? 1 : 0][r.read(3)]
    dcTables[mode] = t
    return t
  }

  private func readOrient(_ r: inout M4vBitReader) -> Int? {
    if orientTable == nil {
      let index = r.read(1 + (quant < 13 ? 1 : 0))
      orientTable = quant < 13 ? WmvJCodes.shared.orientLow[index] : WmvJCodes.shared.orientHigh[index]
    }
    return orientTable?.read(&r)
  }

  // MARK: - Coefficient codes

  private static let acExtra: [(bits: Int, extraRun: Bool, run: Int, level: Int)] = [
    (3, true, 16, 0), (3, true, 24, 0), (2, true, 4, 1), (3, true, 8, 1), (5, true, 32, 0), (4, true, 16, 1),
    (2, false, 0, 4), (2, false, 0, 8), (2, false, 0, 12), (3, false, 0, 16), (3, false, 0, 24), (2, false, 1, 3),
    (3, false, 1, 7), (2, true, 16, 0), (2, true, 20, 0), (2, true, 24, 0), (2, true, 28, 0), (4, true, 32, 0),
    (4, true, 48, 0), (2, true, 4, 1), (3, true, 8, 1), (4, true, 16, 1), (2, false, 0, 4), (3, false, 0, 8),
    (4, false, 0, 16), (2, false, 1, 3), (3, false, 1, 7),
  ]

  private static let mixedRunLevel: [UInt8] = [
    0x22, 0x32, 0x33, 0x53, 0x23, 0x42, 0x43, 0x63, 0x24, 0x52, 0x34, 0x73, 0x25, 0x62, 0x44, 0x83,
    0x26, 0x72, 0x35, 0x54, 0x27, 0x82, 0x45, 0x64, 0x28, 0x92, 0x36, 0x74, 0x29, 0xA2, 0x46, 0x84,
  ]

  /// One AC symbol: run, level (magnitude − 1) and whether it is the last.
  private func acSymbol(_ table: WmvVlc, _ r: inout M4vBitReader) -> (run: Int, level: Int, final: Bool)? {
    guard var i = table.read(&r) else { return nil }
    if i < 46 {
      let final = i > 22
      if final { i -= 23 }
      let level = (0xE50000 >> (i & 0x1E)) & 3
      let mask = 0x01030F >> (level << 3)
      return (i & mask & 0xFF, level, final)
    }
    if i < 73 {
      let e = Self.acExtra[i - 46]
      let extra = r.read(e.bits)
      let mask = e.extraRun ? 0xFF : 0
      return (e.run + (extra & mask), e.level + (extra & ~mask), i - 46 > 12)
    }
    if i < 75 {
      let v = Int(Self.mixedRunLevel[r.read(5)])
      return (v >> 4, v & 0x0F, i & 1 == 0)
    }
    let level = r.read(7 - 3 * (i & 1))
    let run = r.read(6)
    return (run, level, r.flag())
  }

  private static let dcOffset = [0, 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193]

  /// The DC level and whether the block ends with it.
  private func dcSymbol(_ mode: Int, _ r: inout M4vBitReader) -> (level: Int, final: Bool)? {
    let table = dcTable(mode, &r)
    guard var i = table.read(&r) else { return nil }
    let final = i > 16
    if final { i -= 17 }
    if i <= 0 { return (0, final) }
    var c = (i + 1) >> 1
    if c > 1 { c -= 1 }
    let e = r.read(c)
    let magnitude = Self.dcOffset[i] + (e >> 1)
    return (e & 1 == 1 ? -magnitude : magnitude, final)
  }

  // MARK: - Prediction

  private func lumaPrediction() {
    edges = (x == 0 ? 1 : 0) | (y == 0 ? 2 : 0) | (x >= 2 * mbW - 1 ? 4 : 0)
    switch edges & 3 {
    case 1:
      estRun = predictionTable[(y & 1) == 0 ? 1 : 0] >> 2
      orient = 1
      return
    case 2:
      estRun = predictionTable[2 * x - 2] >> 2
      orient = 2
      return
    case 3:
      estRun = 16
      orient = 0
      return
    default: break
    }
    var b = predictionTable[2 * x + ((y & 1) == 0 ? 1 : 0)]
    var a = predictionTable[2 * x - 2 + (y & 1)]
    var c = predictionTable[2 * x - 2 + ((y & 1) == 0 ? 1 : 0)]
    estRun = min(b, a)
    if x & y != 0 { estRun = min(c, estRun) }
    estRun >>= 2
    a &= 3
    b &= 3
    c &= 3
    let i = Int((UInt64(0xFFEA_F4C4) >> UInt64(2 * b + 8 * a)) & 3)
    orient = i != 3 ? i : Int((UInt64(0xFFEAD8) >> UInt64(2 * c + 8 * (quant > 12 ? 1 : 0))) & 3)
  }

  private func chromaPrediction() {
    edges = ((x >> 1) == 0 ? 1 : 0) | ((y >> 1) == 0 ? 2 : 0) | (x >= 2 * mbW - 1 ? 4 : 0)
    rawOrient = 0
    if edges & 3 != 0 {
      chromaOrient = 4 << ((0xCC >> edges) & 1)
      return
    }
    chromaOrient = (predictionTable[2 * x - 2] & 3) << 2
  }

  private static let orientTable: [[Int]] = [
    [0, 8, 4, 10, 11, 2, 6, 9, 1, 3, 5, 7], [4, 0, 8, 11, 10, 3, 5, 2, 6, 9, 1, 7], [8, 0, 4, 10, 11, 1, 7, 2, 6, 9, 3, 5],
  ]

  /// Gathers the edge pixels and picks the block's spatial predictor.
  private func setupPredictor(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, chroma: Int, _ r: inout M4vBitReader) -> Bool {
    let (range, sum) = gatherEdges(dst, stride)
    let q: Int
    if chroma > 0 {
      orient = chromaOrient
      q = quantDcChroma
    } else {
      q = quant
    }
    flatDc = false
    var s = sum
    if range < q || range < 3 {
      orient = 0
      if range < 3 {
        flatDc = true
        s += 9
        predictedDc = (s * 6899) >> 17
      }
    }
    if chroma > 0 { return true }
    if range < 2 * quant {
      if edges & 3 == 0 {
        if orient == 1 { orient = 11 }
        if orient == 2 { orient = 10 }
      } else {
        orient = 0
      }
      rawOrient = 0
    } else {
      guard let code = readOrient(&r), code >= 0, code < 12 else { return false }
      rawOrient = code
      orient = Self.orientTable[min(orient, 2)][code]
    }
    return true
  }

  // Edge buffer areas: left of the left column, left column, corner, top row (16), above the top.
  private static let area1 = 0, area2 = 8, area3 = 16, area4 = 17, area5 = 25, area6 = 33

  private func gatherEdges(_ src: UnsafeMutablePointer<UInt8>, _ stride: Int) -> (range: Int, sum: Int) {
    let e = edgeBuffer
    if edges & 3 == 3 {
      e.update(repeating: 0x80, count: 41)
      return (0, 0x80 * (8 + 1 + 8 + 2))
    }
    var minPixel = 256, maxPixel = -1, sum = 0
    if edges & 1 == 0 {
      var p = src - 1
      for i in (0..<8).reversed() {
        e[Self.area1 + i] = p[-1]
        let c = Int(p[0])
        sum += c
        minPixel = min(minPixel, c)
        maxPixel = max(maxPixel, c)
        e[Self.area2 + i] = p[0]
        p += stride
      }
    }
    if edges & 2 == 0 {
      let top = src - stride
      var last: UInt8 = 0
      for i in 0..<8 {
        let c = top[i]
        last = c
        sum += Int(c)
        minPixel = min(minPixel, Int(c))
        maxPixel = max(maxPixel, Int(c))
      }
      if edges & 4 != 0 {
        (e + Self.area5).update(repeating: last, count: 8)
        (e + Self.area4).update(from: top, count: 8)
      } else {
        (e + Self.area4).update(from: top, count: 16)
      }
      (e + Self.area6).update(from: top - stride, count: 8)
    }
    if edges & 3 != 0 {
      let avg = UInt8(truncatingIfNeeded: (sum + 4) >> 3)
      if edges & 1 != 0 {
        e.update(repeating: avg, count: 17)
      } else {
        (e + Self.area3).update(repeating: avg, count: 25)
      }
      sum += Int(avg) * 9
    } else {
      let c = (src - 1 - stride).pointee
      e[Self.area3] = c
      sum += Int(c)
    }
    sum += Int(e[Self.area5]) + Int(e[Self.area5 + 1])
    return (maxPixel - minPixel, sum)
  }

  // MARK: - Blocks

  private static let quantTable: [Int] = [
    256, 256, 256, 256, 256, 256, 259, 262, 265, 269, 272, 275, 278, 282, 285, 288, 292, 295, 299, 303, 306, 310, 314,
    317, 321, 325, 329, 333, 337, 341, 345, 349, 353, 358, 362, 366, 371, 375, 379, 384, 389, 393, 398, 403, 408, 413,
    417, 422, 428, 433, 438, 443, 448, 454, 459, 465, 470, 476, 482, 488, 493, 499, 505, 511,
  ]

  private func decodeBlock(_ r: inout M4vBitReader, chroma: Int, dst: UnsafeMutablePointer<UInt8>, stride: Int) -> Bool {
    block.update(repeating: 0, count: 64)
    let dcMode = chroma > 0 ? 2 : (estRun != 0 ? 1 : 0)
    guard let (firstLevel, finalDc) = dcSymbol(dcMode, &r) else { return false }
    var dcLevel = firstLevel
    var n = 0
    var zerosOnly = false
    var placed = false
    if !finalDc {
      var matrix = useQuantMatrix
      var acMode: Int, est: Int
      if chroma > 0 {
        acMode = 1
        est = 64
      } else {
        if rawOrient < 3 { matrix = false }
        if rawOrient > 4 {
          acMode = 0
          est = 64
        } else if estRun > 1 {
          acMode = 2
          est = estRun
        } else {
          acMode = 3
          est = 64
        }
      }
      var table = acTable(acMode, &r)
      let scan = WmvCodes.shared.scan[[0, 2, 3][(0x928548 >> (2 * orient)) & 3]]
      var pos = 0
      var final = false
      repeat {
        n += 1
        if n >= est {
          acMode = 3
          table = acTable(3, &r)
        }
        guard let symbol = acSymbol(table, &r) else { return false }
        final = symbol.final
        pos += symbol.run + 1
        guard pos <= 63 else { return false }
        var level = (symbol.level + 1) * dquant + qsum
        if r.flag() { level = -level }
        if matrix { level = (level * Self.quantTable[pos]) >> 8 }
        block[Int(scan[pos])] = Int16(clamping: level)
      } while !final
    } else {
      if flatDc, dcLevel >= -1, dcLevel <= 1 {
        let divide = chroma == 0 ? divideDcLuma : divideDcChroma
        let q = chroma == 0 ? quant : quantDcChroma
        dcLevel += (predictedDc * divide + (1 << 12)) >> 13
        fill(dst, stride, UInt8(max(0, min(255, (dcLevel * q + 4) >> 3))))
        placed = true
      } else {
        zerosOnly = dcLevel == 0
      }
    }
    if !placed {
      block[0] = Int16(clamping: dcLevel * (chroma == 0 ? quant : quantDcChroma))
      if !(dcLevel >= -1 && dcLevel <= 1), edges & 3 != 3 {
        let direction = (0x6A017C >> (orient * 2)) & 3
        if direction != 3 { acCompensation(direction, Int(block[0])) }
      }
      if flatDc {
        fill(dst, stride, UInt8(clamping: predictedDc))
      } else {
        WmvSpatial.predict(orient, edgeBuffer, dst, stride)
      }
      if !zerosOnly {
        WmvIdct.transform8x8(block)
        M4vIdct.store(block, to: dst, stride: stride, add: true)
      }
    }
    if chroma == 0 { predictionTable[x * 2 + (y & 1)] = (n << 2) + (orient == 4 ? 1 : 0) + (orient == 8 ? 2 : 0) }
    if loopFilter {
      if !(edges & 2 != 0 || (zerosOnly && (orient | 4) == 4)) { WmvJFilter.filter(dst, step: stride, along: 1, quant: quant) }
      if !(edges & 1 != 0 || (zerosOnly && (orient | 8) == 8)) { WmvJFilter.filter(dst, step: 1, along: stride, quant: quant) }
    }
    return true
  }

  private func fill(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, _ value: UInt8) {
    for row in 0..<8 { (dst + row * stride).update(repeating: value, count: 8) }
  }

  /// Removes from the AC terms what the DC implies along the prediction direction.
  private func acCompensation(_ direction: Int, _ dc: Int) {
    func t(_ k: Int) -> Int16 { Int16(truncatingIfNeeded: (k * dc + 0x8000) >> 16) }
    func sub(_ x: Int, _ y: Int, _ v: Int16) { block[x + y * 8] &-= v }
    func add(_ x: Int, _ y: Int, _ v: Int16) { block[x + y * 8] &+= v }
    switch direction {
    case 0:
      var v = t(3811); sub(1, 0, v); sub(0, 1, v)
      v = t(487); sub(2, 0, v); sub(0, 2, v)
      v = t(506); sub(3, 0, v); sub(0, 3, v)
      v = t(135); sub(4, 0, v); sub(0, 4, v); add(2, 1, v); add(1, 2, v); add(3, 1, v); add(1, 3, v)
      v = t(173); sub(5, 0, v); sub(0, 5, v)
      v = t(61); sub(6, 0, v); sub(0, 6, v); add(5, 1, v); add(1, 5, v)
      v = t(42); sub(7, 0, v); sub(0, 7, v); add(4, 1, v); add(1, 4, v); add(4, 4, v)
      v = t(1084); add(1, 1, v)
    case 1:
      sub(0, 1, t(6269)); sub(0, 3, t(708)); sub(0, 5, t(172)); sub(0, 7, t(73))
    default:
      sub(1, 0, t(6269)); sub(3, 0, t(708)); sub(5, 0, t(172)); sub(7, 0, t(73))
    }
  }
}

/// The twelve spatial predictors over the gathered edge pixels.
enum WmvSpatial {
  private static let a1 = 0, a2 = 8, a3 = 16, a4 = 17, a6 = 33

  private static let zeroWeights: [Int] = [
    640, 640, 669, 480, 708, 354, 748, 257, 792, 198, 760, 143, 808, 101, 772, 72,
    480, 669, 537, 537, 598, 416, 661, 316, 719, 250, 707, 185, 768, 134, 745, 97,
    354, 708, 416, 598, 488, 488, 564, 388, 634, 317, 642, 241, 716, 179, 706, 132,
    257, 748, 316, 661, 388, 564, 469, 469, 543, 395, 571, 311, 655, 238, 660, 180,
    198, 792, 250, 719, 317, 634, 395, 543, 469, 469, 507, 380, 597, 299, 616, 231,
    161, 855, 206, 788, 266, 710, 340, 623, 411, 548, 455, 455, 548, 366, 576, 288,
    122, 972, 159, 914, 211, 842, 276, 758, 341, 682, 389, 584, 483, 483, 520, 390,
    110, 1172, 144, 1107, 193, 1028, 254, 932, 317, 846, 366, 731, 458, 611, 499, 499,
  ]

  static func predict(_ mode: Int, _ s: UnsafeMutablePointer<UInt8>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    func px(_ i: Int) -> Int { Int(s[i]) }
    func put(_ x: Int, _ y: Int, _ v: Int) { dst[y * stride + x] = UInt8(truncatingIfNeeded: v) }
    switch mode {
    case 0:
      var left = [[Int]](repeating: [Int](repeating: 0, count: 8), count: 2)
      var top = [[Int]](repeating: [Int](repeating: 0, count: 8), count: 2)
      for i in 0..<8 {
        let a = px(a2 + 7 - i) << 4
        for j in 0..<8 {
          let p = abs(i - j)
          left[p & 1][j] += a >> (p >> 1)
        }
      }
      for i in 0..<12 {
        let a = px(a4 + i) << 4
        let from = i < 8 ? 0 : (i < 10 ? 5 : 7)
        for j in from..<8 {
          let p = abs(i - j)
          top[p & 1][j] += a >> (p >> 1)
        }
      }
      for i in 0..<8 {
        top[0][i] += (top[1][i] * 181 + 128) >> 8
        left[0][i] += (left[1][i] * 181 + 128) >> 8
      }
      for y in 0..<8 {
        for x in 0..<8 {
          put(x, y, (top[0][x] * zeroWeights[y * 16 + x * 2] + left[0][y] * zeroWeights[y * 16 + x * 2 + 1] + 0x8000) >> 16)
        }
      }
    case 1:
      for y in 0..<8 { for x in 0..<8 { put(x, y, px(a4 + min(2 * y + x + 2, 15))) } }
    case 2:
      for y in 0..<8 { for x in 0..<8 { put(x, y, px(a4 + 1 + y + x)) } }
    case 3:
      for y in 0..<8 { for x in 0..<8 { put(x, y, px(a4 + ((y + 1) >> 1) + x)) } }
    case 4:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (px(a4 + x) + px(a6 + x) + 1) >> 1) } }
    case 5:
      for y in 0..<8 {
        for x in 0..<8 { put(x, y, 2 * x - y < 0 ? px(a2 + 9 + 2 * x - y) : px(a4 + x - ((y + 1) >> 1))) }
      }
    case 6:
      for y in 0..<8 { for x in 0..<8 { put(x, y, px(a3 - y + x)) } }
    case 7:
      for y in 0..<8 {
        for x in 0..<8 {
          put(x, y, x - 2 * y > 0 ? (px(a3 - 1 + x - 2 * y) + px(a3 + x - 2 * y) + 1) >> 1 : px(a2 + 8 - y + (x >> 1)))
        }
      }
    case 8:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (px(a1 + 7 - y) + px(a2 + 7 - y) + 1) >> 1) } }
    case 9:
      for y in 0..<8 { for x in 0..<8 { put(x, y, px(a2 + 6 - min(x + y, 6))) } }
    case 10:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (px(a2 + 7 - y) * (8 - x) + px(a4 + x) * x + 4) >> 3) } }
    default:
      for y in 0..<8 { for x in 0..<8 { put(x, y, (px(a2 + 7 - y) * y + px(a4 + x) * (8 - y) + 4) >> 3) } }
    }
  }
}

/// The J-frame block edge filter.
enum WmvJFilter {
  /// Filters the edge before [ptr] ([step] across it) at 8 positions [along] apart.
  static func filter(_ ptr: UnsafeMutablePointer<UInt8>, step: Int, along: Int, quant: Int) {
    let ql = (quant + 10) >> 3
    for i in 0..<8 {
      let q = ptr + i * along
      let p = (-5...4).map { Int(q[$0 * step]) }
      var t = (abs(p[1] - p[2]) <= ql ? 1 : 0) + (abs(p[2] - p[3]) <= ql ? 1 : 0) + (abs(p[3] - p[4]) <= ql ? 1 : 0)
        + (abs(p[4] - p[5]) <= ql ? 1 : 0)
      if t > 0 {
        t += (abs(p[5] - p[6]) <= ql ? 1 : 0) + (abs(p[6] - p[7]) <= ql ? 1 : 0) + (abs(p[7] - p[8]) <= ql ? 1 : 0)
          + (abs(p[8] - p[9]) <= ql ? 1 : 0) + (abs(p[0] - p[1]) <= ql ? 1 : 0)
        if t >= 6 {
          var lo = min(p[1], p[3], p[5], p[8]), hi = max(p[1], p[3], p[5], p[8])
          if hi - lo < 2 * quant {
            lo = min(lo, p[2], p[4], p[6], p[7])
            hi = max(hi, p[2], p[4], p[6], p[7])
            if hi - lo < 2 * quant {
              q[-2 * step] = UInt8((4 * p[2] + 3 * p[3] + 1 * p[7] + 4) >> 3)
              q[-1 * step] = UInt8((3 * p[2] + 3 * p[4] + 2 * p[7] + 4) >> 3)
              q[0] = UInt8((2 * p[2] + 3 * p[5] + 3 * p[7] + 4) >> 3)
              q[step] = UInt8((1 * p[2] + 3 * p[6] + 4 * p[7] + 4) >> 3)
              continue
            }
          }
        }
      }
      let x0 = (2 * p[3] - 5 * p[4] + 5 * p[5] - 2 * p[6] + 4) >> 3
      guard abs(x0) < quant else { continue }
      let x1 = (2 * p[1] - 5 * p[2] + 5 * p[3] - 2 * p[4] + 4) >> 3
      let x2 = (2 * p[5] - 5 * p[6] + 5 * p[7] - 2 * p[8] + 4) >> 3
      var x = abs(x0) - min(abs(x1), abs(x2))
      var m = p[4] - p[5]
      guard x > 0, (m ^ x0) < 0 else { continue }
      let negative = m < 0
      m = abs(m) >> 1
      x = min((5 * x) >> 3, m)
      if negative { x = -x }
      q[-step] = UInt8(truncatingIfNeeded: p[4] - x)
      q[0] = UInt8(truncatingIfNeeded: p[5] + x)
    }
  }
}

/// The J-frame code readers, built once.
final class WmvJCodes {
  static let shared = WmvJCodes()
  /// [quant < 13][intra / inter][table]
  let ac: [[[WmvVlc]]]
  /// [quant < 13][table]
  let dc: [[WmvVlc]]
  let orientHigh: [WmvVlc]
  let orientLow: [WmvVlc]

  private init() {
    func table(_ flat: [UInt8], _ index: Int, _ size: Int) -> WmvVlc {
      let start = index * size * 2
      let pairs = stride(from: start, to: start + size * 2, by: 2)
      return WmvVlc(symbols: pairs.map { Int(flat[$0]) }, lengths: pairs.map { flat[$0 + 1] }, rootBits: 9)
    }
    ac = (0..<2).map { q in (0..<2).map { m in (0..<8).map { t in table(WmvTables.jAc, (q * 2 + m) * 8 + t, 77) } } }
    dc = (0..<2).map { q in (0..<8).map { t in table(WmvTables.jDc, q * 8 + t, 34) } }
    orientHigh = (0..<2).map { table(WmvTables.jOrientHigh, $0, 12) }
    orientLow = (0..<4).map { table(WmvTables.jOrientLow, $0, 12) }
  }
}
