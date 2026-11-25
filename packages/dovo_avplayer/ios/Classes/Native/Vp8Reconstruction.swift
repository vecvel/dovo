// OWNER: NAT-06
//
// VP8 macroblock reconstruction (RFC 6386 sections 12-14 and 18): coefficient tokens from the
// macroblock row's partition, dequantization, the inverse WHT and DCT, intra prediction (16x16,
// 8x8 chroma and the ten 4x4 subblock modes) and inter prediction with the six-tap or bilinear
// filters, with motion vectors that leave the picture handled as infinite edge extension.

import Foundation

/// Read-only view of everything reconstruction of one frame needs, so the wavefront workers
/// touch no decoder properties.
struct Vp8FrameView {
  let mbCols: Int
  let mbRows: Int
  let mbStride: Int
  let info: UnsafeMutablePointer<Vp8MacroblockInfo>
  let bModes: UnsafeMutablePointer<Int8>
  let subMvs: UnsafeMutablePointer<Vp8Mv>
  let aboveTokens: UnsafeMutablePointer<UInt8>
  let rowLeftTokens: UnsafeMutablePointer<UInt8>
  let rowCoefficients: UnsafeMutablePointer<Int16>
  let partitions: UnsafeMutablePointer<VpxBoolDecoder>
  let partitionCount: Int
  let coefProbs: UnsafePointer<UInt8>
  let dequant: UnsafePointer<Vp8Dequant>
  let picture: VpxPicture<UInt8>
  let references: [VpxPicture<UInt8>?]
  let filters: UnsafePointer<Int16>
  let fullPixel: Bool
}

private let coefBandsTable = Vp8Tables.coefBands.permanentCopy()
private let zigzagTable = Vp8Tables.zigzag.permanentCopy()
private let sixtapTable = Vp8Tables.sixtapFilters.permanentCopy()
private let bilinearTable = Vp8Tables.bilinearFilters.permanentCopy()

extension Vp8Decoder {
  func reconstructFrame(_ picture: VpxPicture<UInt8>) {
    guard let info = mbInfo, let modes = bModes, let mvs = subMvs, let above = aboveTokens,
          let left = rowLeftTokens, let coefficients = rowCoefficients else { return }
    above.update(repeating: 0, count: mbCols * 9)
    dequant.withUnsafeBufferPointer { dq in
      let view = Vp8FrameView(
        mbCols: mbCols, mbRows: mbRows, mbStride: mbStride, info: info, bModes: modes, subMvs: mvs,
        aboveTokens: above, rowLeftTokens: left, rowCoefficients: coefficients, partitions: partitions,
        partitionCount: partitionCount, coefProbs: coefProbs, dequant: dq.baseAddress!, picture: picture,
        references: references, filters: version == 0 ? sixtapTable : bilinearTable, fullPixel: version == 3)
      let partitionsCount = partitionCount
      Vp8Reconstructor.run(view, exclusiveRows: partitionsCount)
    }
  }
}

enum Vp8Reconstructor {
  /// Reconstructs every macroblock as a wavefront; rows sharing a token partition never overlap.
  static func run(_ view: Vp8FrameView, exclusiveRows: Int) {
    let rows = view.mbRows, cols = view.mbCols
    // Lag 1: intra prediction reads the above-right macroblock; the last column of a row also
    // reads the above row's right-edge extension, written when that row completes.
    VpxParallel.wavefront(rows: rows, cols: cols, lag: 1, exclusiveRows: exclusiveRows) { row, col in
      if col == 0 { (view.rowLeftTokens + row * 9).update(repeating: 0, count: 9) }
      macroblock(view, row: row, col: col)
      if col == cols - 1, row < rows - 1 {
        // Above-right pixels for the next row's last macroblock: the last pixel, repeated.
        let y = view.picture.y.row(row * 16 + 15)
        let x = cols * 16
        let last = y[x - 1]
        y[x] = last; y[x + 1] = last; y[x + 2] = last; y[x + 3] = last
      }
    }
  }

  private static func macroblock(_ view: Vp8FrameView, row: Int, col: Int) {
    let index = (row + 1) * view.mbStride + col + 1
    let mb = view.info + index
    let coeffs = view.rowCoefficients + row * 400
    let hasY2 = mb.pointee.yMode != Vp8Mode.bPred && mb.pointee.yMode != Vp8Mode.splitMv
    let left = view.rowLeftTokens + row * 9
    let above = view.aboveTokens + col * 9
    var nonzeroMask: UInt32 = 0  // block i has coefficients
    var acMask: UInt32 = 0  // block i has coefficients beyond the first
    if mb.pointee.skip {
      for i in 0..<8 { left[i] = 0; above[i] = 0 }
      if hasY2 { left[8] = 0; above[8] = 0 }
    } else {
      let dq = view.dequant[Int(mb.pointee.segmentId)]
      let bool = view.partitions + (row % view.partitionCount)
      Vp8Tokens.decode(&bool.pointee, left: left, above: above, coeffs: coeffs, hasY2: hasY2,
                       probs: view.coefProbs, dequant: dq, nonzeroMask: &nonzeroMask, acMask: &acMask)
      mb.pointee.hasCoefficients = nonzeroMask != 0
    }

    let picture = view.picture
    let yPlane = picture.y, uPlane = picture.u, vPlane = picture.v
    let yDst = yPlane.pointer(col * 16, row * 16)
    let uDst = uPlane.pointer(col * 8, row * 8)
    let vDst = vPlane.pointer(col * 8, row * 8)

    if hasY2 && nonzeroMask & (1 << 24) != 0 {
      // Second-order transform: the Y2 block's inverse WHT gives each luma block's DC.
      Vp8Transform.inverseWalsh(coeffs + 384, into: coeffs)
      nonzeroMask |= 0xFFFF
    } else if hasY2 {
      for b in 0..<16 { coeffs[b * 16] = 0 }
    }

    if mb.pointee.refFrame == 0 {
      if mb.pointee.yMode == Vp8Mode.bPred {
        let modes = view.bModes + index * 16
        // The four pixels above-right of the macroblock serve subblocks 3, 7, 11 and 15.
        let aboveRight = yDst - yPlane.stride + 16
        for b in 0..<16 {
          let bx = (b & 3) * 4, by = (b >> 2) * 4
          let dst = yDst + by * yPlane.stride + bx
          Vp8Intra.subblock(dst, yPlane.stride, mode: modes[b], aboveRight: (b & 3) == 3 ? aboveRight : dst - yPlane.stride + 4)
          addBlock(dst, yPlane.stride, coeffs + b * 16, nonzeroMask, acMask, b)
        }
      } else {
        Vp8Intra.block(yDst, yPlane.stride, size: 16, mode: mb.pointee.yMode, haveAbove: row > 0, haveLeft: col > 0)
        for b in 0..<16 {
          addBlock(yDst + (b >> 2) * 4 * yPlane.stride + (b & 3) * 4, yPlane.stride, coeffs + b * 16, nonzeroMask, acMask, b)
        }
      }
      Vp8Intra.block(uDst, uPlane.stride, size: 8, mode: mb.pointee.uvMode, haveAbove: row > 0, haveLeft: col > 0)
      Vp8Intra.block(vDst, vPlane.stride, size: 8, mode: mb.pointee.uvMode, haveAbove: row > 0, haveLeft: col > 0)
    } else {
      predictInter(view, mb: mb, index: index, row: row, col: col, yDst: yDst, uDst: uDst, vDst: vDst)
      for b in 0..<16 {
        addBlock(yDst + (b >> 2) * 4 * yPlane.stride + (b & 3) * 4, yPlane.stride, coeffs + b * 16, nonzeroMask, acMask, b)
      }
    }
    for b in 16..<24 {
      let k = b & 3
      let plane = b < 20 ? uDst : vDst
      let stride = uPlane.stride
      addBlock(plane + (k >> 1) * 4 * stride + (k & 1) * 4, stride, coeffs + b * 16, nonzeroMask, acMask, b)
    }
    // Leave the coefficient scratch zeroed for the next macroblock of this row.
    if nonzeroMask != 0 { coeffs.update(repeating: 0, count: 400) }
  }

  @inline(__always)
  private static func addBlock(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, _ coeffs: UnsafeMutablePointer<Int16>,
                               _ nonzeroMask: UInt32, _ acMask: UInt32, _ b: Int) {
    guard nonzeroMask & (1 << UInt32(b)) != 0 else { return }
    if acMask & (1 << UInt32(b)) != 0 {
      Vp8Transform.inverseDctAdd(coeffs, dst, stride)
    } else {
      Vp8Transform.dcOnlyAdd(Int(coeffs[0]), dst, stride)
    }
  }

  // MARK: Inter prediction (18)

  private static func predictInter(_ view: Vp8FrameView, mb: UnsafeMutablePointer<Vp8MacroblockInfo>, index: Int,
                                   row: Int, col: Int, yDst: UnsafeMutablePointer<UInt8>,
                                   uDst: UnsafeMutablePointer<UInt8>, vDst: UnsafeMutablePointer<UInt8>) {
    guard let ref = view.references[Int(mb.pointee.refFrame)] ?? view.references[1] else {
      // A missing reference (stream started mid-way): predict grey.
      for y in 0..<16 { (yDst + y * view.picture.y.stride).update(repeating: 128, count: 16) }
      for y in 0..<8 {
        (uDst + y * view.picture.u.stride).update(repeating: 128, count: 8)
        (vDst + y * view.picture.v.stride).update(repeating: 128, count: 8)
      }
      return
    }
    let filters = view.filters
    let x0 = col * 16, y0 = row * 16
    if mb.pointee.yMode != Vp8Mode.splitMv {
      let mv = mb.pointee.mv
      Vp8Inter.predict(yDst, view.picture.y.stride, ref.y, x: x0, y: y0, w: 16, h: 16, mv: mv, filters: filters)
      // Chroma: the luma vector halved, rounded away from zero (full-pel in version 3).
      var cx = Int(mv.x), cy = Int(mv.y)
      cx = (cx + (cx < 0 ? -1 : 1)) / 2
      cy = (cy + (cy < 0 ? -1 : 1)) / 2
      if view.fullPixel { cx &= ~7; cy &= ~7 }
      let cmv = Vp8Mv(x: Int16(truncatingIfNeeded: cx), y: Int16(truncatingIfNeeded: cy))
      Vp8Inter.predict(uDst, view.picture.u.stride, ref.u, x: x0 >> 1, y: y0 >> 1, w: 8, h: 8, mv: cmv, filters: filters)
      Vp8Inter.predict(vDst, view.picture.v.stride, ref.v, x: x0 >> 1, y: y0 >> 1, w: 8, h: 8, mv: cmv, filters: filters)
    } else {
      let mvs = view.subMvs + index * 16
      for b in 0..<16 {
        let bx = (b & 3) * 4, by = (b >> 2) * 4
        Vp8Inter.predict(yDst + by * view.picture.y.stride + bx, view.picture.y.stride, ref.y,
                         x: x0 + bx, y: y0 + by, w: 4, h: 4, mv: mvs[b], filters: filters)
      }
      // Each 4x4 chroma block uses the average of the four luma vectors it covers.
      for b in 0..<4 {
        let k = (b >> 1) * 8 + (b & 1) * 2
        var sx = Int(mvs[k].x) + Int(mvs[k + 1].x) + Int(mvs[k + 4].x) + Int(mvs[k + 5].x)
        var sy = Int(mvs[k].y) + Int(mvs[k + 1].y) + Int(mvs[k + 4].y) + Int(mvs[k + 5].y)
        sx = (sx + (sx < 0 ? -4 : 4)) / 8
        sy = (sy + (sy < 0 ? -4 : 4)) / 8
        if view.fullPixel { sx &= ~7; sy &= ~7 }
        let cmv = Vp8Mv(x: Int16(truncatingIfNeeded: sx), y: Int16(truncatingIfNeeded: sy))
        let bx = (b & 1) * 4, by = (b >> 1) * 4
        Vp8Inter.predict(uDst + by * view.picture.u.stride + bx, view.picture.u.stride, ref.u,
                         x: (x0 >> 1) + bx, y: (y0 >> 1) + by, w: 4, h: 4, mv: cmv, filters: filters)
        Vp8Inter.predict(vDst + by * view.picture.v.stride + bx, view.picture.v.stride, ref.v,
                         x: (x0 >> 1) + bx, y: (y0 >> 1) + by, w: 4, h: 4, mv: cmv, filters: filters)
      }
    }
  }
}

// MARK: - Tokens (13)

enum Vp8Tokens {
  /// Decodes one macroblock's coefficients (dequantized, raster order, 16 per block: Y 0-15,
  /// U 16-19, V 20-23, Y2 24) and updates the token contexts.
  @inline(__always)
  static func decode(_ bool: inout VpxBoolDecoder, left: UnsafeMutablePointer<UInt8>, above: UnsafeMutablePointer<UInt8>,
                     coeffs: UnsafeMutablePointer<Int16>, hasY2: Bool, probs: UnsafePointer<UInt8>,
                     dequant: Vp8Dequant, nonzeroMask: inout UInt32, acMask: inout UInt32) {
    if hasY2 {
      let n = block(&bool, ctx: Int(left[8] + above[8]), coeffs: coeffs + 384,
                    probs: probs + 1 * 264, first: 0, dc: dequant.y2.0, ac: dequant.y2.1)
      let t: UInt8 = n > 0 ? 1 : 0
      left[8] = t; above[8] = t
      if n > 0 { nonzeroMask |= 1 << 24 }
    }
    let yProbs = probs + (hasY2 ? 0 : 3) * 264
    let first = hasY2 ? 1 : 0
    for b in 0..<16 {
      let l = b >> 2, a = b & 3
      let n = block(&bool, ctx: Int(left[l] + above[a]), coeffs: coeffs + b * 16, probs: yProbs,
                    first: first, dc: dequant.y1.0, ac: dequant.y1.1)
      let t: UInt8 = n > first ? 1 : 0
      left[l] = t; above[a] = t
      if n > first { nonzeroMask |= 1 << UInt32(b) }
      if n > 1 { acMask |= 1 << UInt32(b) }
    }
    let uvProbs = probs + 2 * 264
    for b in 16..<24 {
      let k = b & 3
      let base = b < 20 ? 4 : 6
      let l = base + (k >> 1), a = base + (k & 1)
      let n = block(&bool, ctx: Int(left[l] + above[a]), coeffs: coeffs + b * 16, probs: uvProbs,
                    first: 0, dc: dequant.uv.0, ac: dequant.uv.1)
      let t: UInt8 = n > 0 ? 1 : 0
      left[l] = t; above[a] = t
      if n > 0 { nonzeroMask |= 1 << UInt32(b) }
      if n > 1 { acMask |= 1 << UInt32(b) }
    }
  }

  /// One block's tokens; returns the index after the last decoded token (`first` when empty).
  @inline(__always)
  private static func block(_ bool: inout VpxBoolDecoder, ctx startCtx: Int, coeffs: UnsafeMutablePointer<Int16>,
                            probs: UnsafePointer<UInt8>, first: Int, dc: Int32, ac: Int32) -> Int {
    var c = first
    var ctx = startCtx
    var checkEob = true
    while c < 16 {
      let p = probs + (Int(coefBandsTable[c]) * 3 + ctx) * 11
      if checkEob && !bool.read(p[0]) { break }
      if !bool.read(p[1]) {
        ctx = 0
        checkEob = false
        c += 1
        continue
      }
      var v: Int
      if !bool.read(p[2]) {
        v = 1
        ctx = 1
      } else {
        ctx = 2
        if !bool.read(p[3]) {
          if !bool.read(p[4]) { v = 2 } else { v = bool.read(p[5]) ? 4 : 3 }
        } else if !bool.read(p[6]) {
          if !bool.read(p[7]) {
            v = 5 + (bool.read(159) ? 1 : 0)
          } else {
            v = 7 + (bool.read(165) ? 2 : 0) + (bool.read(145) ? 1 : 0)
          }
        } else if !bool.read(p[8]) {
          if !bool.read(p[9]) {
            v = 11 + extra(&bool, cat3, 3)
          } else {
            v = 19 + extra(&bool, cat4, 4)
          }
        } else if !bool.read(p[10]) {
          v = 35 + extra(&bool, cat5, 5)
        } else {
          v = 67 + extra(&bool, cat6, 11)
        }
      }
      if bool.read(128) { v = -v }
      coeffs[Int(zigzagTable[c])] = Int16(truncatingIfNeeded: v * Int(c == 0 ? dc : ac))
      checkEob = true
      c += 1
    }
    return c
  }

  private static let cat3 = Vp8Tables.cat3Probs.permanentCopy()
  private static let cat4 = Vp8Tables.cat4Probs.permanentCopy()
  private static let cat5 = Vp8Tables.cat5Probs.permanentCopy()
  private static let cat6 = Vp8Tables.cat6Probs.permanentCopy()

  @inline(__always)
  private static func extra(_ bool: inout VpxBoolDecoder, _ probs: UnsafePointer<UInt8>, _ count: Int) -> Int {
    var v = 0
    for i in 0..<count { v = (v << 1) | (bool.read(probs[i]) ? 1 : 0) }
    return v
  }
}

// MARK: - Transforms (14.3, 14.4)

enum Vp8Transform {
  /// Inverse WHT of the Y2 block into the DC of the 16 luma blocks (`out[16 * i]`).
  static func inverseWalsh(_ input: UnsafeMutablePointer<Int16>, into out: UnsafeMutablePointer<Int16>) {
    var tmp = SIMD16<Int32>()
    for i in 0..<4 {
      let a1 = Int32(input[i]) + Int32(input[12 + i])
      let b1 = Int32(input[4 + i]) + Int32(input[8 + i])
      let c1 = Int32(input[4 + i]) - Int32(input[8 + i])
      let d1 = Int32(input[i]) - Int32(input[12 + i])
      tmp[i] = a1 + b1
      tmp[4 + i] = c1 + d1
      tmp[8 + i] = a1 - b1
      tmp[12 + i] = d1 - c1
    }
    for i in 0..<4 {
      let a1 = tmp[4 * i] + tmp[4 * i + 3]
      let b1 = tmp[4 * i + 1] + tmp[4 * i + 2]
      let c1 = tmp[4 * i + 1] - tmp[4 * i + 2]
      let d1 = tmp[4 * i] - tmp[4 * i + 3]
      out[(4 * i) * 16] = Int16(truncatingIfNeeded: (a1 + b1 + 3) >> 3)
      out[(4 * i + 1) * 16] = Int16(truncatingIfNeeded: (c1 + d1 + 3) >> 3)
      out[(4 * i + 2) * 16] = Int16(truncatingIfNeeded: (a1 - b1 + 3) >> 3)
      out[(4 * i + 3) * 16] = Int16(truncatingIfNeeded: (d1 - c1 + 3) >> 3)
    }
    input.update(repeating: 0, count: 16)
  }

  @inline(__always)
  static func dcOnlyAdd(_ dc: Int, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    let delta = (dc + 4) >> 3
    for y in 0..<4 {
      let row = dst + y * stride
      for x in 0..<4 { row[x] = clamp255(Int(row[x]) + delta) }
    }
  }

  /// Inverse DCT of one block, added to the prediction in place.
  @inline(__always)
  static func inverseDctAdd(_ input: UnsafeMutablePointer<Int16>, _ dst: UnsafeMutablePointer<UInt8>, _ stride: Int) {
    let c1k: Int32 = 20091, s1k: Int32 = 35468
    // Columns, kept as 16-bit like the reference.
    var t = SIMD16<Int32>()
    for i in 0..<4 {
      let i0 = Int32(input[i]), i4 = Int32(input[4 + i]), i8 = Int32(input[8 + i]), i12 = Int32(input[12 + i])
      let a1 = i0 + i8
      let b1 = i0 - i8
      var temp1 = (i4 * s1k) >> 16
      var temp2 = i12 + ((i12 * c1k) >> 16)
      let c1 = temp1 - temp2
      temp1 = i4 + ((i4 * c1k) >> 16)
      temp2 = (i12 * s1k) >> 16
      let d1 = temp1 + temp2
      t[i] = Int32(Int16(truncatingIfNeeded: a1 + d1))
      t[12 + i] = Int32(Int16(truncatingIfNeeded: a1 - d1))
      t[4 + i] = Int32(Int16(truncatingIfNeeded: b1 + c1))
      t[8 + i] = Int32(Int16(truncatingIfNeeded: b1 - c1))
    }
    for i in 0..<4 {
      let c0 = t[4 * i], c1v = t[4 * i + 1], c2 = t[4 * i + 2], c3 = t[4 * i + 3]
      let a1 = c0 + c2
      let b1 = c0 - c2
      var temp1 = (c1v * s1k) >> 16
      var temp2 = c3 + ((c3 * c1k) >> 16)
      let cc = temp1 - temp2
      temp1 = c1v + ((c1v * c1k) >> 16)
      temp2 = (c3 * s1k) >> 16
      let dd = temp1 + temp2
      let row = dst + i * stride
      row[0] = clamp255(Int(row[0]) + Int((a1 + dd + 4) >> 3))
      row[3] = clamp255(Int(row[3]) + Int((a1 - dd + 4) >> 3))
      row[1] = clamp255(Int(row[1]) + Int((b1 + cc + 4) >> 3))
      row[2] = clamp255(Int(row[2]) + Int((b1 - cc + 4) >> 3))
    }
  }

  @inline(__always)
  static func clamp255(_ v: Int) -> UInt8 { UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v)) }
}

// MARK: - Intra prediction (12)

enum Vp8Intra {
  /// 16x16 luma or 8x8 chroma prediction. Out-of-picture neighbours are the 127/129 borders;
  /// DC uses only the edges inside the picture.
  static func block(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, size: Int, mode: Int8,
                    haveAbove: Bool, haveLeft: Bool) {
    let above = dst - stride
    switch mode {
    case Vp8Mode.v:
      for y in 0..<size { (dst + y * stride).update(from: above, count: size) }
    case Vp8Mode.h:
      for y in 0..<size { (dst + y * stride).update(repeating: dst[y * stride - 1], count: size) }
    case Vp8Mode.tm:
      let corner = Int(above[-1])
      for y in 0..<size {
        let row = dst + y * stride
        let l = Int(row[-1]) - corner
        for x in 0..<size { row[x] = Vp8Transform.clamp255(Int(above[x]) + l) }
      }
    default:
      let shift = size == 16 ? 3 : 2
      var sum = 0, count = 0
      if haveAbove { for x in 0..<size { sum += Int(above[x]) }; count += 1 }
      if haveLeft { for y in 0..<size { sum += Int(dst[y * stride - 1]) }; count += 1 }
      let dc: UInt8
      if count == 0 {
        dc = 128
      } else {
        let s = shift + count  // log2(size * count)
        dc = UInt8(truncatingIfNeeded: (sum + (1 << (s - 1))) >> s)
      }
      for y in 0..<size { (dst + y * stride).update(repeating: dc, count: size) }
    }
  }

  /// One 4x4 luma subblock. `aboveRight` points at the four pixels after the above row.
  static func subblock(_ dst: UnsafeMutablePointer<UInt8>, _ stride: Int, mode: Int8, aboveRight: UnsafeMutablePointer<UInt8>) {
    let a = dst - stride
    let e = Int(a[-1])
    let A = (Int(a[0]), Int(a[1]), Int(a[2]), Int(a[3]))
    let R = (Int(aboveRight[0]), Int(aboveRight[1]), Int(aboveRight[2]), Int(aboveRight[3]))
    let L = (Int(dst[-1]), Int(dst[stride - 1]), Int(dst[2 * stride - 1]), Int(dst[3 * stride - 1]))
    @inline(__always) func put(_ x: Int, _ y: Int, _ v: Int) { dst[y * stride + x] = UInt8(truncatingIfNeeded: v) }
    @inline(__always) func avg3(_ x: Int, _ y: Int, _ z: Int) -> Int { (x + 2 * y + z + 2) >> 2 }
    @inline(__always) func avg2(_ x: Int, _ y: Int) -> Int { (x + y + 1) >> 1 }
    switch mode {
    case Vp8BMode.dc:
      let v = (A.0 + A.1 + A.2 + A.3 + L.0 + L.1 + L.2 + L.3 + 4) >> 3
      for y in 0..<4 { (dst + y * stride).update(repeating: UInt8(truncatingIfNeeded: v), count: 4) }
    case Vp8BMode.tm:
      for y in 0..<4 {
        let row = dst + y * stride
        let l = Int(row[-1]) - e
        for x in 0..<4 { row[x] = Vp8Transform.clamp255(Int(a[x]) + l) }
      }
    case Vp8BMode.ve:
      let v0 = avg3(e, A.0, A.1), v1 = avg3(A.0, A.1, A.2), v2 = avg3(A.1, A.2, A.3), v3 = avg3(A.2, A.3, R.0)
      for y in 0..<4 { put(0, y, v0); put(1, y, v1); put(2, y, v2); put(3, y, v3) }
    case Vp8BMode.he:
      let r0 = avg3(e, L.0, L.1), r1 = avg3(L.0, L.1, L.2), r2 = avg3(L.1, L.2, L.3), r3 = avg3(L.2, L.3, L.3)
      for x in 0..<4 { put(x, 0, r0); put(x, 1, r1); put(x, 2, r2); put(x, 3, r3) }
    case Vp8BMode.ld:
      let d0 = avg3(A.0, A.1, A.2), d1 = avg3(A.1, A.2, A.3), d2 = avg3(A.2, A.3, R.0), d3 = avg3(A.3, R.0, R.1)
      let d4 = avg3(R.0, R.1, R.2), d5 = avg3(R.1, R.2, R.3), d6 = avg3(R.2, R.3, R.3)
      put(0, 0, d0); put(1, 0, d1); put(2, 0, d2); put(3, 0, d3)
      put(0, 1, d1); put(1, 1, d2); put(2, 1, d3); put(3, 1, d4)
      put(0, 2, d2); put(1, 2, d3); put(2, 2, d4); put(3, 2, d5)
      put(0, 3, d3); put(1, 3, d4); put(2, 3, d5); put(3, 3, d6)
    case Vp8BMode.rd:
      // Diagonals of the edge L3 L2 L1 L0 e A0 A1 A2 A3, bottom-left to top-right.
      let d0 = avg3(L.3, L.2, L.1), d1 = avg3(L.2, L.1, L.0), d2 = avg3(L.1, L.0, e), d3 = avg3(L.0, e, A.0)
      let d4 = avg3(e, A.0, A.1), d5 = avg3(A.0, A.1, A.2), d6 = avg3(A.1, A.2, A.3)
      put(0, 0, d3); put(1, 0, d4); put(2, 0, d5); put(3, 0, d6)
      put(0, 1, d2); put(1, 1, d3); put(2, 1, d4); put(3, 1, d5)
      put(0, 2, d1); put(1, 2, d2); put(2, 2, d3); put(3, 2, d4)
      put(0, 3, d0); put(1, 3, d1); put(2, 3, d2); put(3, 3, d3)
    case Vp8BMode.vr:
      put(0, 0, avg2(e, A.0)); put(1, 0, avg2(A.0, A.1)); put(2, 0, avg2(A.1, A.2)); put(3, 0, avg2(A.2, A.3))
      put(0, 1, avg3(L.0, e, A.0)); put(1, 1, avg3(e, A.0, A.1)); put(2, 1, avg3(A.0, A.1, A.2)); put(3, 1, avg3(A.1, A.2, A.3))
      put(0, 2, avg3(L.1, L.0, e)); put(1, 2, avg2(e, A.0)); put(2, 2, avg2(A.0, A.1)); put(3, 2, avg2(A.1, A.2))
      put(0, 3, avg3(L.2, L.1, L.0)); put(1, 3, avg3(L.0, e, A.0)); put(2, 3, avg3(e, A.0, A.1)); put(3, 3, avg3(A.0, A.1, A.2))
    case Vp8BMode.vl:
      put(0, 0, avg2(A.0, A.1)); put(1, 0, avg2(A.1, A.2)); put(2, 0, avg2(A.2, A.3)); put(3, 0, avg2(A.3, R.0))
      put(0, 1, avg3(A.0, A.1, A.2)); put(1, 1, avg3(A.1, A.2, A.3)); put(2, 1, avg3(A.2, A.3, R.0)); put(3, 1, avg3(A.3, R.0, R.1))
      put(0, 2, avg2(A.1, A.2)); put(1, 2, avg2(A.2, A.3)); put(2, 2, avg2(A.3, R.0)); put(3, 2, avg3(R.0, R.1, R.2))
      put(0, 3, avg3(A.1, A.2, A.3)); put(1, 3, avg3(A.2, A.3, R.0)); put(2, 3, avg3(A.3, R.0, R.1)); put(3, 3, avg3(R.1, R.2, R.3))
    case Vp8BMode.hd:
      put(0, 0, avg2(L.0, e)); put(1, 0, avg3(L.0, e, A.0)); put(2, 0, avg3(e, A.0, A.1)); put(3, 0, avg3(A.0, A.1, A.2))
      put(0, 1, avg2(L.1, L.0)); put(1, 1, avg3(L.1, L.0, e)); put(2, 1, avg2(L.0, e)); put(3, 1, avg3(L.0, e, A.0))
      put(0, 2, avg2(L.2, L.1)); put(1, 2, avg3(L.2, L.1, L.0)); put(2, 2, avg2(L.1, L.0)); put(3, 2, avg3(L.1, L.0, e))
      put(0, 3, avg2(L.3, L.2)); put(1, 3, avg3(L.3, L.2, L.1)); put(2, 3, avg2(L.2, L.1)); put(3, 3, avg3(L.2, L.1, L.0))
    default:  // HU
      put(0, 0, avg2(L.0, L.1)); put(1, 0, avg3(L.0, L.1, L.2)); put(2, 0, avg2(L.1, L.2)); put(3, 0, avg3(L.1, L.2, L.3))
      put(0, 1, avg2(L.1, L.2)); put(1, 1, avg3(L.1, L.2, L.3)); put(2, 1, avg2(L.2, L.3)); put(3, 1, avg3(L.2, L.3, L.3))
      put(0, 2, avg2(L.2, L.3)); put(1, 2, avg3(L.2, L.3, L.3)); put(2, 2, L.3); put(3, 2, L.3)
      put(0, 3, L.3); put(1, 3, L.3); put(2, 3, L.3); put(3, 3, L.3)
    }
  }
}

// MARK: - Inter prediction (18.3)

enum Vp8Inter {
  /// Predicts a w x h block at (x, y) of the current picture from `ref` displaced by `mv`.
  @inline(__always)
  static func predict(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ ref: VpxPlane<UInt8>,
                      x: Int, y: Int, w: Int, h: Int, mv: Vp8Mv, filters: UnsafePointer<Int16>) {
    let mx = Int(mv.x) & 7, my = Int(mv.y) & 7
    let rx = x + (Int(mv.x) >> 3), ry = y + (Int(mv.y) >> 3)
    // Six-tap filtering reads two pixels before and three after the block.
    let inside = rx - 2 >= -ref.border && ry - 2 >= -ref.border
      && rx + w + 3 <= ref.width + ref.border && ry + h + 3 <= ref.height + ref.border
    if inside {
      filter(dst, dstStride, ref.pointer(rx, ry), ref.stride, w: w, h: h, mx: mx, my: my, filters: filters)
      return
    }
    // Far outside: build the clamped (edge-extended) source block first.
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 21 * 21) { buffer in
      let t = buffer.baseAddress!
      for j in 0..<(h + 5) {
        let sy = min(max(ry - 2 + j, 0), ref.height - 1)
        let src = ref.row(sy)
        for i in 0..<(w + 5) {
          t[j * 21 + i] = src[min(max(rx - 2 + i, 0), ref.width - 1)]
        }
      }
      filter(dst, dstStride, t + 2 * 21 + 2, 21, w: w, h: h, mx: mx, my: my, filters: filters)
    }
  }

  @inline(__always)
  private static func filter(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ src: UnsafeMutablePointer<UInt8>,
                             _ srcStride: Int, w: Int, h: Int, mx: Int, my: Int, filters: UnsafePointer<Int16>) {
    if mx == 0 && my == 0 {
      for j in 0..<h { (dst + j * dstStride).update(from: src + j * srcStride, count: w) }
      return
    }
    if my == 0 {
      horizontal(dst, dstStride, src, srcStride, w: w, h: h, taps: filters + mx * 6)
      return
    }
    if mx == 0 {
      vertical(dst, dstStride, src, srcStride, w: w, h: h, taps: filters + my * 6)
      return
    }
    // Two passes: horizontal over h + 5 rows into a temporary, then vertical.
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16 * 21) { buffer in
      let t = buffer.baseAddress!
      horizontal(t, 16, src - 2 * srcStride, srcStride, w: w, h: h + 5, taps: filters + mx * 6)
      vertical(dst, dstStride, t + 2 * 16, 16, w: w, h: h, taps: filters + my * 6)
    }
  }

  @inline(__always)
  private static func horizontal(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ src: UnsafeMutablePointer<UInt8>,
                                 _ srcStride: Int, w: Int, h: Int, taps: UnsafePointer<Int16>) {
    let t0 = Int32(taps[0]), t1 = Int32(taps[1]), t2 = Int32(taps[2])
    let t3 = Int32(taps[3]), t4 = Int32(taps[4]), t5 = Int32(taps[5])
    for j in 0..<h {
      let s = src + j * srcStride
      let d = dst + j * dstStride
      for i in 0..<w {
        var v = Int32(s[i - 2]) * t0 + Int32(s[i - 1]) * t1 + Int32(s[i]) * t2
        v += Int32(s[i + 1]) * t3 + Int32(s[i + 2]) * t4 + Int32(s[i + 3]) * t5
        v = (v + 64) >> 7
        d[i] = UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v))
      }
    }
  }

  @inline(__always)
  private static func vertical(_ dst: UnsafeMutablePointer<UInt8>, _ dstStride: Int, _ src: UnsafeMutablePointer<UInt8>,
                               _ srcStride: Int, w: Int, h: Int, taps: UnsafePointer<Int16>) {
    let t0 = Int32(taps[0]), t1 = Int32(taps[1]), t2 = Int32(taps[2])
    let t3 = Int32(taps[3]), t4 = Int32(taps[4]), t5 = Int32(taps[5])
    for j in 0..<h {
      let s = src + j * srcStride
      let d = dst + j * dstStride
      for i in 0..<w {
        var v = Int32(s[i - 2 * srcStride]) * t0 + Int32(s[i - srcStride]) * t1 + Int32(s[i]) * t2
        v += Int32(s[i + srcStride]) * t3 + Int32(s[i + 2 * srcStride]) * t4 + Int32(s[i + 3 * srcStride]) * t5
        v = (v + 64) >> 7
        d[i] = UInt8(truncatingIfNeeded: v < 0 ? 0 : (v > 255 ? 255 : v))
      }
    }
  }
}
