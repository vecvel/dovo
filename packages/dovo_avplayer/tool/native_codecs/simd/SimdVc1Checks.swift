// Kernel checks of the VC-1 / WMV and MPEG-4 / H.263 / MPEG-2 video kernels: each kernel against
// the Swift reference it replaces, on random blocks (full 16-bit range, small realistic values,
// sparse blocks, lone DCs) and random pictures, then a timing of both.

import Foundation

private let trials = 20_000

/// Fills a 64-coefficient block: one of full-range, realistic, sparse or DC-only, with edge values.
private func fillBlock(_ b: UnsafeMutablePointer<Int16>, _ rng: inout SimdRandom) {
  let kind = rng.int(0, 3)
  for i in 0..<64 {
    switch kind {
    case 0: b[i] = Int16(rng.edgy(-32768, 32767))
    case 1: b[i] = Int16(rng.edgy(-2048, 2047))
    case 2: b[i] = rng.int(0, 7) == 0 ? Int16(rng.edgy(-1024, 1023)) : 0
    default: b[i] = i == 0 ? Int16(rng.edgy(-32768, 32767)) : 0
    }
  }
}

private func fillPixels(_ p: UnsafeMutablePointer<UInt8>, _ count: Int, _ rng: inout SimdRandom) {
  for i in 0..<count { p[i] = UInt8(rng.edgy(0, 255)) }
}

/// Runs `body(kernel: Bool, block, pixels)` on the same random input both ways and compares the
/// block and the pixels (a 24 x 24 picture, stride 24, the block at (8, 8)).
private func blockCheck(_ name: String, seed: UInt64,
                        _ body: (Bool, UnsafeMutablePointer<Int16>, UnsafeMutablePointer<UInt8>) -> Void) -> Bool {
  var rng = SimdRandom(seed)
  let a = UnsafeMutablePointer<Int16>.allocate(capacity: 64), b = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
  let pa = UnsafeMutablePointer<UInt8>.allocate(capacity: 576), pb = UnsafeMutablePointer<UInt8>.allocate(capacity: 576)
  defer { a.deallocate(); b.deallocate(); pa.deallocate(); pb.deallocate() }
  for t in 0..<trials {
    fillBlock(a, &rng)
    b.update(from: a, count: 64)
    fillPixels(pa, 576, &rng)
    pb.update(from: pa, count: 576)
    body(true, a, pa + 8 * 24 + 8)
    body(false, b, pb + 8 * 24 + 8)
    guard SimdHarness.same(name + " block", a, b, 64, "trial \(t)"),
          SimdHarness.same(name + " pixels", pa, pb, 576, "trial \(t)") else { return false }
  }
  // Timing on realistic blocks.
  fillBlock(a, &rng)
  for i in 0..<64 { a[i] = Int16(rng.int(-300, 300)) }
  b.update(from: a, count: 64)
  SimdHarness.bench(name, iterations: 200_000, reference: {
    a.update(from: b, count: 64)
    body(false, a, pa + 8 * 24 + 8)
  }, kernel: {
    a.update(from: b, count: 64)
    body(true, a, pa + 8 * 24 + 8)
  })
  return true
}

func simdVc1Checks() -> [SimdCheck] {
  var checks: [SimdCheck] = []
  func add(_ name: String, _ seed: UInt64,
           _ body: @escaping (Bool, UnsafeMutablePointer<Int16>, UnsafeMutablePointer<UInt8>) -> Void) {
    checks.append(SimdCheck(name: name) { blockCheck(name, seed: seed, body) })
  }

  // VC-1 fast transforms and the residual writers.
  add("vc1.itx8x8", 1) { k, b, _ in k ? dovo_vc1_itx8x8(b) : Vc1Transform.inverse8x8Reference(b) }
  add("vc1.itx8x4", 2) { k, b, _ in k ? dovo_vc1_itx8x4(b) : Vc1Transform.inverse8x4Reference(b) }
  add("vc1.itx4x8", 3) { k, b, _ in k ? dovo_vc1_itx4x8(b) : Vc1Transform.inverse4x8Reference(b) }
  add("vc1.itx4x4", 4) { k, b, _ in k ? dovo_vc1_itx4x4(b) : Vc1Transform.inverse4x4Reference(b) }
  for (w, h) in [(8, 8), (8, 4), (4, 8), (4, 4)] {
    add("vc1.add\(w)x\(h)", UInt64(10 + w * 10 + h)) { k, b, p in
      if k { dovo_vc1_add_residual(b, p, 24, Int32(w), Int32(h)) } else {
        Vc1Transform.addReference(b, to: p, stride: 24, w: w, h: h)
      }
    }
    add("vc1.addConstant\(w)x\(h)", UInt64(40 + w * 10 + h)) { k, b, p in
      // The constant comes from the block's first two coefficients (full 32-bit range).
      let value = Int32(b[0]) << 16 | Int32(UInt16(bitPattern: b[1]))
      let v = b[2] & 1 == 0 ? Int32(b[0] >> 6) : value
      if k { dovo_vc1_add_constant(v, p, 24, Int32(w), Int32(h)) } else {
        Vc1Transform.addConstantReference(v, to: p, stride: 24, w: w, h: h)
      }
    }
  }
  add("vc1.put", 60) { k, b, p in
    let bias = b[63] & 1 == 0 ? 128 : Int32(b[63]) << 15
    if k { dovo_vc1_put(b, 8, p, 24, bias) } else { Vc1Transform.putReference(b, blockStride: 8, to: p, stride: 24, bias: bias) }
  }
  add("vc1.legacy.itx8x8", 61) { k, b, _ in k ? dovo_vc1_legacy_itx8x8(b) : Vc1LegacyTransform.inverse8x8Reference(b) }
  add("vc1.legacy.add8x8", 62) { k, b, p in
    if k { dovo_vc1_legacy_add8x8(b, p, 24) } else { Vc1LegacyTransform.addReference(b, to: p, stride: 24, w: 8, h: 8) }
  }
  // WMV 7/8, X8 intra, MPEG-4 and MPEG-2.
  add("wmv.idct8x8", 70) { k, b, _ in k ? dovo_wmv_idct8x8(b) : WmvIdct.transform8x8Reference(b) }
  add("x8.idctAdd", 71) { k, b, p in
    if k { dovo_x8_idct_add(b, p, 24) } else { Vc1IntraX8Transform.addReference(b, to: p, stride: 24) }
  }
  add("wmv.add8x4", 74) { k, b, p in k ? dovo_wmv_add8x4(b, p, 24) : WmvIdct.add8x4Reference(b, p, 24) }
  add("wmv.add4x8", 75) { k, b, p in k ? dovo_wmv_add4x8(b, p, 24) : WmvIdct.add4x8Reference(b, p, 24) }
  add("m4v.idct", 72) { k, b, _ in k ? dovo_m4v_idct(b) : M4vIdct.transformReference(b) }
  let scratch = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
  add("mpeg2.idct", 73) { k, b, p in
    // Row mask and DC flag derived from the block (true masks, and sometimes a single row).
    var rows = 0
    for r in 0..<8 where (0..<8).contains(where: { b[r * 8 + $0] != 0 }) { rows |= 1 << r }
    let dcOnly = b[1] & 0x10 == 0x10 && (1..<64).allSatisfy { b[$0] == 0 }
    if b[5] & 3 == 3 { rows = 1 }
    let add = b[7] & 1 == 1
    if k { dovo_mpeg2_idct(b, Int32(rows), dcOnly ? 1 : 0, p, 24, add ? 1 : 0) } else {
      Mpeg2Idct.applyReference(b, rows: rows, dcOnly: dcOnly, scratch: scratch, dst: p, stride: 24, add: add)
    }
  }
  return checks + simdVc1FilterChecks()
}

// MARK: - Filters and motion compensation

/// A random picture: noise, a smooth gradient with small noise (so the filters' conditions hold),
/// or flat areas, with edge values.
private func fillPicture<T: FixedWidthInteger>(_ p: UnsafeMutablePointer<T>, _ count: Int, lo: Int, hi: Int,
                                               _ rng: inout SimdRandom) {
  let kind = rng.int(0, 2)
  let base = rng.int(lo, hi), slope = rng.int(-3, 3), noise = rng.int(0, 4)
  for i in 0..<count {
    let v: Int
    switch kind {
    case 0: v = rng.edgy(lo, hi)
    case 1: v = base + slope * (i % 7) + rng.int(-noise, noise)
    default: v = base + (i % 40 < 20 ? 0 : rng.int(-12, 12))
    }
    p[i] = T(truncatingIfNeeded: max(lo, min(hi, v)))
  }
}

/// Runs `body(kernel, rng, picture, destination)` on two copies of a 48 x 48 picture of T (stride
/// 48) and of a 48 x 48 destination picture and compares both; `body` draws its parameters from a
/// copy of the random source, so both runs see the same ones.
private func pictureCheck<T: FixedWidthInteger>(_ name: String, _: T.Type, seed: UInt64, lo: Int, hi: Int,
                                                _ body: (Bool, inout SimdRandom, UnsafeMutablePointer<T>,
                                                         UnsafeMutablePointer<UInt8>) -> Void,
                                                bench: (Bool, UnsafeMutablePointer<T>, UnsafeMutablePointer<UInt8>) -> Void)
  -> Bool {
  var rng = SimdRandom(seed)
  let n = 48 * 48
  let a = UnsafeMutablePointer<T>.allocate(capacity: n), b = UnsafeMutablePointer<T>.allocate(capacity: n)
  let da = UnsafeMutablePointer<UInt8>.allocate(capacity: n), db = UnsafeMutablePointer<UInt8>.allocate(capacity: n)
  defer { a.deallocate(); b.deallocate(); da.deallocate(); db.deallocate() }
  for t in 0..<trials {
    fillPicture(a, n, lo: lo, hi: hi, &rng)
    b.update(from: a, count: n)
    fillPicture(da, n, lo: 0, hi: 255, &rng)
    db.update(from: da, count: n)
    var r1 = rng, r2 = rng
    body(true, &r1, a, da)
    body(false, &r2, b, db)
    rng = r1
    guard SimdHarness.same(name + " picture", a, b, n, "trial \(t)"),
          SimdHarness.same(name + " destination", da, db, n, "trial \(t)") else { return false }
  }
  fillPicture(a, n, lo: lo, hi: hi, &rng)
  SimdHarness.bench(name, iterations: 200_000, reference: { bench(false, a, da) }, kernel: { bench(true, a, da) })
  return true
}

private func simdVc1FilterChecks() -> [SimdCheck] {
  let at = 16 * 48 + 16  // the block at (16, 16)
  var checks: [SimdCheck] = []
  checks.append(SimdCheck(name: "vc1.overlapV") {
    pictureCheck("vc1.overlapV", Int16.self, seed: 100, lo: -32768, hi: 32767, { k, r, p, _ in
      let rows = r.int(1, 16), odd = r.bool()
      if k { dovo_vc1_overlap_v(p + at, 48, Int32(rows), odd ? 1 : 0) } else {
        Vc1Filters.overlapVerticalEdgeReference(p + at, stride: 48, rows: rows, startOdd: odd)
      }
    }, bench: { k, p, _ in
      if k { dovo_vc1_overlap_v(p + at, 48, 8, 0) } else { Vc1Filters.overlapVerticalEdgeReference(p + at, stride: 48, rows: 8) }
    })
  })
  checks.append(SimdCheck(name: "vc1.overlapH") {
    pictureCheck("vc1.overlapH", Int16.self, seed: 101, lo: -32768, hi: 32767, { k, r, p, _ in
      let columns = r.int(1, 16)
      if k { dovo_vc1_overlap_h(p + at, 48, Int32(columns)) } else {
        Vc1Filters.overlapHorizontalEdgeReference(p + at, stride: 48, columns: columns)
      }
    }, bench: { k, p, _ in
      if k { dovo_vc1_overlap_h(p + at, 48, 8) } else { Vc1Filters.overlapHorizontalEdgeReference(p + at, stride: 48, columns: 8) }
    })
  })
  let wmvScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
  checks.append(SimdCheck(name: "wmv.mspel") {
    pictureCheck("wmv.mspel", UInt8.self, seed: 110, lo: 0, hi: 255, { k, r, p, d in
      let dxy = r.int(0, 7)
      if k { dovo_wmv_mspel(Int32(dxy), d + at, p + at, 48) } else {
        WmvMspel.blockReference(dxy, d + at, p + at, 48, scratch: wmvScratch)
      }
    }, bench: { k, p, d in
      if k { dovo_wmv_mspel(6, d + at, p + at, 48) } else { WmvMspel.blockReference(6, d + at, p + at, 48, scratch: wmvScratch) }
    })
  })
  checks.append(SimdCheck(name: "wmv.loopFilter") {
    pictureCheck("wmv.loopFilter", UInt8.self, seed: 111, lo: 0, hi: 255, { k, r, p, _ in
      let geometry = [(48, 1), (1, 48)][r.int(0, 1)]
      let q = r.edgy(0, 31)
      if k { dovo_wmv_loop_filter_edge(p + at, geometry.0, geometry.1, Int32(q)) } else {
        WmvLoopFilter.edgeReference(p + at, step: geometry.0, along: geometry.1, qscale: q)
      }
    }, bench: { k, p, _ in
      if k { dovo_wmv_loop_filter_edge(p + at, 1, 48, 12) } else { WmvLoopFilter.edgeReference(p + at, step: 1, along: 48, qscale: 12) }
    })
  })
  checks.append(SimdCheck(name: "x8.loopFilter") {
    pictureCheck("x8.loopFilter", UInt8.self, seed: 112, lo: 0, hi: 255, { k, r, p, _ in
      let geometry = [(48, 1), (1, 48)][r.int(0, 1)]
      let quant = r.edgy(1, 62)
      if k { dovo_x8_loop_filter(p + at, geometry.0, geometry.1, Int32(quant)) } else {
        Vc1IntraX8Transform.loopFilterReference(p + at, across: geometry.0, along: geometry.1, quant: quant)
      }
    }, bench: { k, p, _ in
      if k { dovo_x8_loop_filter(p + at, 1, 48, 20) } else {
        Vc1IntraX8Transform.loopFilterReference(p + at, across: 1, along: 48, quant: 20)
      }
    })
  })
  checks.append(SimdCheck(name: "vc1.deblock") {
    pictureCheck("vc1.deblock", UInt8.self, seed: 102, lo: 0, hi: 255, { k, r, p, _ in
      let geometry = [(1, 48), (48, 1), (1, 96), (96, 1)][r.int(0, 3)]
      let length = 4 * r.int(1, 4)
      let pq = Int32(r.edgy(0, 40) + (r.int(0, 20) == 0 ? 100_000 : 0))
      if k { dovo_vc1_loop_filter_edge(p + at, geometry.0, geometry.1, Int32(length), pq) } else {
        Vc1Filters.filterEdgeReference(p + at, along: geometry.0, across: geometry.1, length: length, pq: pq)
      }
    }, bench: { k, p, _ in
      if k { dovo_vc1_loop_filter_edge(p + at, 48, 1, 16, 12) } else {
        Vc1Filters.filterEdgeReference(p + at, along: 48, across: 1, length: 16, pq: 12)
      }
    })
  })
  let scratch = Vc1McScratch()
  checks.append(SimdCheck(name: "vc1.bicubic") {
    pictureCheck("vc1.bicubic", UInt8.self, seed: 103, lo: 0, hi: 255, { k, r, p, d in
      let size = r.bool() ? 8 : 16, fx = r.int(0, 3), fy = r.int(0, 3), rnd = Int32(r.int(0, 1)), avg = r.bool()
      if k { dovo_vc1_bicubic(d + at, 48, p + at, 48, Int32(size), Int32(fx), Int32(fy), rnd, avg ? 1 : 0) } else {
        Vc1Interpolation.bicubicReference(d + at, dstStride: 48, src: p + at, srcStride: 48, size: size, fx: fx, fy: fy,
                                          rnd: rnd, avg: avg, scratch: scratch)
      }
    }, bench: { k, p, d in
      if k { dovo_vc1_bicubic(d + at, 48, p + at, 48, 16, 1, 3, 0, 0) } else {
        Vc1Interpolation.bicubicReference(d + at, dstStride: 48, src: p + at, srcStride: 48, size: 16, fx: 1, fy: 3,
                                          rnd: 0, avg: false, scratch: scratch)
      }
    })
  })
  checks.append(SimdCheck(name: "vc1.halfPel") {
    pictureCheck("vc1.halfPel", UInt8.self, seed: 104, lo: 0, hi: 255, { k, r, p, d in
      let size = r.bool() ? 8 : 16, hx = r.bool(), hy = r.bool(), rnd = Int32(r.int(0, 1)), avg = r.bool()
      if k { dovo_vc1_halfpel(d + at, 48, p + at, 48, Int32(size), hx ? 1 : 0, hy ? 1 : 0, rnd, avg ? 1 : 0) } else {
        Vc1Interpolation.halfPelReference(d + at, dstStride: 48, src: p + at, srcStride: 48, size: size, hx: hx, hy: hy,
                                          rnd: rnd, avg: avg)
      }
    }, bench: { k, p, d in
      if k { dovo_vc1_halfpel(d + at, 48, p + at, 48, 16, 1, 1, 0, 0) } else {
        Vc1Interpolation.halfPelReference(d + at, dstStride: 48, src: p + at, srcStride: 48, size: 16, hx: true, hy: true,
                                          rnd: 0, avg: false)
      }
    })
  })
  checks.append(SimdCheck(name: "vc1.chroma") {
    pictureCheck("vc1.chroma", UInt8.self, seed: 105, lo: 0, hi: 255, { k, r, p, d in
      let w = r.bool() ? 8 : 4, h = r.bool() ? 8 : 4, x8 = r.int(0, 7), y8 = r.int(0, 7)
      let rnd = Int32(r.int(0, 1)), avg = r.bool()
      if k { dovo_vc1_chroma(d + at, 48, p + at, 48, Int32(w), Int32(h), Int32(x8), Int32(y8), rnd, avg ? 1 : 0) } else {
        Vc1Interpolation.chromaReference(d + at, dstStride: 48, src: p + at, srcStride: 48, w: w, h: h, x8: x8, y8: y8,
                                         rnd: rnd, avg: avg)
      }
    }, bench: { k, p, d in
      if k { dovo_vc1_chroma(d + at, 48, p + at, 48, 8, 8, 2, 6, 0, 0) } else {
        Vc1Interpolation.chromaReference(d + at, dstStride: 48, src: p + at, srcStride: 48, w: 8, h: 8, x8: 2, y8: 6,
                                         rnd: 0, avg: false)
      }
    })
  })
  checks.append(SimdCheck(name: "m4v.halfPel") {
    pictureCheck("m4v.halfPel", UInt8.self, seed: 106, lo: 0, hi: 255, { k, r, p, d in
      let w = r.bool() ? 8 : 16, h = r.int(1, 16), dx = r.int(0, 1), dy = r.int(0, 1), rounding = r.int(0, 1)
      let average = r.bool()
      if k {
        dovo_m4v_halfpel(p + at, 48, d + at, 48, Int32(w), Int32(h), Int32(dx), Int32(dy), Int32(rounding), average ? 1 : 0)
      } else {
        M4vMotion.halfPelReference(p + at, 48, d + at, 48, w: w, h: h, dx: dx, dy: dy, rounding: rounding, average: average)
      }
    }, bench: { k, p, d in
      if k { dovo_m4v_halfpel(p + at, 48, d + at, 48, 16, 16, 1, 1, 0, 0) } else {
        M4vMotion.halfPelReference(p + at, 48, d + at, 48, w: 16, h: 16, dx: 1, dy: 1, rounding: 0, average: false)
      }
    })
  })
  return checks
}
