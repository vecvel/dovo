// OWNER: NAT-06
//
// VC-1 macroblock motion compensation (SMPTE 421M 8.3.6, 9.1.4, 10.3.6): picking the reference
// picture or field, chroma vector derivation and rounding, FASTUVMC, opposite-field offsets, the
// reference area limits, and intensity compensation / range conversion through sample maps.

import Foundation

extension Vc1Context {
  // MARK: Reference sample maps

  /// Applies the intensity compensation the header just parsed signalled to the pictures it
  /// names: the forward reference, or (from a second field) this frame's first field.
  func applyPendingIntensity() {
    for op in pendingIntensity {
      let target = op.target == .forward ? fwd : cur
      target?.applyIntensity(scale: op.scale, shift: op.shift, parity: op.parity)
    }
    pendingIntensity.removeAll()
  }

  /// Combines each reference's intensity compensation and Simple/Main range conversion into
  /// per-source maps.
  func prepareReferenceMaps() {
    let down: [UInt8] = (0..<256).map { UInt8(clamping: (($0 - 128) >> 1) + 128) }
    let up: [UInt8] = (0..<256).map { UInt8(clamping: (($0 - 128) << 1) + 128) }
    for source in 0..<3 {
      let picture: Vc1Picture? = source == 0 ? fwd : (source == 1 ? bwd : cur)
      var range: [UInt8]?
      if !seq.isAdvanced, let picture, source != 2 {
        if rangeredfrm && !picture.rangeReduced { range = down }
        if !rangeredfrm && picture.rangeReduced { range = up }
      }
      for parity in 0..<2 {
        for plane in 0..<2 {
          let slot = (source * 2 + parity) * 2 + plane
          let table = refMaps + slot * 256
          if let ic = picture?.intensityMap(parity: parity, plane: plane) {
            // Range conversion first, then the remap (8.3.4.11, 8.3.8).
            for i in 0..<256 { table[i] = ic[Int(range?[i] ?? UInt8(i))] }
            refMapInUse[slot] = true
          } else if let range {
            for i in 0..<256 { table[i] = range[i] }
            refMapInUse[slot] = true
          } else {
            refMapInUse[slot] = false
          }
        }
      }
    }
  }

  /// The reference for direction [dir] seen as plane [p]: a field of parity [parity] in field
  /// mode, else the whole frame. nil when the picture is missing.
  func referenceView(dir: Int, plane p: Int, parity: Int, frameField: Bool = false) -> Vc1RefView? {
    var source = dir
    if dir == 0 && fieldMode && secondField && parity != curFieldType { source = 2 }
    guard let picture = source == 0 ? fwd : (source == 1 ? bwd : cur) else { return nil }
    let plane = picture.frame.plane(p)
    // Reads past the picture replicate its edges: the coded size in the Advanced profile, the
    // macroblock grid in Simple/Main (whose rows and columns past the coded size are decoded
    // picture data).
    let edgeWidth = seq.isAdvanced ? width : mbWidth << 4
    let edgeHeight = seq.isAdvanced ? height : ((height + 15) >> 4) << 4
    let w = p == 0 ? edgeWidth : (edgeWidth + 1) >> 1
    let h = p == 0 ? edgeHeight : (edgeHeight + 1) >> 1
    let slot = (source * 2 + parity) * 2 + (p == 0 ? 0 : 1)
    let map: UnsafePointer<UInt8>? = refMapInUse[slot] ? UnsafePointer(refMaps + slot * 256) : nil
    if fieldMode || frameField {
      var view = Vc1RefView(base: UnsafePointer(plane.data + parity * plane.stride), stride: plane.stride * 2,
                            width: w, height: (h + 1 - parity) >> 1, interlaced: false, map: map)
      if !picture.interlaced {
        // A field of a progressive reference replicates its edges the progressive way (10.3.8).
        view.progressiveFieldParity = parity
        view.frameHeight = h
      }
      return view
    }
    var view = Vc1RefView(base: UnsafePointer(plane.data), stride: plane.stride, width: w, height: h,
                          interlaced: picture.interlaced, map: map)
    let oddSlot = slot + 2
    view.mapOdd = refMapInUse[oddSlot] ? UnsafePointer(refMaps + oddSlot * 256) : nil
    return view
  }

  // MARK: Block predictors

  /// Predicts a luma block from [ref] at integer position ([x], [y]) and quarter-pel fraction.
  func predictLuma(_ ref: Vc1RefView, x: Int, y: Int, fx: Int, fy: Int, size: Int,
                   dst: UnsafeMutablePointer<UInt8>, stride: Int, avg: Bool) {
    if mspel {
      let (src, s) = Vc1Interpolation.window(ref, x: x - 1, y: y - 1, w: size + 3, h: size + 3, scratch: scratch)
      Vc1Interpolation.bicubic(dst, dstStride: stride, src: src + s + 1, srcStride: s, size: size,
                               fx: fx, fy: fy, rnd: rnd, avg: avg, scratch: scratch)
    } else {
      let (src, s) = Vc1Interpolation.window(ref, x: x, y: y, w: size + 1, h: size + 1, scratch: scratch)
      Vc1Interpolation.halfPel(dst, dstStride: stride, src: src, srcStride: s, size: size,
                               hx: fx & 2 != 0, hy: fy & 2 != 0, rnd: rnd, avg: avg)
    }
  }

  /// Predicts a [w]x[h] chroma block at integer position ([x], [y]) and quarter-pel fraction.
  func predictChroma(_ ref: Vc1RefView, x: Int, y: Int, fx: Int, fy: Int, w: Int, h: Int,
                     dst: UnsafeMutablePointer<UInt8>, stride: Int, avg: Bool) {
    let (src, s) = Vc1Interpolation.window(ref, x: x, y: y, w: w + 1, h: h + 1, scratch: scratch)
    Vc1Interpolation.chroma(dst, dstStride: stride, src: src, srcStride: s, w: w, h: h,
                            x8: (fx & 3) << 1, y8: (fy & 3) << 1, rnd: rnd, avg: avg)
  }

  /// Chroma vector component from a luma one.
  @inline(__always)
  func chromaComponent(_ v: Int) -> Int { (v + ((v & 3) == 3 ? 1 : 0)) >> 1 }

  @inline(__always)
  private func fastUv(_ v: Int, reversed: Bool) -> Int {
    guard v & 1 != 0 else { return v }
    if reversed { return v < 0 ? v - 1 : v + 1 }
    return v < 0 ? v + 1 : v - 1
  }

  private func clipLuma(_ x: inout Int, _ y: inout Int) {
    if !seq.isAdvanced {
      x = min(max(x, -16), mbWidth * 16)
      y = min(max(y, -16), mbHeight * 16)
    } else {
      x = min(max(x, -17), width)
      let h = fieldMode ? (height + 1) >> 1 : height
      if fcm == .frame { y = min(max(y, -18 + (y & 1)), h + (y & 1)) } else { y = min(max(y, -18), h + 1) }
    }
  }

  private func clipChroma(_ x: inout Int, _ y: inout Int) {
    if !seq.isAdvanced {
      x = min(max(x, -8), mbWidth * 8)
      y = min(max(y, -8), mbHeight * 8)
    } else {
      x = min(max(x, -8), width >> 1)
      let h = (fieldMode ? (height + 1) >> 1 : height) >> 1
      if fcm == .frame { y = min(max(y, -8 + (y & 1)), h + (y & 1)) } else { y = min(max(y, -8), h) }
    }
  }

  // MARK: Macroblock motion compensation

  /// One vector for the whole macroblock in direction [dir]; [avg] blends into what is there
  /// (the second half of a B interpolated prediction).
  func mcOneMv(dir: Int, avg: Bool = false) {
    let mx = Int(curMv[dir][0].x)
    var my = Int(curMv[dir][0].y)
    var uvmx = chromaComponent(mx), uvmy = chromaComponent(my)
    let mbi = mbIndex(mbX, mbY)
    if !avg { chromaMv[mbi] = SIMD2<Int16>(uvmx, uvmy) }
    let parity = fieldMode ? refFieldType[dir] : 0
    if fieldMode && curFieldType != parity {
      my += 4 * curFieldType - 2
      uvmy += 4 * curFieldType - 2
    }
    if seq.fastUvMc && fcm != .frame {
      let reversed = avg && dir == 1
      uvmx = fastUv(uvmx, reversed: reversed)
      uvmy = fastUv(uvmy, reversed: reversed)
    }
    var sx = mbX * 16 + (mx >> 2), sy = mbY * 16 + (my >> 2)
    var cx = mbX * 8 + (uvmx >> 2), cy = mbY * 8 + (uvmy >> 2)
    clipLuma(&sx, &sy)
    clipChroma(&cx, &cy)
    let dy = destination(0), du = destination(1), dv = destination(2)
    if let ref = referenceView(dir: dir, plane: 0, parity: parity) {
      predictLuma(ref, x: sx, y: sy, fx: mx & 3, fy: my & 3, size: 16,
                  dst: dy.base + mbY * 16 * dy.stride + mbX * 16, stride: dy.stride, avg: avg)
    }
    for (p, d) in [(1, du), (2, dv)] {
      guard let ref = referenceView(dir: dir, plane: p, parity: parity) else { continue }
      predictChroma(ref, x: cx, y: cy, fx: uvmx, fy: uvmy, w: 8, h: 8,
                    dst: d.base + mbY * 8 * d.stride + mbX * 8, stride: d.stride, avg: avg)
    }
    if fieldMode && !avg { chromaMvField[mbi] = curFieldType != parity ? 1 : 0 }
  }

  /// Luma block [n] with its own vector (4MV; field vectors in interlaced frames).
  func mcFourMvLuma(n: Int, dir: Int, avg: Bool = false) {
    let fieldMv = fcm == .frame && blkFieldMv[blockIndex(mbX, mbY, n)] != 0
    var mx = Int(curMv[dir][n].x)
    var my = Int(curMv[dir][n].y)
    let parity = fieldMode ? refFieldType[dir] : 0
    if fieldMode && curFieldType != parity { my += 4 * curFieldType - 2 }
    if fcm == .frame {
      // Interlaced frame luma pull-back: the block may reach at most one block past the
      // picture (in field lines vertically); the fractional phase is kept.
      let qx = mbX * 16 + (mx >> 2), qy = mbY * 8 + (my >> 3)
      let fieldHeight = height >> 1
      if qx < -17 { mx -= 4 * (qx + 17) } else if qx > width { mx -= 4 * (qx - width) }
      if qy < -18 { my -= 8 * (qy + 18) } else if qy > fieldHeight + 1 { my -= 8 * (qy - fieldHeight - 1) }
    }
    let d = destination(0)
    var sx = mbX * 16 + (n & 1) * 8 + (mx >> 2)
    var sy = fieldMv ? mbY * 16 + (n > 1 ? 1 : 0) + (my >> 2) : mbY * 16 + (n & 2) * 4 + (my >> 2)
    clipLuma(&sx, &sy)
    if fieldMv {
      let off = (n > 1 ? d.stride : 0) + (n & 1) * 8
      let fieldParity = sy & 1
      guard let ref = referenceView(dir: dir, plane: 0, parity: fieldParity, frameField: true) else { return }
      predictLuma(ref, x: sx, y: sy >> 1, fx: mx & 3, fy: my & 3, size: 8,
                  dst: d.base + mbY * 16 * d.stride + mbX * 16 + off, stride: d.stride * 2, avg: avg)
    } else {
      guard let ref = referenceView(dir: dir, plane: 0, parity: parity) else { return }
      let off = (n & 2) * 4 * d.stride + (n & 1) * 8
      predictLuma(ref, x: sx, y: sy, fx: mx & 3, fy: my & 3, size: 8,
                  dst: d.base + mbY * 16 * d.stride + mbX * 16 + off, stride: d.stride, avg: avg)
    }
  }

  /// Chroma of a 4MV macroblock from its four luma vectors (progressive and field pictures).
  /// Returns the derived (unhalved) vector, or nil when the chroma is intra.
  @discardableResult
  func mcFourMvChroma(dir: Int, intra: [Bool]) -> SIMD2<Int>? {
    let mbi = mbIndex(mbX, mbY)
    var tx: Int, ty: Int
    var parity = fieldMode ? refFieldType[dir] : 0
    if !fieldMode || numref == 0 {
      let r = chromaFromFour((0..<4).map { Int(curMv[dir][$0].x) }, (0..<4).map { Int(curMv[dir][$0].y) },
                             intra: intra)
      guard r.2 > 0 else { chromaMv[mbi] = .zero; return nil }
      tx = r.0; ty = r.1
    } else {
      let r = dominantLumaMv(dir: dir)
      tx = r.0; ty = r.1
      parity = curFieldType ^ (r.2 > 2 ? 1 : 0)
    }
    var uvmx = chromaComponent(tx), uvmy = chromaComponent(ty)
    chromaMv[mbi] = SIMD2<Int16>(uvmx, uvmy)
    if seq.fastUvMc {
      uvmx = fastUv(uvmx, reversed: false)
      uvmy = fastUv(uvmy, reversed: false)
    }
    if fieldMode && curFieldType != parity { uvmy += 2 - 4 * parity }
    var cx = mbX * 8 + (uvmx >> 2), cy = mbY * 8 + (uvmy >> 2)
    clipChroma(&cx, &cy)
    for p in 1...2 {
      let d = destination(p)
      guard let ref = referenceView(dir: dir, plane: p, parity: parity) else { continue }
      predictChroma(ref, x: cx, y: cy, fx: uvmx, fy: uvmy, w: 8, h: 8,
                    dst: d.base + mbY * 8 * d.stride + mbX * 8, stride: d.stride, avg: false)
    }
    if fieldMode { chromaMvField[mbi] = curFieldType != parity ? 1 : 0 }
    return [tx, ty]
  }

  private static let fieldChromaRound = [0, 0, 1, 2, 4, 4, 5, 6, 2, 2, 3, 8, 6, 6, 7, 12]

  /// Interlaced frame chroma for 2MV-field and 4MV macroblocks: four 4x4 blocks, the top two from
  /// direction [dir] and the bottom two from [dir2].
  func mcChromaFour(dir: Int, dir2: Int, avg: Bool = false) {
    let fieldMv = blkFieldMv[blockIndex(mbX, mbY, 0)] != 0
    let vDist = fieldMv ? 1 : 4
    for i in 0..<4 {
      let d = i < 2 ? dir : dir2
      let tx = Int(curMv[d][i].x), ty = Int(curMv[d][i].y)
      let uvmx = chromaComponent(tx)
      let uvmy = fieldMv ? (ty >> 4) * 8 + Self.fieldChromaRound[ty & 15] : chromaComponent(ty)
      var cx = mbX * 8 + (i & 1) * 4 + (uvmx >> 2)
      var cy = mbY * 8 + ((i & 2) != 0 ? vDist : 0) + (uvmy >> 2)
      clipChroma(&cx, &cy)
      for p in 1...2 {
        let dv = destination(p)
        let off = (i & 1) * 4 + ((i & 2) != 0 ? vDist * dv.stride : 0)
        let dst = dv.base + mbY * 8 * dv.stride + mbX * 8 + off
        if fieldMv {
          guard let ref = referenceView(dir: d, plane: p, parity: cy & 1, frameField: true) else { continue }
          predictChroma(ref, x: cx, y: cy >> 1, fx: uvmx, fy: uvmy, w: 4, h: 4, dst: dst, stride: dv.stride * 2, avg: avg)
        } else {
          guard let ref = referenceView(dir: d, plane: p, parity: 0) else { continue }
          predictChroma(ref, x: cx, y: cy, fx: uvmx, fy: uvmy, w: 4, h: 4, dst: dst, stride: dv.stride, avg: avg)
        }
      }
    }
    if !avg {
      let t = curMv[dir][0]
      chromaMv[mbIndex(mbX, mbY)] = SIMD2<Int16>(chromaComponent(Int(t.x)), chromaComponent(Int(t.y)))
    }
  }

  // MARK: Direct-mode data of anchors

  /// Records what B pictures need from the current macroblock of an anchor picture.
  func storeDirect(_ v0: SIMD2<Int>, _ v2: SIMD2<Int>? = nil, intra: Bool, opposite: Bool = false) {
    guard let cur, mbY < cur.mbHeight else { return }
    let i = cur.directIndex(field: secondField ? 1 : 0, mb: mbY * mbWidth + mbX)
    cur.directMv[2 * i] = SIMD2<Int16>(v0.x, v0.y)
    let w = v2 ?? v0
    cur.directMv[2 * i + 1] = SIMD2<Int16>(w.x, w.y)
    cur.directFlags[i] = (intra ? 1 : 0) | (opposite ? 2 : 0)
  }
}
