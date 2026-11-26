// OWNER: NAT-09
//
// HuffYUV and its extended variant (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game
// video"): lossless intra frames. Each sample is predicted (left, left plus the line above, or the
// median of left, above and their gradient) and the residual is Huffman coded with per-plane code
// lengths from the codec data (or, with per-frame tables, from the head of every frame). The bit
// stream is read MSB first from little-endian 32-bit words.
//
// Classic streams (codec data byte 3 non-zero is the extended variant) code 4:2:2 or 4:2:0 Y'CbCr
// as interleaved Y U Y V, or bottom-up RGB(A) with optional green decorrelation; the extended
// variant codes planes one after another at 8 to 16 bits with any subsampling, gray, RGB and alpha.
// All arithmetic wraps at the sample depth, which keeps the result bit-exact.

import Foundation

final class HuffYuvCodec: FrameCodec {
  private enum Predictor { case left, plane, median }

  private let width: Int
  private let height: Int
  private let version: Int
  private var predictor = Predictor.left
  private var decorrelate = false
  /// Classic streams: 12 (4:2:0), 16 (4:2:2), 24 (RGB) or 32 (RGBA) bits per pixel.
  private var classicBits = 0
  private var bps = 8
  private var shiftX = 1
  private var shiftY = 0
  private var yuv = true
  private var chroma = true
  private var alpha = false
  private var interlaced: Bool
  private var perFrameTables = false
  private var codeCount: Int { min(1 << bps, 16384) }
  private var tables: [VideoVlc] = []
  private var planes: [[UInt16]] = []

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    interlaced = height > 288
    let extra = [UInt8](config.extra)
    let bpc = config.bitCount
    if !extra.isEmpty {
      version = (bpc & 7) != 0 && bpc != 12 ? 1 : (extra.count > 3 && extra[3] == 0 ? 2 : 3)
    } else {
      version = 0
    }
    guard version >= 2, extra.count >= 4 else {
      // Streams from the first releases use built-in tables this decoder doesn't carry.
      return nil
    }
    let method = Int(extra[0])
    decorrelate = method & 64 != 0
    switch method & 63 {
    case 0: predictor = .left
    case 1: predictor = .plane
    case 2: predictor = .median
    default: return nil
    }
    if version == 2 {
      classicBits = extra[1] != 0 ? Int(extra[1]) : bpc & ~7
      switch classicBits {
      case 12: shiftY = 1
      case 16: break
      case 24, 32:
        yuv = false
        alpha = classicBits == 32
      default: return nil
      }
    } else {
      bps = Int(extra[1] >> 4) + 1
      shiftX = Int(extra[1] & 3)
      shiftY = Int(extra[1] >> 2 & 3)
      yuv = extra[2] & 1 != 0
      chroma = extra[2] & 3 != 0
      alpha = extra[2] & 4 != 0
      guard bps >= 8, bps <= 16 else { return nil }
      if !chroma { shiftX = 0; shiftY = 0 }
      if !yuv { shiftX = 0; shiftY = 0 }
    }
    let interlace = Int(extra[2] & 0x30) >> 4
    if interlace == 1 { interlaced = true } else if interlace == 2 { interlaced = false }
    perFrameTables = extra[2] & 0x40 != 0
    var at = 4
    guard readTables(extra, &at) else { return nil }
    if version == 2, classicBits <= 16, width & 1 != 0 { return nil }
    if version == 2, classicBits == 16, predictor == .median, width % 4 != 0 { return nil }
  }

  func resetCodec() {}

  // MARK: Tables

  /// Code lengths, run-length coded (3 bits of repeat, 5 of length; a zero repeat takes the next
  /// byte), one table per plane; codes are assigned from the longest length down.
  private func readTables(_ b: [UInt8], _ at: inout Int) -> Bool {
    let count = version > 2 ? 1 + (alpha ? 1 : 0) + (chroma ? 2 : 0) : 3
    let n = codeCount
    var made: [VideoVlc] = []
    for _ in 0..<count {
      var lengths = [UInt8](repeating: 0, count: n)
      var i = 0
      while i < n {
        guard at < b.count else { return false }
        var runs = Int(b[at] >> 5)
        let value = b[at] & 31
        at += 1
        if runs == 0 {
          guard at < b.count else { return false }
          runs = Int(b[at])
          at += 1
        }
        guard i + runs <= n else { return false }
        for _ in 0..<runs { lengths[i] = value; i += 1 }
      }
      guard let codes = Self.codes(lengths) else { return false }
      made.append(VideoVlc(codes: codes, lengths: lengths, rootBits: 12))
    }
    tables = made
    return true
  }

  /// Canonical codes, longest first: each length's first code is half the next longer length's
  /// first code plus its count.
  static func codes(_ lengths: [UInt8]) -> [UInt32]? {
    var counts = [Int](repeating: 0, count: 33)
    for l in lengths { counts[Int(l)] += 1 }
    var first = [UInt32](repeating: 0, count: 33)
    for l in stride(from: 32, to: 0, by: -1) {
      let sum = UInt32(counts[l]) + first[l]
      if sum & 1 != 0 { return nil }
      first[l - 1] = sum >> 1
    }
    var codes = [UInt32](repeating: 0, count: lengths.count)
    for (i, l) in lengths.enumerated() where l > 0 {
      codes[i] = first[Int(l)]
      first[Int(l)] += 1
    }
    return codes
  }

  // MARK: Frames

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    guard packet.count >= (width * height + 7) / 8 else { return nil }
    // The words are little-endian: swap each to read the bits MSB first.
    var swapped = [UInt8](repeating: 0, count: packet.count + videoBitPadding)
    packet.withUnsafeBytes { src in
      let words = packet.count / 4
      for w in 0..<words {
        for k in 0..<4 { swapped[w * 4 + k] = src[w * 4 + 3 - k] }
      }
    }
    var start = 0
    if perFrameTables {
      guard readTables(swapped, &start) else { return nil }
    }
    let planeCount = version > 2 ? 1 + (chroma ? 2 : 0) + (alpha ? 1 : 0) : (yuv ? 3 : (alpha ? 4 : 3))
    if planes.count != planeCount {
      planes = (0..<planeCount).map { [UInt16](repeating: 0, count: planeWidth($0) * planeHeight($0)) }
    }
    let ok: Bool = swapped.withUnsafeBufferPointer { buffer in
      let base = buffer.baseAddress! + min(start, packet.count)
      var r = VideoBitReader(base, count: max(0, packet.count - start))
      if version > 2 { return decodePlanes(&r) }
      return yuv ? decodeClassicYuv(&r) : decodeRgb(&r)
    }
    guard ok else { return nil }
    return output()
  }

  private func planeWidth(_ p: Int) -> Int {
    if version > 2, chroma, p == 1 || p == 2 { return width >> shiftX }
    if version == 2, yuv, p > 0 { return width >> 1 }
    return width
  }

  private func planeHeight(_ p: Int) -> Int {
    if version > 2, chroma, p == 1 || p == 2 { return height >> shiftY }
    if version == 2, yuv, p > 0, classicBits == 12 { return (height + 1) >> 1 }
    return height
  }

  private func output() -> DecodedFrame {
    let layout: DecodedFrame.Layout
    if version > 2 {
      layout = !chroma ? .gray : (yuv ? .yuv(shiftX: shiftX, shiftY: shiftY) : .gbr)
    } else {
      layout = yuv ? .yuv(shiftX: 1, shiftY: classicBits == 12 ? 1 : 0) : .gbr
    }
    var f = DecodedFrame(layout: layout, width: width, height: height, depth: bps, hasAlpha: alpha)
    for p in 0..<planes.count {
      // Planes the decoder keeps at a floor size are padded to the frame's rounded-up size.
      let w = f.planeWidth(p), h = f.planeHeight(p), sw = planeWidth(p), sh = planeHeight(p)
      var plane = planes[p]
      if w != sw || h != sh {
        plane = [UInt16](repeating: 0, count: w * h)
        for y in 0..<min(h, sh) { for x in 0..<min(w, sw) { plane[y * w + x] = planes[p][y * sw + x] } }
      }
      if bps > 8 { f.planes16.append(plane) } else { f.planes8.append(plane.map { UInt8(truncatingIfNeeded: $0) }) }
    }
    if version == 2, !yuv {
      // Stored as B, G, R(, A) planes here; the frame's order is G, B, R(, A).
      if bps > 8 { f.planes16.swapAt(0, 1) } else { f.planes8.swapAt(0, 1) }
    }
    return f
  }

  // MARK: Extended planar streams

  private func symbol(_ r: inout VideoBitReader, _ table: VideoVlc) -> UInt16 {
    if bps > 14 {
      let v = r.vlc(table)
      return UInt16(truncatingIfNeeded: max(0, v) << 2 | r.read(2))
    }
    return UInt16(truncatingIfNeeded: max(0, r.vlc(table)))
  }

  private func decodePlanes(_ r: inout VideoBitReader) -> Bool {
    let mask = UInt16(truncatingIfNeeded: (1 << bps) - 1)
    var row = [UInt16](repeating: 0, count: width)
    for p in 0..<planes.count {
      let w = planeWidth(p), h = planeHeight(p)
      let table = tables[min(p, tables.count - 1)]
      let step = interlaced ? 2 : 1
      planes[p].withUnsafeMutableBufferPointer { plane in
        let out = plane.baseAddress!
        func read() { for x in 0..<w { row[x] = symbol(&r, table) } }
        var left: UInt16 = 0
        read()
        left = Self.addLeft(out, row, w, left, mask)
        switch predictor {
        case .left, .plane:
          for y in 1..<max(1, h) {
            read()
            let dst = out + y * w
            left = Self.addLeft(dst, row, w, left, mask)
            if predictor == .plane, y > (interlaced ? 1 : 0) {
              for x in 0..<w { dst[x] = (dst[x] &+ dst[x - step * w]) & mask }
            }
          }
        case .median:
          var y = 1
          guard y < h else { return }
          if interlaced {
            read()
            left = Self.addLeft(out + w, row, w, left, mask)
            y += 1
            guard y < h else { return }
          }
          var leftTop = out[0]
          while y < h {
            read()
            let dst = out + y * w
            Self.addMedian(dst, dst - step * w, row, w, &left, &leftTop, mask)
            y += 1
          }
        }
      }
    }
    return true
  }

  @inline(__always)
  private static func addLeft(_ dst: UnsafeMutablePointer<UInt16>, _ diff: [UInt16], _ count: Int, _ start: UInt16,
                              _ mask: UInt16) -> UInt16 {
    var acc = start
    for x in 0..<count {
      acc = (acc &+ diff[x]) & mask
      dst[x] = acc
    }
    return acc
  }

  @inline(__always)
  private static func median(_ a: Int, _ b: Int, _ c: Int) -> Int {
    max(min(a, b), min(max(a, b), c))
  }

  private static func addMedian(_ dst: UnsafeMutablePointer<UInt16>, _ above: UnsafeMutablePointer<UInt16>,
                                _ diff: [UInt16], _ count: Int, _ left: inout UInt16, _ leftTop: inout UInt16,
                                _ mask: UInt16, diffOffset: Int = 0) {
    var l = Int(left), lt = Int(leftTop)
    let m = Int(mask)
    for x in 0..<count {
      let t = Int(above[x])
      l = (median(l, t, (l + t - lt) & m) + Int(diff[diffOffset + x])) & m
      lt = t
      dst[x] = UInt16(l)
    }
    left = UInt16(l)
    leftTop = UInt16(lt)
  }

  // MARK: Classic Y'CbCr

  private func decodeClassicYuv(_ r: inout VideoBitReader) -> Bool {
    let mask: UInt16 = 255
    let w2 = width >> 1
    var ys = [UInt16](repeating: 0, count: width), us = [UInt16](repeating: 0, count: w2), vs = [UInt16](repeating: 0, count: w2)
    /// [count] luma samples with their chroma: Y U Y V per pair.
    func pairs(_ count: Int) {
      for i in 0..<(count / 2) {
        ys[2 * i] = symbol(&r, tables[0])
        us[i] = symbol(&r, tables[1])
        ys[2 * i + 1] = symbol(&r, tables[0])
        vs[i] = symbol(&r, tables[2])
      }
    }
    func gray(_ count: Int) {
      for i in 0..<count { ys[i] = symbol(&r, tables[0]) }
    }
    let ch = planeHeight(1)
    var y0 = planes[0], u0 = planes[1], v0 = planes[2]
    defer { planes = [y0, u0, v0] }
    return y0.withUnsafeMutableBufferPointer { yb in
      u0.withUnsafeMutableBufferPointer { ub in
        v0.withUnsafeMutableBufferPointer { vb in
          let Y = yb.baseAddress!, U = ub.baseAddress!, V = vb.baseAddress!
          let yStep = interlaced ? 2 * width : width, cStep = interlaced ? 2 * w2 : w2
          var leftV = UInt16(r.read(8)); V[0] = leftV
          var leftY = UInt16(r.read(8)); Y[1] = leftY
          var leftU = UInt16(r.read(8)); U[0] = leftU
          Y[0] = UInt16(r.read(8))
          func chromaRow(_ cy: Int) -> Bool { cy < ch }
          switch predictor {
          case .left, .plane:
            pairs(width - 2)
            leftY = Self.addLeft(Y + 2, ys, width - 2, leftY, mask)
            leftU = Self.addLeft(U + 1, us, w2 - 1, leftU, mask)
            leftV = Self.addLeft(V + 1, vs, w2 - 1, leftV, mask)
            var y = 1, cy = 1
            while y < height {
              if classicBits == 12 {
                gray(width)
                let dst = Y + y * width
                leftY = Self.addLeft(dst, ys, width, leftY, mask)
                if predictor == .plane, y > (interlaced ? 1 : 0) {
                  for x in 0..<width { dst[x] = (dst[x] &+ dst[x - yStep]) & mask }
                }
                y += 1
                if y >= height { break }
              }
              guard chromaRow(cy) else { return true }
              pairs(width)
              let yd = Y + y * width, ud = U + cy * w2, vd = V + cy * w2
              leftY = Self.addLeft(yd, ys, width, leftY, mask)
              leftU = Self.addLeft(ud, us, w2, leftU, mask)
              leftV = Self.addLeft(vd, vs, w2, leftV, mask)
              if predictor == .plane, cy > (interlaced ? 1 : 0) {
                for x in 0..<width { yd[x] = (yd[x] &+ yd[x - yStep]) & mask }
                for x in 0..<w2 {
                  ud[x] = (ud[x] &+ ud[x - cStep]) & mask
                  vd[x] = (vd[x] &+ vd[x - cStep]) & mask
                }
              }
              y += 1
              cy += 1
            }
          case .median:
            pairs(width - 2)
            leftY = Self.addLeft(Y + 2, ys, width - 2, leftY, mask)
            leftU = Self.addLeft(U + 1, us, w2 - 1, leftU, mask)
            leftV = Self.addLeft(V + 1, vs, w2 - 1, leftV, mask)
            var y = 1, cy = 1
            guard y < height else { return true }
            if interlaced {
              pairs(width)
              leftY = Self.addLeft(Y + width, ys, width, leftY, mask)
              guard chromaRow(1) else { return true }
              leftU = Self.addLeft(U + w2, us, w2, leftU, mask)
              leftV = Self.addLeft(V + w2, vs, w2, leftV, mask)
              y += 1
              cy += 1
              guard y < height else { return true }
            }
            // The next line's first four luma samples are left predicted, the rest median.
            pairs(4)
            leftY = Self.addLeft(Y + yStep, ys, 4, leftY, mask)
            guard cStep < ch * w2 + 1 else { return true }
            leftU = Self.addLeft(U + cStep, us, 2, leftU, mask)
            leftV = Self.addLeft(V + cStep, vs, 2, leftV, mask)
            var topY = Y[3], topU = U[1], topV = V[1]
            pairs(width - 4)
            Self.addMedian(Y + yStep + 4, Y + 4, ys, width - 4, &leftY, &topY, mask)
            Self.addMedian(U + cStep + 2, U + 2, us, w2 - 2, &leftU, &topU, mask)
            Self.addMedian(V + cStep + 2, V + 2, vs, w2 - 2, &leftV, &topV, mask)
            y += 1
            cy += 1
            while y < height {
              if classicBits == 12 {
                while 2 * cy > y {
                  gray(width)
                  let dst = Y + y * width
                  Self.addMedian(dst, dst - yStep, ys, width, &leftY, &topY, mask)
                  y += 1
                  if y >= height { return true }
                }
              }
              guard chromaRow(cy) else { return true }
              pairs(width)
              let yd = Y + y * width, ud = U + cy * w2, vd = V + cy * w2
              Self.addMedian(yd, yd - yStep, ys, width, &leftY, &topY, mask)
              Self.addMedian(ud, ud - cStep, us, w2, &leftU, &topU, mask)
              Self.addMedian(vd, vd - cStep, vs, w2, &leftV, &topV, mask)
              y += 1
              cy += 1
            }
          }
          return true
        }
      }
    }
  }

  // MARK: Classic RGB

  /// Bottom-up RGB(A): left prediction per channel (plane adds the line below in storage order).
  private func decodeRgb(_ r: inout VideoBitReader) -> Bool {
    guard predictor != .median else { return false }
    let mask: UInt16 = 255
    var b = UInt16(0), g = UInt16(0), red = UInt16(0), a = UInt16(255)
    if classicBits == 32 {
      a = UInt16(r.read(8)); red = UInt16(r.read(8)); g = UInt16(r.read(8)); b = UInt16(r.read(8))
    } else {
      red = UInt16(r.read(8)); g = UInt16(r.read(8)); b = UInt16(r.read(8))
      r.skip(8)
    }
    let last = (height - 1) * width
    planes[0][last] = b; planes[1][last] = g; planes[2][last] = red
    if alpha { planes[3][last] = a }
    let step = interlaced ? 2 : 1
    for line in 0..<height {
      let y = height - 1 - line
      let first = line == 0 ? 1 : 0
      for x in first..<width {
        var db: UInt16, dg: UInt16, dr: UInt16
        if decorrelate {
          dg = symbol(&r, tables[1])
          db = (symbol(&r, tables[0]) &+ dg) & mask
          dr = (symbol(&r, tables[2]) &+ dg) & mask
        } else {
          db = symbol(&r, tables[0])
          dg = symbol(&r, tables[1])
          dr = symbol(&r, tables[2])
        }
        let da = alpha ? symbol(&r, tables[2]) : 0
        b = (b &+ db) & mask; g = (g &+ dg) & mask; red = (red &+ dr) & mask; a = (a &+ da) & mask
        let i = y * width + x
        planes[0][i] = b; planes[1][i] = g; planes[2][i] = red
        if alpha { planes[3][i] = a }
      }
      if predictor == .plane {
        if classicBits != 32 { a = 0 }
        if line >= step {
          let i = y * width, below = (y + step) * width
          for p in 0..<planes.count {
            for x in 0..<width { planes[p][i + x] = (planes[p][i + x] &+ planes[p][below + x]) & mask }
          }
        }
      }
    }
    return true
  }
}
