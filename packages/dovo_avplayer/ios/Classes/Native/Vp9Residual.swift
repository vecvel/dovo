// OWNER: NAT-06
//
// VP9 residuals (VP9 bitstream specification, sections 6.4.21-6.4.26, 8.6 and 9.3): the per-plane
// loop over transform blocks with intra prediction in raster order, the coefficient token reader
// with its band and neighbour contexts and the Pareto-derived probabilities, dequantization, and
// the hand-off to the inverse transform. Coefficients are stored transposed so the transform's
// row pass reads whole columns with vector loads.

import Foundation

/// Scans, transposed scans and coefficient neighbours, for the ten scan orders.
final class Vp9ScanSet {
  let scan: UnsafePointer<Int16>
  /// Position of scan entry c in the transposed coefficient buffer.
  let transposed: UnsafePointer<Int16>
  /// Two neighbour positions per scan entry (6.4.25 / 9.3.2 "more_coefs").
  let neighbors: UnsafePointer<Int16>
  let size: Int

  init(_ scanTable: [Int16], log2: Int, txType: Int) {
    let n = 1 << log2
    size = n * n
    scan = scanTable.permanentCopy()
    var t = [Int16](repeating: 0, count: size)
    var nb = [Int16](repeating: 0, count: size * 2)
    for c in 0..<size {
      let pos = Int(scanTable[c])
      let i = pos / n, j = pos % n
      t[c] = Int16(j * n + i)
      if c == 0 { continue }
      var a = 0, b = 0
      if i > 0 && j > 0 {
        let up = (i - 1) * n + j, left = i * n + j - 1
        if txType == Vp9.dctAdst {
          a = up; b = up
        } else if txType == Vp9.adstDct {
          a = left; b = left
        } else {
          a = up; b = left
        }
      } else if i > 0 {
        a = (i - 1) * n + j; b = a
      } else {
        a = i * n + j - 1; b = a
      }
      nb[2 * c] = Int16(a)
      nb[2 * c + 1] = Int16(b)
    }
    transposed = t.permanentCopy()
    neighbors = nb.permanentCopy()
  }

  /// [txSize][0 default, 1 col (DCT_ADST), 2 row (ADST_DCT)].
  static let all: [Vp9ScanSet] = [
    Vp9ScanSet(Vp9Tables.defaultScan4x4, log2: 2, txType: Vp9.dctDct),
    Vp9ScanSet(Vp9Tables.colScan4x4, log2: 2, txType: Vp9.dctAdst),
    Vp9ScanSet(Vp9Tables.rowScan4x4, log2: 2, txType: Vp9.adstDct),
    Vp9ScanSet(Vp9Tables.defaultScan8x8, log2: 3, txType: Vp9.dctDct),
    Vp9ScanSet(Vp9Tables.colScan8x8, log2: 3, txType: Vp9.dctAdst),
    Vp9ScanSet(Vp9Tables.rowScan8x8, log2: 3, txType: Vp9.adstDct),
    Vp9ScanSet(Vp9Tables.defaultScan16x16, log2: 4, txType: Vp9.dctDct),
    Vp9ScanSet(Vp9Tables.colScan16x16, log2: 4, txType: Vp9.dctAdst),
    Vp9ScanSet(Vp9Tables.rowScan16x16, log2: 4, txType: Vp9.adstDct),
    Vp9ScanSet(Vp9Tables.defaultScan32x32, log2: 5, txType: Vp9.dctDct),
  ]
}

/// Token probability helpers.
enum Vp9TokenTables {
  static let band4x4 = Vp9.coefband4x4.permanentCopy()
  static let band8x8 = Vp9Tables.coefband8x8plus.permanentCopy()
  static let energy = Vp9.energyClass.permanentCopy()
  static let modeToTxType = Vp9.modeToTxType.permanentCopy()
  /// Probabilities of token tree nodes 2...9 for every node-1 probability (9.3.2 pareto()).
  static let pareto: UnsafePointer<UInt8> = {
    let table = Vp9Tables.paretoTable
    var full = [UInt8](repeating: 0, count: 256 * 8)
    for prob in 1...255 {
      let x = (prob - 1) / 2
      for node in 0..<8 {
        if prob & 1 == 1 {
          full[prob * 8 + node] = table[x * 8 + node]
        } else {
          full[prob * 8 + node] = UInt8((Int(table[x * 8 + node]) + Int(table[(x + 1) * 8 + node])) >> 1)
        }
      }
    }
    return full.permanentCopy()
  }()
  static let cat: [UnsafePointer<UInt8>] = Vp9.catProbs.map { $0.permanentCopy() }
}

extension Vp9TileWorker {
  /// residual() (6.4.21).
  func residual() {
    let bsize = miSize < Vp9.block8x8 ? Vp9.block8x8 : miSize
    let f = self.f
    for plane in 0..<3 {
      let subX = plane > 0 ? f.subsamplingX : 0
      let subY = plane > 0 ? f.subsamplingY : 0
      let txSz = plane > 0 ? uvTxSize() : txSize
      let step = 1 << txSz
      let planeSz = Vp9L.ssSize[bsize * 4 + subX * 2 + subY]
      guard planeSz != Vp9.blockInvalid else { corrupt = true; return }
      let num4x4w = Vp9L.num4x4W[planeSz], num4x4h = Vp9L.num4x4H[planeSz]
      let baseX = (miCol * 8) >> subX
      let baseY = (miRow * 8) >> subY
      if isInter {
        if miSize < Vp9.block8x8 {
          for y in 0..<num4x4h {
            for x in 0..<num4x4w {
              predictInter(plane: plane, x: baseX + 4 * x, y: baseY + 4 * y, w: 4, h: 4, blockIdx: y * num4x4w + x)
            }
          }
        } else {
          predictInter(plane: plane, x: baseX, y: baseY, w: num4x4w * 4, h: num4x4h * 4, blockIdx: 0)
        }
        if corrupt { return }
      }
      let maxX = (f.miCols * 8) >> subX
      let maxY = (f.miRows * 8) >> subY
      let above = f.aboveNonzero[plane]
      let left = leftNonzero + plane * 16
      if skip && isInter {
        // Nothing to predict or read: only the contexts change.
        above.advanced(by: baseX >> 2).update(repeating: 0, count: num4x4w)
        for i in 0..<num4x4h { left[((baseY >> 2) + i) & 15] = 0 }
        continue
      }
      var blockIdx = 0
      var y = 0
      while y < num4x4h {
        var x = 0
        while x < num4x4w {
          let startX = baseX + 4 * x, startY = baseY + 4 * y
          var nonzero: UInt8 = 0
          if startX < maxX && startY < maxY {
            if !isInter {
              predictIntra(plane: plane, x: startX, y: startY, haveLeft: availL || x > 0, haveAbove: availU || y > 0,
                           notOnRight: x + step < num4x4w, txSz: txSz, blockIdx: blockIdx)
            }
            if !skip {
              let eob = tokens(plane: plane, startX: startX, startY: startY, txSz: txSz, blockIdx: blockIdx)
              if eob > 0 {
                nonzero = 1
                reconstruct(plane: plane, x: startX, y: startY, txSz: txSz, eob: eob)
              }
            }
          }
          for i in 0..<step {
            above[(startX >> 2) + i] = nonzero
            left[((startY >> 2) + i) & 15] = nonzero
          }
          blockIdx += 1
          x += step
        }
        y += step
      }
    }
  }

  /// get_uv_tx_size (6.4.22).
  @inline(__always)
  func uvTxSize() -> Int {
    if miSize < Vp9.block8x8 { return Vp9.tx4x4 }
    let uvSize = Vp9L.ssSize[miSize * 4 + f.subsamplingX * 2 + f.subsamplingY]
    guard uvSize != Vp9.blockInvalid else { return Vp9.tx4x4 }
    return min(txSize, Vp9L.maxTxSize[uvSize])
  }

  /// The transform type of a block (get_scan, 6.4.25).
  @inline(__always)
  private func transformType(plane: Int, txSz: Int, blockIdx: Int) -> Int {
    if plane > 0 || txSz == Vp9.tx32x32 { return Vp9.dctDct }
    if txSz == Vp9.tx4x4 {
      if f.lossless || isInter { return Vp9.dctDct }
      return Vp9TokenTables.modeToTxType[Int(miSize < Vp9.block8x8 ? subModes[blockIdx] : yMode)]
    }
    return Vp9TokenTables.modeToTxType[Int(yMode)]
  }

  /// tokens() (6.4.24): reads one transform block's coefficients, dequantized, into the
  /// transposed coefficient buffer. Returns the end of block (0 when empty).
  private func tokens(plane: Int, startX: Int, startY: Int, txSz: Int, blockIdx: Int) -> Int {
    let f = self.f
    let txType = transformType(plane: plane, txSz: txSz, blockIdx: blockIdx)
    currentTxType = txType
    let scanIndex = txSz == Vp9.tx32x32 ? 9 : txSz * 3 + (txType == Vp9.dctAdst ? 1 : (txType == Vp9.adstDct ? 2 : 0))
    let scans = Vp9ScanSet.all[scanIndex]
    let scan = scans.scan, transposed = scans.transposed, nb = scans.neighbors
    let segEob = 16 << (txSz << 1)
    let bands = txSz == Vp9.tx4x4 ? Vp9TokenTables.band4x4 : Vp9TokenTables.band8x8

    // Context of the first coefficient from the above and left neighbours.
    let sx = plane > 0 ? f.subsamplingX : 0, sy = plane > 0 ? f.subsamplingY : 0
    let maxX4 = (2 * f.miCols) >> sx, maxY4 = (2 * f.miRows) >> sy
    let x4 = startX >> 2, y4 = startY >> 2
    let above = f.aboveNonzero[plane], left = leftNonzero + plane * 16
    var a: UInt8 = 0, l: UInt8 = 0
    for i in 0..<(1 << txSz) {
      if x4 + i < maxX4 { a |= above[x4 + i] }
      if y4 + i < maxY4 { l |= left[(y4 + i) & 15] }
    }
    var ctx = Int(a) + Int(l)

    let ref = isInter ? 1 : 0
    let set = ((txSz * 2 + (plane > 0 ? 1 : 0)) * 2 + ref)
    let probs = p + Vp9P.coef + set * 108
    let tokenCounts = counts + Vp9C.token + set * 108
    let moreCounts = counts + Vp9C.moreCoefs + set * 72
    let countsOn = self.countsOn
    let seg = segmentId * 4 + (plane > 0 ? 2 : 0)
    let dcQ = Int(f.dequant[seg]), acQ = Int(f.dequant[seg + 1])
    let dqShift = txSz == Vp9.tx32x32 ? 1 : 0
    let bitDepth = f.bitDepth
    let cache = tokenCache
    let coef = coefficients
    let pareto = Vp9TokenTables.pareto

    var c = 0
    var checkEob = true
    var maxRowSeen = 0
    let n = 4 << txSz
    while c < segEob {
      let pos = Int(scan[c])
      let band = Int(bands[c])
      let pr = probs + (band * 6 + ctx) * 3
      if checkEob {
        let more = bool.read(pr[0])
        if countsOn { moreCounts[(band * 6 + ctx) * 2 + (more ? 1 : 0)] &+= 1 }
        if !more { break }
      }
      if !bool.read(pr[1]) {
        // ZERO_TOKEN
        if countsOn { tokenCounts[(band * 6 + ctx) * 3] &+= 1 }
        cache[pos] = 0
        checkEob = false
        c += 1
        if c < segEob { ctx = (1 + Int(cache[Int(nb[2 * c])]) + Int(cache[Int(nb[2 * c + 1])])) >> 1 }
        continue
      }
      checkEob = true
      var value: Int
      var token: Int
      if !bool.read(pr[2]) {
        token = 1
        value = 1
        if countsOn { tokenCounts[(band * 6 + ctx) * 3 + 1] &+= 1 }
      } else {
        if countsOn { tokenCounts[(band * 6 + ctx) * 3 + 2] &+= 1 }
        let pp = pareto + Int(pr[2]) * 8
        if !bool.read(pp[0]) {
          if !bool.read(pp[1]) { token = 2 } else { token = bool.read(pp[2]) ? 4 : 3 }
          value = token
        } else if !bool.read(pp[3]) {
          if !bool.read(pp[4]) {
            token = 5
            value = 5 + (bool.read(159) ? 1 : 0)
          } else {
            token = 6
            value = 7 + (bool.read(165) ? 2 : 0) + (bool.read(145) ? 1 : 0)
          }
        } else if !bool.read(pp[5]) {
          if !bool.read(pp[6]) {
            token = 7
            value = 11 + extraBits(Vp9TokenTables.cat[3], 3)
          } else {
            token = 8
            value = 19 + extraBits(Vp9TokenTables.cat[4], 4)
          }
        } else if !bool.read(pp[7]) {
          token = 9
          value = 35 + extraBits(Vp9TokenTables.cat[5], 5)
        } else {
          token = 10
          var high = 0
          for e in 0..<max(bitDepth - 8, 0) {
            if bool.read(255) { high += 1 << (5 + bitDepth - e) }
          }
          value = 67 + high + extraBits(Vp9TokenTables.cat[6], 14)
        }
      }
      cache[pos] = Vp9TokenTables.energy[token]
      let dq = ((value * (c == 0 ? dcQ : acQ)) >> dqShift)
      let signed = bool.read(128) ? -dq : dq
      coef[Int(transposed[c])] = Int32(truncatingIfNeeded: signed)
      let row = pos / n
      if row > maxRowSeen { maxRowSeen = row }
      c += 1
      if c < segEob { ctx = (1 + Int(cache[Int(nb[2 * c])]) + Int(cache[Int(nb[2 * c + 1])])) >> 1 }
    }
    currentMaxRow = maxRowSeen
    if c > 0 { eobTotal += 1 }
    return c
  }

  @inline(__always)
  private func extraBits(_ probs: UnsafePointer<UInt8>, _ count: Int) -> Int {
    var v = 0
    for i in 0..<count { v = (v << 1) | (bool.read(probs[i]) ? 1 : 0) }
    return v
  }

  /// reconstruct() (8.6.2): inverse transform and add to the prediction.
  private func reconstruct(plane: Int, x: Int, y: Int, txSz: Int, eob: Int) {
    let pl = f.current.plane(plane)
    let scanIndex = txSz == Vp9.tx32x32 ? 9
      : txSz * 3 + (currentTxType == Vp9.dctAdst ? 1 : (currentTxType == Vp9.adstDct ? 2 : 0))
    Vp9InverseTransform.add(coefficients, txSize: txSz, txType: currentTxType, eob: eob, maxRow: currentMaxRow,
                            lossless: f.lossless, bitDepth: f.bitDepth, dst: pl.pointer(x, y), stride: pl.stride,
                            temp: transformTemp)
    // Leave the coefficient buffer zeroed.
    let transposed = Vp9ScanSet.all[scanIndex].transposed
    for c in 0..<eob { coefficients[Int(transposed[c])] = 0 }
  }
}
