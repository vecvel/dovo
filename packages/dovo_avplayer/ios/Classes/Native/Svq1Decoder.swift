// OWNER: NAT-09
//
// Sorenson Video 1 ('SVQ1'; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"): a
// hierarchical multistage vector quantizer over 4:1:0 planes. A 16×16 block is split recursively
// (16×16, 16×8, 8×8, 8×4, 4×4, 4×2) where a bit asks for it; each leaf vector gets a mean and up
// to six stages of 16-entry codebook vectors, summed with saturation. Inter frames code each block
// as a skip, an intra block, or a half-pel motion copy (one vector or four) plus a residual vector
// tree, with motion vectors predicted from their neighbours' median. The arithmetic follows the
// format's packed four-samples-per-word evaluation, including how it saturates.

import Foundation

final class Svq1Codec: FrameCodec {
  private var width: Int
  private var height: Int
  private var planes: [[UInt8]] = []
  private var reference: [[UInt8]] = []
  private var strides: [Int] = []
  private var rows: [Int] = []
  private var haveReference = false
  private var lastTemporalReference = 0
  private let hasExtra: Bool

  private static func vlc(_ pairs: [UInt16], from: Int = 0, count: Int, bits: Int) -> VideoVlc {
    let codes = (0..<count).map { UInt32(pairs[2 * (from + $0)]) }
    let lengths = (0..<count).map { UInt8(pairs[2 * (from + $0) + 1]) }
    return VideoVlc(codes: codes, lengths: lengths, rootBits: bits)
  }

  private static let blockType = vlc(ClassicVideoTables.svq1BlockTypeCodes, count: 4, bits: 3)
  private static let intraStages = (0..<6).map { vlc(ClassicVideoTables.svq1IntraStageCodes, from: $0 * 8, count: 8, bits: 4) }
  private static let interStages = (0..<6).map { vlc(ClassicVideoTables.svq1InterStageCodes, from: $0 * 8, count: 8, bits: 3) }
  private static let intraMean = vlc(ClassicVideoTables.svq1IntraMeanCodes, count: 256, bits: 8)
  private static let interMean = vlc(ClassicVideoTables.svq1InterMeanCodes, count: 512, bits: 9)
  /// Motion vector components: a magnitude code (H.263 motion code lengths) then a sign bit.
  private static let motion: VideoVlc = {
    let codes: [(UInt32, UInt8)] = [
      (1, 1), (1, 2), (1, 3), (1, 4), (3, 6), (5, 7), (4, 7), (3, 7), (11, 9), (10, 9), (9, 9), (17, 10), (16, 10),
      (15, 10), (14, 10), (13, 10), (12, 10), (23, 11), (22, 11), (21, 11), (20, 11), (19, 11), (18, 11), (17, 11),
      (16, 11), (31, 12), (30, 12), (29, 12), (28, 12), (27, 12), (26, 12), (25, 12), (24, 12),
    ]
    return VideoVlc(codes: codes.map(\.0), lengths: codes.map(\.1), rootBits: 7)
  }()
  private static let intraBooks: [[Int8]] = [ClassicVideoTables.svq1IntraCodebook4x2, ClassicVideoTables.svq1IntraCodebook4x4,
                                             ClassicVideoTables.svq1IntraCodebook8x4, ClassicVideoTables.svq1IntraCodebook8x8]
  private static let interBooks: [[Int8]] = [ClassicVideoTables.svq1InterCodebook4x2, ClassicVideoTables.svq1InterCodebook4x4,
                                             ClassicVideoTables.svq1InterCodebook8x4, ClassicVideoTables.svq1InterCodebook8x8]
  private static let sizes = [(160, 120), (128, 96), (176, 144), (352, 288), (704, 576), (240, 180), (320, 240)]

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    hasExtra = !config.extra.isEmpty
  }

  func resetCodec() { haveReference = false }

  private func allocate() {
    let lw = (width + 15) & ~15, lh = (height + 15) & ~15
    let cw = ((width / 4) + 15) & ~15, ch = ((height / 4) + 15) & ~15
    strides = [lw, cw, cw]
    rows = [lh, ch, ch]
    planes = (0..<3).map { [UInt8](repeating: 0, count: strides[$0] * rows[$0]) }
    reference = planes
    haveReference = false
  }

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    var b = [UInt8](packet)
    guard b.count >= 4 else { return nil }
    let frameCode = (Int(b[0]) << 14) | (Int(b[1]) << 6) | (Int(b[2]) >> 2)
    guard frameCode & ~0x70 == 0, frameCode & 0x60 != 0 else { return nil }
    if frameCode != 0x20 {
      // Later versions scramble the first header words.
      guard b.count >= 36 else { return nil }
      func word(_ i: Int) -> UInt32 { UInt32(b[4 + 4 * i]) | UInt32(b[5 + 4 * i]) << 8 | UInt32(b[6 + 4 * i]) << 16 | UInt32(b[7 + 4 * i]) << 24 }
      for i in 0..<4 {
        let w = word(i)
        let v = (w << 16 | w >> 16) ^ word(7 - i)
        for k in 0..<4 { b[4 + 4 * i + k] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(k))) }
      }
    }
    b += [UInt8](repeating: 0, count: videoBitPadding)
    return b.withUnsafeBufferPointer { buf -> DecodedFrame? in
      var r = VideoBitReader(buf.baseAddress!, count: packet.count)
      r.skip(22)
      let temporal = r.read(8)
      let buggy = temporal == 0 && lastTemporalReference == 0 && !hasExtra
      lastTemporalReference = temporal
      let type = r.read(2)
      guard type <= 2 else { return nil }
      let intra = type == 0, droppable = type == 2
      if intra {
        if frameCode == 0x50 || frameCode == 0x60 { r.skip(16) }
        if (frameCode ^ 0x10) >= 0x50 {
          // A scrambled text message.
          let length = r.read(8)
          r.skip(8 * length)
        }
        r.skip(5)
        let code = r.read(3)
        let w: Int, h: Int
        if code == 7 {
          w = r.read(12)
          h = r.read(12)
          guard w > 0, h > 0 else { return nil }
        } else {
          (w, h) = Self.sizes[code]
        }
        if w != width || h != height || planes.isEmpty {
          width = w
          height = h
          allocate()
        }
      }
      if planes.isEmpty { allocate() }
      if r.bit() == 1 {
        r.skip(2)
        guard r.read(2) == 0 else { return nil }
      }
      if r.bit() == 1 {
        r.skip(8)
        while r.bitsLeft > 0, r.bit() == 1 { r.skip(8) }
      }
      guard r.bitsLeft > 0 else { return nil }
      guard intra || haveReference else { return nil }
      var current = planes
      for p in 0..<3 {
        let pitch = strides[p], pw = pitch, ph = rows[p]
        if intra {
          for y in stride(from: 0, to: ph, by: 16) {
            for x in stride(from: 0, to: pw, by: 16) {
              guard intraBlock(&r, &current[p], y * pitch + x, pitch) else { return nil }
            }
          }
        } else {
          var motion = [(x: Int, y: Int)](repeating: (0, 0), count: pw / 8 + 3)
          for y in stride(from: 0, to: ph, by: 16) {
            for x in stride(from: 0, to: pw, by: 16) {
              guard deltaBlock(&r, &current[p], reference[p], pitch, &motion, x, y, pw, ph, buggy) else { return nil }
            }
            motion[0] = (0, 0)
          }
        }
      }
      planes = current
      if !droppable {
        reference = current
        haveReference = true
      }
      var f = DecodedFrame.blank(.yuv(shiftX: 2, shiftY: 2), width: width, height: height)
      for p in 0..<3 {
        let w = f.planeWidth(p), h = f.planeHeight(p), pitch = strides[p]
        for y in 0..<min(h, rows[p]) { for x in 0..<min(w, pitch) { f.planes8[p][y * w + x] = current[p][y * pitch + x] } }
      }
      return f
    }
  }

  // MARK: Vector trees

  private func intraBlock(_ r: inout VideoBitReader, _ plane: inout [UInt8], _ origin: Int, _ stride: Int) -> Bool {
    vectors(&r, &plane, origin, stride, intra: true, buggy: false)
  }

  /// Decodes a block's vector tree, adding to the plane (inter) or replacing it (intra).
  private func vectors(_ r: inout VideoBitReader, _ plane: inout [UInt8], _ origin: Int, _ stride: Int, intra: Bool, buggy: Bool) -> Bool {
    // Breadth-first list of (offset), tracking the level as the format does.
    var list = [Int](repeating: 0, count: 64)
    list[0] = origin
    var n = 1, m = 1, level = 5
    var i = 0
    while i < n {
      var stop = false
      while level > 0 {
        if i == m {
          m = n
          level -= 1
          if level == 0 { break }
        }
        if r.bit() == 0 { stop = true; break }
        guard n + 2 <= 63 else { return false }
        list[n] = list[i]
        list[n + 1] = list[i] + ((level & 1 == 1 ? stride : 1) << ((level >> 1) + 1))
        n += 2
        i += 1
      }
      _ = stop
      guard i < n else { break }
      let dst = list[i]
      let w = 1 << ((4 + level) / 2), h = 1 << ((3 + level) / 2)
      let stages = r.vlc(intra ? Self.intraStages[level] : Self.interStages[level]) - 1
      guard stages >= -1 else { return false }
      if stages == -1 {
        if intra { for y in 0..<h { for x in 0..<w { plane[dst + y * stride + x] = 0 } } }
        i += 1
        continue
      }
      guard !(stages > 0 && level >= 4) else { return false }
      var mean: Int
      if intra {
        mean = r.vlc(Self.intraMean)
      } else {
        mean = r.vlc(Self.interMean) - 256
        if buggy {
          if mean == -128 { mean = 128 } else if mean == 128 { mean = -128 }
        }
      }
      if intra, stages == 0 {
        let v = UInt8(truncatingIfNeeded: mean)
        for y in 0..<h { for x in 0..<w { plane[dst + y * stride + x] = v } }
        i += 1
        continue
      }
      var entries = [Int](repeating: 0, count: 6)
      if stages > 0 {
        let cache = r.read(4 * stages)
        for j in 0..<stages { entries[j] = ((cache >> (4 * (stages - j - 1))) & 0xF) + 16 * j }
      }
      let book = level < 4 ? (intra ? Self.intraBooks[level] : Self.interBooks[level]) : []
      let vectorSize = w * h
      let base = UInt32(truncatingIfNeeded: mean - stages * 128)
      let packedMean = base << 16 &+ base
      for y in 0..<h {
        for x4 in 0..<(w / 4) {
          let o = dst + y * stride + x4 * 4
          var n1 = packedMean, n2 = packedMean
          if !intra {
            let current = UInt32(plane[o]) | UInt32(plane[o + 1]) << 8 | UInt32(plane[o + 2]) << 16 | UInt32(plane[o + 3]) << 24
            n1 = packedMean &+ ((current & 0xFF00_FF00) >> 8)
            n2 = packedMean &+ (current & 0x00FF_00FF)
          }
          for j in 0..<stages {
            let k = entries[j] * vectorSize + y * w + x4 * 4
            let word = UInt32(UInt8(bitPattern: book[k])) | UInt32(UInt8(bitPattern: book[k + 1])) << 8
              | UInt32(UInt8(bitPattern: book[k + 2])) << 16 | UInt32(UInt8(bitPattern: book[k + 3])) << 24
            let biased = word ^ 0x8080_8080
            n1 = n1 &+ ((biased & 0xFF00_FF00) >> 8)
            n2 = n2 &+ (biased & 0x00FF_00FF)
          }
          n1 = Self.saturate(n1)
          n2 = Self.saturate(n2)
          let out = n1 << 8 | n2
          plane[o] = UInt8(truncatingIfNeeded: out)
          plane[o + 1] = UInt8(truncatingIfNeeded: out >> 8)
          plane[o + 2] = UInt8(truncatingIfNeeded: out >> 16)
          plane[o + 3] = UInt8(truncatingIfNeeded: out >> 24)
        }
      }
      i += 1
    }
    return true
  }

  /// Clamps two 16-bit lanes to 0…255 the way the packed evaluation does.
  @inline(__always)
  private static func saturate(_ v: UInt32) -> UInt32 {
    guard v & 0xFF00_FF00 != 0 else { return v }
    let keep = ((v >> 15 & 0x0001_0001) | 0x0100_0100) &- 0x0001_0001
    var x = v &+ 0x7F00_7F00
    x |= ((~x >> 15 & 0x0001_0001) | 0x0100_0100) &- 0x0001_0001
    return x & keep & 0x00FF_00FF
  }

  // MARK: Inter blocks

  private func motionVector(_ r: inout VideoBitReader, _ predictors: [(x: Int, y: Int)]) -> (x: Int, y: Int)? {
    var out = (x: 0, y: 0)
    for c in 0..<2 {
      var d = r.vlc(Self.motion)
      guard d >= 0 else { return nil }
      if d != 0, r.bit() == 1 { d = -d }
      let a = c == 0 ? predictors.map(\.x) : predictors.map(\.y)
      let median = max(min(a[0], a[1]), min(max(a[0], a[1]), a[2]))
      var v = (d + median) & 63
      if v >= 32 { v -= 64 }
      if c == 0 { out.x = v } else { out.y = v }
    }
    return out
  }

  /// A [size]×[size] block at ([dx], [dy]) from the reference at ([x], [y]) moved by the half-pel
  /// vector ([mx], [my]) (rounding up).
  private func predict(_ dst: inout [UInt8], _ src: [UInt8], _ stride: Int, dx: Int, dy: Int, x: Int, y: Int,
                       _ mx: Int, _ my: Int, _ size: Int) {
    let sx = x + (mx >> 1), sy = y + (my >> 1)
    let hx = mx & 1, hy = my & 1
    for yy in 0..<size {
      for xx in 0..<size {
        let s = (sy + yy) * stride + sx + xx
        // Vectors are clipped to the plane; reads past its end (corrupt input) see the last sample.
        @inline(__always) func at(_ i: Int) -> Int { Int(src[max(0, min(i, src.count - 1))]) }
        let a = at(s)
        let v: Int
        switch (hx, hy) {
        case (0, 0): v = a
        case (1, 0): v = (a + at(s + 1) + 1) >> 1
        case (0, 1): v = (a + at(s + stride) + 1) >> 1
        default: v = (a + at(s + 1) + at(s + stride) + at(s + stride + 1) + 2) >> 2
        }
        dst[(dy + yy) * stride + dx + xx] = UInt8(v)
      }
    }
  }

  private func deltaBlock(_ r: inout VideoBitReader, _ plane: inout [UInt8], _ previous: [UInt8], _ stride: Int,
                          _ motion: inout [(x: Int, y: Int)], _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ buggy: Bool) -> Bool {
    let type = r.vlc(Self.blockType)
    let column = x / 8
    if type == 0 || type == 3 {
      motion[0] = (0, 0)
      motion[column + 2] = (0, 0)
      motion[column + 3] = (0, 0)
    }
    switch type {
    case 0:
      for yy in 0..<16 { for xx in 0..<16 { plane[(y + yy) * stride + x + xx] = previous[(y + yy) * stride + x + xx] } }
      return true
    case 1:
      let predictors = y == 0 ? [motion[0], motion[0], motion[0]] : [motion[0], motion[column + 2], motion[column + 4]]
      guard let mv = motionVector(&r, predictors) else { return false }
      motion[0] = mv
      motion[column + 2] = mv
      motion[column + 3] = mv
      let mx = min(max(mv.x, -2 * x), 2 * (w - x - 16)), my = min(max(mv.y, -2 * y), 2 * (h - y - 16))
      predict(&plane, previous, stride, dx: x, dy: y, x: x, y: y, mx, my, 16)
      return vectors(&r, &plane, y * stride + x, stride, intra: false, buggy: buggy)
    case 2:
      // Four vectors (one per 8×8 quarter), each predicted from those decoded before it.
      let above = y == 0 ? nil : (motion[column + 2], motion[column + 3], motion[column + 4])
      guard let v0 = motionVector(&r, [motion[0], above?.0 ?? motion[0], above?.2 ?? motion[0]]) else { return false }
      guard let v1 = motionVector(&r, [v0, above?.1 ?? v0, above?.2 ?? v0]) else { return false }
      motion[0] = v1
      guard let v2 = motionVector(&r, [v0, v1, motion[column + 1]]) else { return false }
      motion[column + 2] = v2
      guard let v3 = motionVector(&r, [v0, v1, v2]) else { return false }
      motion[column + 3] = v3
      for (k, v) in [v0, v1, v2, v3].enumerated() {
        var mx = v.x + (k & 1) * 16, my = v.y + (k >> 1) * 16
        mx = min(max(mx, -2 * x), 2 * (w - x - 8))
        my = min(max(my, -2 * y), 2 * (h - y - 8))
        predict(&plane, previous, stride, dx: x + (k & 1) * 8, dy: y + (k >> 1) * 8, x: x, y: y, mx, my, 8)
      }
      return vectors(&r, &plane, y * stride + x, stride, intra: false, buggy: buggy)
    case 3:
      return vectors(&r, &plane, y * stride + x, stride, intra: true, buggy: false)
    default:
      return false
    }
  }
}
