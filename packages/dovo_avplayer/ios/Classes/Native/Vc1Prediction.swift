// OWNER: NAT-06
//
// VC-1 motion vector syntax and prediction (SMPTE 421M 8.3.5, 9.1.3, 10.3.5): MVDATA decoding,
// median/hybrid prediction for progressive pictures, same/opposite-field prediction with scaling
// for field pictures, field/frame prediction for interlaced frames, and B picture predictors
// (direct-mode scaling from the co-located anchor vector).

import Foundation

@inline(__always) func vc1Median(_ a: Int, _ b: Int, _ c: Int) -> Int {
  max(min(a, b), min(max(a, b), c))
}

@inline(__always) func vc1Median4(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Int {
  if a < b {
    return c < d ? (min(b, d) + max(a, c)) / 2 : (min(b, c) + max(a, d)) / 2
  }
  return c < d ? (min(a, d) + max(b, c)) / 2 : (min(a, c) + max(b, d)) / 2
}

/// Direct-mode scaling of a co-located vector by BFRACTION (in 256ths).
@inline(__always) func vc1ScaleMv(_ value: Int, _ bfraction: Int, inverse: Bool, quarterSample: Bool) -> Int {
  let n = inverse ? bfraction - 256 : bfraction
  return quarterSample ? (value * n + 128) >> 8 : 2 * ((value * n + 255) >> 9)
}

extension SIMD2 where Scalar == Int16 {
  @inline(__always) var x32: Int { Int(x) }
  @inline(__always) var y32: Int { Int(y) }
  @inline(__always) init(_ x: Int, _ y: Int) { self.init(Int16(truncatingIfNeeded: x), Int16(truncatingIfNeeded: y)) }
}

extension Vc1Context {
  // MARK: MVDATA

  /// Progressive MVDATA (GET_MVDATA): the differential, whether the macroblock has coded
  /// coefficients, and whether it is intra.
  func readMvData() -> (dx: Int, dy: Int, coeffs: Bool, intra: Bool) {
    var index = 1 + bits.vlc(codes.mvDiff[mvTableIndex])
    var coeffs = false
    if index > 36 { coeffs = true; index -= 37 }
    if index == 0 { return (0, 0, coeffs, false) }
    if index == 35 {
      let qs = quarterSample ? 1 : 0
      return (bits.read(kx - 1 + qs), bits.read(ky - 1 + qs), coeffs, false)
    }
    if index == 36 { return (0, 0, coeffs, true) }
    @inline(__always) func component(_ i: Int) -> Int {
      var v = Vc1Tables.mvOffsets[1][i]
      let size = Vc1Tables.mvSizes[i] - ((!quarterSample && i == 5) ? 1 : 0)
      if size > 0 {
        let raw = bits.read(size)
        let sign = -(raw & 1)
        v = (sign ^ ((raw >> 1) + v)) - sign
      }
      return v
    }
    let dx = component(index % 6)
    let dy = component(index / 6)
    return (dx, dy, coeffs, false)
  }

  /// Interlaced MVDATA: the differential and, with two references, the predictor flag.
  func readMvDataInterlaced() -> (dx: Int, dy: Int, predFlag: Int) {
    guard let vlc = mvVlc else { return (0, 0, 0) }
    let escape = numref != 0 ? 125 : 71
    let extendX = dmvrange & 1, extendY = (dmvrange >> 1) & 1
    let index = bits.vlc(vlc)
    if index == escape || index < 0 {
      let dx = bits.read(kx)
      var dy = bits.read(ky)
      var flag = 0
      if numref != 0 {
        flag = dy & 1
        dy = (dy + (dy & 1)) >> 1
      }
      return (dx, dy, flag)
    }
    var dx = 0, dy = 0
    var i1 = (index + 1) % 9
    if i1 != 0 {
      let v = bits.read(i1 + extendX)
      let sign = -(v & 1)
      dx = (sign ^ ((v >> 1) + Vc1Tables.mvOffsets[extendX][i1])) - sign
    }
    i1 = (index + 1) / 9
    if i1 > numref {
      let k = i1 >> numref
      let v = bits.read(k + extendY)
      let sign = -(v & 1)
      dy = (sign ^ ((v >> 1) + Vc1Tables.mvOffsets[extendY][k])) - sign
    }
    return (dx, dy, numref != 0 ? i1 & 1 : 0)
  }

  // MARK: Field scaling (10.3.5.4)

  private func refDistance(_ dir: Int) -> Int {
    min(pictType != .b ? refdist : (dir != 0 ? brfd : frfd), 3)
  }

  private func scaleSame(_ n: Int, y: Bool, dir: Int) -> Int {
    let t = (dir ^ (secondField ? 1 : 0))
    let table = Vc1Tables.fieldMvScales[t]
    let r = refDistance(dir)
    let s1 = table[1][r], s2 = table[2][r]
    let z1 = table[y ? 4 : 3][r], zo = table[y ? 6 : 5][r]
    let limit = y ? 63 : 255
    var sv: Int
    if abs(n) > limit { sv = n }
    else if abs(n) < z1 { sv = (n * s1) >> 8 }
    else if n < 0 { sv = ((n * s2) >> 8) - zo }
    else { sv = ((n * s2) >> 8) + zo }
    if !y { return min(max(sv, -rangeX), rangeX - 1) }
    if curFieldType == 1 && refFieldType[dir] == 0 { return min(max(sv, -rangeY / 2 + 1), rangeY / 2) }
    return min(max(sv, -rangeY / 2), rangeY / 2 - 1)
  }

  private func scaleOppB(_ n: Int, y: Bool, dir: Int) -> Int {
    let table = Vc1Tables.bFieldMvScales
    let b = min(brfd, 3)
    let z1 = table[y ? 4 : 3][b], zo = table[y ? 6 : 5][b], o1 = table[1][b], o2 = table[2][b]
    let limit = y ? 63 : 255
    var sv: Int
    if abs(n) > limit { sv = n }
    else if abs(n) < z1 { sv = (n * o1) >> 8 }
    else if n < 0 { sv = ((n * o2) >> 8) - zo }
    else { sv = ((n * o2) >> 8) + zo }
    if !y { return min(max(sv, -rangeX), rangeX - 1) }
    if curFieldType == 1 && refFieldType[dir] == 0 { return min(max(sv, -rangeY / 2 + 1), rangeY / 2) }
    return min(max(sv, -rangeY / 2), rangeY / 2 - 1)
  }

  /// Scales an opposite-field predictor component for a same-field reference.
  func scaleForSame(_ n: Int, y: Bool, dir: Int) -> Int {
    let hpel = quarterSample ? 0 : 1
    let v = n >> hpel
    if pictType != .b || secondField || dir == 0 {
      return scaleSame(v, y: y, dir: dir) << hpel
    }
    let b = min(brfd, 3)
    return ((v * Vc1Tables.bFieldMvScales[0][b]) >> 8) << hpel
  }

  /// Scales a same-field predictor component for an opposite-field reference.
  func scaleForOpp(_ n: Int, y: Bool, dir: Int) -> Int {
    let hpel = quarterSample ? 0 : 1
    let v = n >> hpel
    if pictType == .b && !secondField && dir == 1 {
      return scaleOppB(v, y: y, dir: dir) << hpel
    }
    let r = refDistance(dir)
    return ((v * Vc1Tables.fieldMvScales[dir ^ (secondField ? 1 : 0)][0][r]) >> 8) << hpel
  }

  // MARK: Progressive and field P prediction

  /// Predicts the motion vector of block [n] (or the whole macroblock with [oneMv]), adds the
  /// differential and stores it (8.3.5.3, 10.3.5.3).
  func predictMv(n: Int, dmvX: Int, dmvY: Int, oneMv: Bool, predFlag: Int, dir: Int) {
    var dx = dmvX, dy = dmvY
    if !quarterSample { dx <<= 1; dy <<= 1 }
    let xy = blockIndex(mbX, mbY, n)
    let wrap = b8Stride
    let mvs = mv[dir].pointer
    let fields = mvField[dir].pointer
    if mbIntra {
      for d in 0..<2 {
        mv[d][xy] = .zero
        if oneMv { mv[d][xy + 1] = .zero; mv[d][xy + wrap] = .zero; mv[d][xy + wrap + 1] = .zero }
      }
      curMv[dir][n] = .zero
      if oneMv { chromaMv[mbIndex(mbX, mbY)] = .zero }
      return
    }
    let mixed = mvMode == .mixed || (mvMode == .intensity && mvMode2 == .mixed)
    let lastCol = mbX == mbWidth - 1
    var aValid = !firstSliceLine || n == 2 || n == 3
    var bValid = aValid
    var cValid = mbX != 0 || n == 1 || n == 3
    var bIndex: Int
    if oneMv {
      let off = (fieldMode && mixed) ? (lastCol ? -2 : 2) : (lastCol ? -1 : 2)
      bIndex = xy - wrap + off
      bValid = bValid && mbWidth > 1
    } else {
      switch n {
      case 0:
        if mbX != 0 { bIndex = xy - wrap - 1 }
        else if seq.resRtmFlag { bIndex = xy - wrap + 1 }
        else { bIndex = (2 * mbY - 1) * wrap + 2 * mbWidth } // the last block two rows up
      case 1: bIndex = xy - wrap + (lastCol ? -1 : 1)
      case 2: bIndex = xy - wrap + 1
      default: bIndex = xy - wrap - 1
      }
      if fieldMode && mbWidth == 1 { bValid = bValid && cValid }
    }
    if fieldMode {
      aValid = aValid && blkIntra[xy - wrap] == 0
      bValid = bValid && blkIntra[bIndex] == 0
      cValid = cValid && blkIntra[xy - 1] == 0
    }
    var a = SIMD2<Int>.zero, b = SIMD2<Int>.zero, c = SIMD2<Int>.zero
    var fa = 0, fb = 0, fc = 0, same = 0, opp = 0
    if aValid { let v = mvs[xy - wrap]; a = [v.x32, v.y32]; fa = Int(fields[xy - wrap]); opp += fa; same += 1 - fa }
    if bValid { let v = mvs[bIndex]; b = [v.x32, v.y32]; fb = Int(fields[bIndex]); opp += fb; same += 1 - fb }
    if cValid { let v = mvs[xy - 1]; c = [v.x32, v.y32]; fc = Int(fields[xy - 1]); opp += fc; same += 1 - fc }

    var opposite = 0
    if fieldMode {
      opposite = numref == 0 ? 1 - reffield : (same <= opp ? 1 - predFlag : predFlag)
    }
    if fieldMode {
      if opposite != 0 {
        fields[xy] = 1
        refFieldType[dir] = 1 - curFieldType
        if aValid && fa == 0 { a = [scaleForOpp(a.x, y: false, dir: dir), scaleForOpp(a.y, y: true, dir: dir)] }
        if bValid && fb == 0 { b = [scaleForOpp(b.x, y: false, dir: dir), scaleForOpp(b.y, y: true, dir: dir)] }
        if cValid && fc == 0 { c = [scaleForOpp(c.x, y: false, dir: dir), scaleForOpp(c.y, y: true, dir: dir)] }
      } else {
        fields[xy] = 0
        refFieldType[dir] = curFieldType
        if aValid && fa == 1 { a = [scaleForSame(a.x, y: false, dir: dir), scaleForSame(a.y, y: true, dir: dir)] }
        if bValid && fb == 1 { b = [scaleForSame(b.x, y: false, dir: dir), scaleForSame(b.y, y: true, dir: dir)] }
        if cValid && fc == 1 { c = [scaleForSame(c.x, y: false, dir: dir), scaleForSame(c.y, y: true, dir: dir)] }
      }
    }
    var p: SIMD2<Int>
    if aValid { p = a } else if cValid { p = c } else if bValid { p = b } else { p = .zero }
    if same + opp > 1 {
      p = [vc1Median(a.x, b.x, c.x), vc1Median(a.y, b.y, c.y)]
    }
    if !fieldMode {
      // Pullback (8.3.5.3.4).
      let qx = (mbX << 6) + ((n == 1 || n == 3) ? 32 : 0)
      let qy = (mbY << 6) + ((n == 2 || n == 3) ? 32 : 0)
      let limitX = (mbWidth << 6) - 4, limitY = (mbHeight << 6) - 4
      let low = oneMv ? -60 : -28
      if qx + p.x < low { p.x = low - qx }
      if qy + p.y < low { p.y = low - qy }
      if qx + p.x > limitX { p.x = limitX - qx }
      if qy + p.y > limitY { p.y = limitY - qy }
    }
    if (!fieldMode || pictType != .b) && aValid && cValid {
      // Hybrid prediction (8.3.5.3.5).
      let sumA = abs(p.x - a.x) + abs(p.y - a.y)
      if sumA > 32 {
        p = bits.flag() ? a : c
      } else {
        let sumC = abs(p.x - c.x) + abs(p.y - c.y)
        if sumC > 32 { p = bits.flag() ? a : c }
      }
    }
    var ry = rangeY
    let rx = rangeX
    if fieldMode && numref != 0 { ry >>= 1 }
    let bias = (fieldMode && curFieldType == 1 && refFieldType[dir] == 0) ? 1 : 0
    let x = ((p.x + dx + rx) & (2 * rx - 1)) - rx
    let y = ((p.y + dy + ry - bias) & (2 * ry - 1)) - ry + bias
    let value = SIMD2<Int16>(x, y)
    mvs[xy] = value
    curMv[dir][n] = [Int32(x), Int32(y)]
    if oneMv {
      mvs[xy + 1] = value; mvs[xy + wrap] = value; mvs[xy + wrap + 1] = value
      fields[xy + 1] = fields[xy]; fields[xy + wrap] = fields[xy]; fields[xy + wrap + 1] = fields[xy]
    }
  }

  // MARK: Progressive B prediction (8.4.5)

  /// Predicts the forward/backward vectors of a progressive B macroblock; [dmv] holds the
  /// differentials per direction. Direct mode scales the co-located anchor vector.
  func predictBMv(dmvX: [Int], dmvY: [Int], direct: Bool, type: Vc1BType) {
    var dx = dmvX, dy = dmvY
    if !quarterSample { for d in 0..<2 { dx[d] <<= 1; dy[d] <<= 1 } }
    let xy = blockIndex(mbX, mbY, 0)
    let wrap = b8Stride
    if mbIntra {
      mv[0][xy] = .zero; mv[1][xy] = .zero
      curMv[0][0] = .zero; curMv[1][0] = .zero
      return
    }
    let co = colocatedMv(block: 0)
    var v = [SIMD2<Int>](repeating: .zero, count: 2)
    for d in 0..<2 {
      v[d] = [vc1ScaleMv(co.x, bfraction, inverse: d == 1, quarterSample: quarterSample),
              vc1ScaleMv(co.y, bfraction, inverse: d == 1, quarterSample: quarterSample)]
      v[d].x = min(max(v[d].x, -60 - (mbX << 6)), (mbWidth << 6) - 4 - (mbX << 6))
      v[d].y = min(max(v[d].y, -60 - (mbY << 6)), (mbHeight << 6) - 4 - (mbY << 6))
    }
    if !direct {
      let rx = rangeX, ry = rangeY
      for d in 0..<2 where (d == 0 && (type == .forward || type == .interpolated))
        || (d == 1 && (type == .backward || type == .interpolated)) {
        let mvs = mv[d].pointer
        if mbX == 0 { mvs[xy - 2] = .zero }
        let c = mvs[xy - 2]
        var p: SIMD2<Int>
        if !firstSliceLine {
          // The row above exists only below a slice's first line (on the top row it lies before
          // the vector array).
          let a = mvs[xy - 2 * wrap]
          let b = mvs[xy - 2 * wrap + (mbX == mbWidth - 1 ? -2 : 2)]
          p = mbWidth == 1 ? [a.x32, a.y32] : [vc1Median(a.x32, b.x32, c.x32), vc1Median(a.y32, b.y32, c.y32)]
        } else if mbX != 0 {
          p = [c.x32, c.y32]
        } else {
          p = .zero
        }
        let sh = seq.isAdvanced ? 6 : 5
        let low = 4 - (1 << sh)
        let qx = mbX << sh, qy = mbY << sh
        let limitX = (mbWidth << sh) - 4, limitY = (mbHeight << sh) - 4
        if qx + p.x < low { p.x = low - qx }
        if qy + p.y < low { p.y = low - qy }
        if qx + p.x > limitX { p.x = limitX - qx }
        if qy + p.y > limitY { p.y = limitY - qy }
        v[d] = [((p.x + dx[d] + rx) & (2 * rx - 1)) - rx, ((p.y + dy[d] + ry) & (2 * ry - 1)) - ry]
      }
    }
    for d in 0..<2 {
      mv[d][xy] = SIMD2<Int16>(v[d].x, v[d].y)
      curMv[d][0] = [Int32(v[d].x), Int32(v[d].y)]
    }
  }

  /// The co-located vector of the backward anchor at [block] (0 or 2) of the current macroblock
  /// (zero for intra or missing anchors).
  func colocatedMv(block: Int, field: Int = 0) -> SIMD2<Int> {
    guard let anchor = bwd, anchor.mbWidth == mbWidth, mbY < anchor.mbHeight else { return .zero }
    let i = anchor.directIndex(field: field, mb: mbY * mbWidth + mbX)
    if anchor.directFlags[i] & 1 != 0 { return .zero }
    let v = anchor.directMv[i * 2 + (block == 2 ? 1 : 0)]
    return [v.x32, v.y32]
  }

  // MARK: Interlaced frame prediction (9.1.3)

  /// Predicts block [n] of an interlaced frame macroblock; [mvn] is 1 (one vector), 2 (two field
  /// vectors, n 0 or 2) or 4 (four vectors).
  func predictMvFrame(n: Int, dmvX: Int, dmvY: Int, mvn: Int, dir: Int) {
    let xy = blockIndex(mbX, mbY, n)
    let wrap = b8Stride
    let mvs = mv[dir].pointer
    let fieldMv = blkFieldMv.pointer
    let mbi = mbIndex(mbX, mbY)
    if mbIntra {
      for d in 0..<2 {
        mv[d][xy] = .zero
        if mvn == 1 { mv[d][xy + 1] = .zero; mv[d][xy + wrap] = .zero; mv[d][xy + wrap + 1] = .zero }
      }
      curMv[0][n] = .zero
      if mvn == 1 { chromaMv[mbi] = .zero }
      return
    }
    @inline(__always) func at(_ i: Int) -> SIMD2<Int> { let v = mvs[i]; return [v.x32, v.y32] }
    @inline(__always) func avg(_ p: SIMD2<Int>, _ q: SIMD2<Int>) -> SIMD2<Int> { (p &+ q &+ 1) &>> 1 }
    @inline(__always) func mbIsIntra(_ i: Int) -> Bool { mbIntraBits[i] == 0x3F }
    let off = (n == 0 || n == 1) ? 1 : -1
    let curField = fieldMv[xy] != 0
    var a = SIMD2<Int>.zero, b = SIMD2<Int>.zero, c = SIMD2<Int>.zero
    var aValid = false, bValid = false, cValid = false
    // A: left.
    if mbX != 0 || n == 1 || n == 3 {
      if curField || fieldMv[xy - 1] == 0 {
        a = at(xy - 1)
      } else {
        a = avg(at(xy - 1), at(xy - 1 + off * wrap))
      }
      aValid = true
      if n & 1 == 0 && mbIsIntra(mbi - 1) { aValid = false; a = .zero }
    }
    // B and C: above and above-right (above-left in the last column).
    let above = blockIndex(mbX, mbY, 0) - 2 * wrap
    if n == 0 || n == 1 || curField {
      if !firstSliceLine {
        if !mbIsIntra(mbi - mbStride) {
          bValid = true
          var nAdj = n | 2
          let posB = above + (nAdj >> 1) * wrap + (nAdj & 1)
          if fieldMv[posB] != 0 && curField { nAdj = (n & 2) | (n & 1) }
          b = at(above + (nAdj >> 1) * wrap + (nAdj & 1))
          if fieldMv[posB] != 0 && !curField {
            let o = nAdj ^ 2
            b = avg(b, at(above + (o >> 1) * wrap + (o & 1)))
          }
        }
        if mbWidth > 1 {
          if !mbIsIntra(mbi - mbStride + 1) {
            cValid = true
            var nAdj = 2
            let posC = above + wrap + 2
            if fieldMv[posC] != 0 && curField { nAdj = n & 2 }
            c = at(above + (nAdj >> 1) * wrap + (nAdj & 1) + 2)
            if fieldMv[posC] != 0 && !curField {
              let o = nAdj ^ 2
              c = avg(c, at(above + (o >> 1) * wrap + (o & 1) + 2))
            }
          }
          if mbX == mbWidth - 1 {
            if !mbIsIntra(mbi - mbStride - 1) {
              cValid = true
              var nAdj = 3
              let posC = above + wrap + 1 - 2
              if fieldMv[posC] != 0 && curField { nAdj = n | 1 }
              c = at(above + (nAdj >> 1) * wrap + (nAdj & 1) - 2)
              if fieldMv[posC] != 0 && !curField { c = avg(c, at(above + 1 - 2)) }
            } else {
              cValid = false
            }
          }
        }
      }
    } else {
      b = at(blockIndex(mbX, mbY, 1)); bValid = true
      c = at(blockIndex(mbX, mbY, 0)); cValid = true
    }
    let total = (aValid ? 1 : 0) + (bValid ? 1 : 0) + (cValid ? 1 : 0)
    if mbX == 0 && !(n == 1 || n == 3) { a = .zero }
    if (firstSliceLine && curField) || (firstSliceLine && n & 2 == 0) { b = .zero; c = .zero }
    var p = SIMD2<Int>.zero
    if !curField {
      if mbWidth == 1 { p = b }
      else if total >= 2 { p = [vc1Median(a.x, b.x, c.x), vc1Median(a.y, b.y, c.y)] }
      else if total == 1 { p = aValid ? a : (bValid ? b : c) }
    } else {
      let fa = aValid && a.y & 4 != 0, fb = bValid && b.y & 4 != 0, fc = cValid && c.y & 4 != 0
      let numOpp = (fa ? 1 : 0) + (fb ? 1 : 0) + (fc ? 1 : 0)
      let numSame = total - numOpp
      if total == 3 {
        if numSame == 3 || numOpp == 3 { p = [vc1Median(a.x, b.x, c.x), vc1Median(a.y, b.y, c.y)] }
        else if numSame >= numOpp { p = !fa ? a : b }
        else { p = fa ? a : b }
      } else if total == 2 {
        if numSame >= numOpp {
          if !fa && aValid { p = a } else if !fb && bValid { p = b } else { p = c }
        } else {
          p = (fa && aValid) ? a : b
        }
      } else if total == 1 {
        p = aValid ? a : (bValid ? b : c)
      }
    }
    let rx = rangeX, ry = rangeY
    let x = ((p.x + dmvX + rx) & (2 * rx - 1)) - rx
    let y = ((p.y + dmvY + ry) & (2 * ry - 1)) - ry
    let value = SIMD2<Int16>(x, y)
    mvs[xy] = value
    curMv[dir][n] = [Int32(x), Int32(y)]
    if mvn == 1 {
      mvs[xy + 1] = value; mvs[xy + wrap] = value; mvs[xy + wrap + 1] = value
      for k in 1..<4 { curMv[dir][k] = curMv[dir][n] }
    } else if mvn == 2 {
      mvs[xy + 1] = value
      if n + 1 < 4 { curMv[dir][n + 1] = curMv[dir][n] }
    }
  }

  // MARK: Field B prediction (10.4)

  /// Predicts the vectors of an interlaced field B macroblock (or block [n] with 4MV).
  func predictBMvField(n: Int, dmvX: [Int], dmvY: [Int], oneMv: Bool, predFlag: [Int]) {
    let dir = bmvType == .backward ? 1 : 0
    if bmvType == .direct {
      var f = 0
      var v = [SIMD2<Int>](repeating: .zero, count: 2)
      if let anchor = bwd, anchor.mbWidth == mbWidth, mbY < anchor.mbHeight {
        let fieldIndex = secondField ? 1 : 0
        let i = anchor.directIndex(field: fieldIndex, mb: mbY * mbWidth + mbX)
        if anchor.directFlags[i] & 1 == 0 {
          let co = anchor.directMv[i * 2]
          for d in 0..<2 {
            v[d] = [vc1ScaleMv(co.x32, bfraction, inverse: d == 1, quarterSample: quarterSample),
                    vc1ScaleMv(co.y32, bfraction, inverse: d == 1, quarterSample: quarterSample)]
          }
          f = anchor.directFlags[i] & 2 != 0 ? 1 : 0
        }
      }
      refFieldType[0] = curFieldType ^ f
      refFieldType[1] = curFieldType ^ f
      for k in 0..<4 {
        let xy = blockIndex(mbX, mbY, k)
        for d in 0..<2 {
          mv[d][xy] = SIMD2<Int16>(v[d].x, v[d].y)
          mvField[d][xy] = UInt8(f)
          curMv[d][k] = [Int32(v[d].x), Int32(v[d].y)]
        }
      }
      return
    }
    if bmvType == .interpolated {
      predictMv(n: 0, dmvX: dmvX[0], dmvY: dmvY[0], oneMv: true, predFlag: predFlag[0], dir: 0)
      predictMv(n: 0, dmvX: dmvX[1], dmvY: dmvY[1], oneMv: true, predFlag: predFlag[1], dir: 1)
      return
    }
    predictMv(n: n, dmvX: dmvX[dir], dmvY: dmvY[dir], oneMv: oneMv, predFlag: predFlag[dir], dir: dir)
    if n == 3 || oneMv {
      let other = 1 - dir
      predictMv(n: 0, dmvX: dmvX[other], dmvY: dmvY[other], oneMv: true, predFlag: 0, dir: other)
    }
  }

  // MARK: Derived vectors

  /// The chroma vector of a 4MV macroblock from its luma vectors ([intra] per block): (tx, ty)
  /// and how many luma blocks were inter, 0 meaning the chroma is intra.
  func chromaFromFour(_ mvx: [Int], _ mvy: [Int], intra: [Bool]) -> (Int, Int, Int) {
    var idx = 0
    for k in 0..<4 where intra[k] { idx |= 1 << k }
    let count = idx.nonzeroBitCount
    switch count {
    case 0:
      return (vc1Median4(mvx[0], mvx[1], mvx[2], mvx[3]), vc1Median4(mvy[0], mvy[1], mvy[2], mvy[3]), 4)
    case 1:
      let k = idx.trailingZeroBitCount
      let o = (0..<4).filter { $0 != k }
      return (vc1Median(mvx[o[0]], mvx[o[1]], mvx[o[2]]), vc1Median(mvy[o[0]], mvy[o[1]], mvy[o[2]]), 3)
    case 2:
      let o = (0..<4).filter { !intra[$0] }
      return ((mvx[o[0]] + mvx[o[1]]) / 2, (mvy[o[0]] + mvy[o[1]]) / 2, 2)
    default:
      return (0, 0, 0)
    }
  }

  /// The dominant-field luma vector of a field 4MV macroblock (direction [dir]) and the number of
  /// blocks referencing the opposite field.
  func dominantLumaMv(dir: Int) -> (Int, Int, Int) {
    var flags = [Bool](repeating: false, count: 4)
    for k in 0..<4 { flags[k] = mvField[dir][blockIndex(mbX, mbY, k)] != 0 }
    let opp = flags.filter { $0 }.count
    let mvx = (0..<4).map { Int(curMv[dir][$0].x) }
    let mvy = (0..<4).map { Int(curMv[dir][$0].y) }
    switch opp {
    case 0, 4:
      return (vc1Median4(mvx[0], mvx[1], mvx[2], mvx[3]), vc1Median4(mvy[0], mvy[1], mvy[2], mvy[3]), opp)
    case 1, 3:
      // The three blocks on the majority side.
      let o = (0..<4).filter { flags[$0] == (opp == 3) }
      return (vc1Median(mvx[o[0]], mvx[o[1]], mvx[o[2]]), vc1Median(mvy[o[0]], mvy[o[1]], mvy[o[2]]), opp)
    default:
      let o = (0..<4).filter { !flags[$0] }
      return ((mvx[o[0]] + mvx[o[1]]) / 2, (mvy[o[0]] + mvy[o[1]]) / 2, opp)
    }
  }
}
