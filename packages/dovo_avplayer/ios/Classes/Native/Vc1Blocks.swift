// OWNER: NAT-06
//
// VC-1 block layer (SMPTE 421M 8.1, 8.3.7): AC coefficient decoding with the three escape modes,
// DC and AC prediction with quantiser rescaling, intra block reconstruction into coefficients, and
// inter residual blocks with variable-size transforms written straight onto the prediction.

import Foundation

/// The quantiser of a macroblock and whether it was signalled explicitly (HALFQP then doesn't
/// apply).
struct Vc1Quant {
  var value: Int
  var explicit: Bool
}

extension Vc1Context {
  // MARK: Coefficients

  /// One AC coefficient of coding set [set]: (last, run, value); nil on a bad code.
  @inline(__always)
  func decodeAcCoefficient(_ set: Vc1AcSet) -> (last: Bool, run: Int, value: Int)? {
    let index = bits.vlc(set.vlc)
    guard index >= 0 else { return nil }
    var run: Int, level: Int, last: Bool, sign: Int
    if index != set.escape {
      run = Int(set.run[index])
      level = Int(set.level[index])
      last = index >= set.firstLast || bits.bitsLeft < 0
      sign = bits.bit()
    } else {
      let mode = bits.decode210()
      if mode != 2 {
        let i = bits.vlc(set.vlc)
        guard i >= 0, i < set.escape else { return nil }
        run = Int(set.run[i])
        level = Int(set.level[i])
        last = i >= set.firstLast
        if mode == 0 {
          level += last ? set.lastDeltaLevel[run] : set.deltaLevel[run]
        } else {
          run += (last ? set.lastDeltaRun[min(level, 127)] : set.deltaRun[min(level, 127)]) + 1
        }
        sign = bits.bit()
      } else {
        last = bits.flag()
        if esc3LevelLength == 0 {
          if pq < 8 || dquantfrm {
            esc3LevelLength = bits.read(3)
            if esc3LevelLength == 0 { esc3LevelLength = bits.read(2) + 8 }
          } else {
            esc3LevelLength = bits.unary(stop: 1, limit: 6) + 2
          }
          esc3RunLength = 3 + bits.read(2)
        }
        run = bits.read(esc3RunLength)
        sign = bits.bit()
        level = bits.read(esc3LevelLength)
      }
    }
    return (last, run, sign != 0 ? -level : level)
  }

  // MARK: Quantiser

  /// MQUANT for the current macroblock (GET_MQUANT, 7.1.3.6).
  func macroblockQuant() -> Vc1Quant {
    guard dquantfrm else { return Vc1Quant(value: pq, explicit: false) }
    var q = Vc1Quant(value: pq, explicit: false)
    if dqprofile == 3 {
      if dqbilevel {
        if bits.flag() { q = Vc1Quant(value: altpq, explicit: true) }
      } else {
        let diff = bits.read(3)
        q = Vc1Quant(value: diff != 7 ? pq + diff : bits.read(5), explicit: true)
      }
    }
    var edges = 0
    switch dqprofile {
    case 2: edges = 1 << dqsbedge
    case 1: edges = (3 << dqsbedge) % 15
    case 0: edges = 15
    default: break
    }
    if (edges & 1 != 0 && mbX == 0) || (edges & 2 != 0 && mbY == 0)
      || (edges & 4 != 0 && mbX == mbWidth - 1) || (edges & 8 != 0 && mbY == mbHeight - 1) {
      q = Vc1Quant(value: altpq, explicit: true)
    }
    if q.value <= 0 || q.value > 31 { q.value = 1 }
    return q
  }

  // MARK: Intra blocks

  /// Where block [n] of the current macroblock keeps its DC/AC predictors.
  private struct Predictors {
    let dc: UnsafeMutablePointer<Int16>
    let dcStride: Int
    let ac: UnsafeMutablePointer<Int16>
    let acStride: Int
  }

  @inline(__always)
  private func predictors(_ n: Int) -> Predictors {
    if n < 4 {
      let i = blockIndex(mbX, mbY, n)
      return Predictors(dc: dcLuma.pointer + i, dcStride: b8Stride, ac: acLuma.pointer + i * 16, acStride: b8Stride * 16)
    }
    let i = mbIndex(mbX, mbY)
    let dc = n == 4 ? dcCb : dcCr
    let ac = n == 4 ? acCb : acCr
    return Predictors(dc: dc!.pointer + i, dcStride: mbStride, ac: ac!.pointer + i * 16, acStride: mbStride * 16)
  }

  /// The quantisers of the left, top and top-left neighbours of block [n].
  @inline(__always)
  private func neighbourQuants(_ n: Int, current q: Int) -> (left: Int, top: Int, topLeft: Int) {
    let i = mbIndex(mbX, mbY)
    let left = (n == 1 || n == 3) ? q : Int(qscale[i - 1])
    let top = (n == 2 || n == 3) ? q : Int(qscale[i - mbStride])
    let topLeft: Int
    switch n {
    case 3: topLeft = q
    case 1: topLeft = Int(qscale[i - mbStride])
    case 2: topLeft = Int(qscale[i - 1])
    default: topLeft = Int(qscale[i - mbStride - 1])
    }
    return (left, top, topLeft)
  }

  /// Decodes intra block [n] into [block] (dequantised coefficients, natural order).
  /// [simpleIntra] selects the Simple/Main I picture rules (fixed quantiser, default predictors at
  /// picture edges); otherwise neighbours count only when [aAvail]/[cAvail] say so.
  func decodeIntraBlock(_ block: UnsafeMutablePointer<Int16>, n: Int, coded: Bool, quant: Vc1Quant,
                        codingSet set: Int, aAvail: Bool, cAvail: Bool, simpleIntra: Bool) -> Bool {
    block.update(repeating: 0, count: 64)
    let q = quant.value
    let pr = predictors(n)
    // DC differential.
    var dcDiff = bits.vlc(codes.dc[dcTable][n < 4 ? 0 : 1])
    guard dcDiff >= 0 else { return false }
    if dcDiff != 0 {
      let m = (q == 1 || q == 2) ? 3 - q : 0
      if dcDiff == 119 {
        dcDiff = bits.read(8 + m)
      } else if m > 0 {
        dcDiff = (dcDiff << m) + bits.read(m) - ((1 << m) - 1)
      }
      if bits.flag() { dcDiff = -dcDiff }
    }
    let dcScale = Vc1Tables.dcScale[q]
    var a = Int(pr.dc[-pr.dcStride]), b = Int(pr.dc[-pr.dcStride - 1]), c = Int(pr.dc[-1])
    var leftPred: Bool
    var usePred = acPred
    let nq = neighbourQuants(n, current: q)
    if simpleIntra {
      let outer = (pq < 9 || !seq.overlap) ? (1024 + (dcScale >> 1)) / dcScale : 0
      if firstSliceLine && n != 2 && n != 3 { b = outer; a = outer }
      if mbX == 0 && n != 1 && n != 3 { b = outer; c = outer }
      leftPred = abs(a - b) <= abs(b - c)
      dcDiff += leftPred ? c : a
    } else {
      let dqIndex = dcScale - 1
      @inline(__always) func rescale(_ v: Int, _ q2: Int) -> Int {
        (v * Vc1Tables.dcScale[q2] * Vc1Tables.dqScale[dqIndex] + 0x20000) >> 18
      }
      if cAvail && n != 1 && n != 3 && nq.left != 0 && nq.left != q { c = rescale(c, nq.left) }
      if aAvail && n != 2 && n != 3 && nq.top != 0 && nq.top != q { a = rescale(a, nq.top) }
      if aAvail && cAvail && n != 3 && nq.topLeft != 0 && nq.topLeft != q { b = rescale(b, nq.topLeft) }
      if cAvail && (!aAvail || abs(a - b) <= abs(b - c)) {
        leftPred = true
        dcDiff += c
      } else if aAvail {
        leftPred = false
        dcDiff += a
      } else {
        leftPred = true
      }
      if !aAvail && !cAvail { usePred = false }
    }
    pr.dc[0] = Int16(truncatingIfNeeded: dcDiff)
    block[0] = Int16(truncatingIfNeeded: dcDiff * dcScale)

    let scale = q * 2 + (quant.explicit ? 0 : halfpq)
    let neighbour = leftPred ? pr.ac - 16 : pr.ac - pr.acStride
    let saved = pr.ac
    // Prediction direction: the left neighbour's first column, or the top one's first row.
    let step = leftPred ? 8 : 1
    let neighbourPart = leftPred ? neighbour : neighbour + 8
    // Quantiser rescaling of predicted AC coefficients (not for Simple/Main I pictures).
    var q1 = 0, q2 = 0
    if !simpleIntra && usePred {
      let qn = leftPred ? (cAvail ? nq.left : 0) : (aAvail ? nq.top : 0)
      q1 = q * 2 + (q == pq ? halfpq : 0) - 1
      q2 = qn != 0 ? qn * 2 + (qn == pq ? halfpq : 0) - 1 : 0
      guard q1 >= 1 else { return false }
    }
    @inline(__always) func predicted(_ k: Int) -> Int {
      let v = Int(neighbourPart[k])
      if q2 != 0 && q1 != q2 { return (v * q2 * Vc1Tables.dqScale[q1 - 1] + 0x20000) >> 18 }
      return v
    }
    if coded {
      let scan: [UInt8]
      if pictType != .i && !isBI {
        // An intra block in a P or B picture is scanned like an inter block (progressive), by
        // its prediction direction in an interlaced frame when it predicts, else interlaced.
        switch fcm {
        case .progressive: scan = Vc1Tables.scan8x8[0]
        case .frame: scan = usePred ? Vc1Tables.scan8x8[leftPred ? 3 : 2] : Vc1Tables.interlaced8x8
        case .field: scan = Vc1Tables.interlaced8x8
        }
      } else if acPred {
        scan = (!usePred && fcm == .frame) ? Vc1Tables.interlaced8x8 : Vc1Tables.scan8x8[leftPred ? 3 : 2]
      } else {
        scan = fcm == .frame ? Vc1Tables.interlaced8x8 : Vc1Tables.scan8x8[1]
      }
      let acSet = codes.ac[set]
      var i = 1
      while true {
        guard let coef = decodeAcCoefficient(acSet) else { return false }
        i += coef.run
        if i > 63 { break }
        block[Int(scan[i])] = Int16(truncatingIfNeeded: coef.value)
        i += 1
        if coef.last { break }
      }
      if usePred {
        for k in 1..<8 { block[k * step] = Int16(truncatingIfNeeded: Int(block[k * step]) + predicted(k)) }
      }
      for k in 1..<8 {
        saved[k] = block[k * 8]
        saved[k + 8] = block[k]
      }
      for k in 1..<64 where block[k] != 0 {
        var v = Int(block[k]) * scale
        if pquantizer == 0 { v += v < 0 ? -q : q }
        block[k] = Int16(truncatingIfNeeded: v)
      }
    } else {
      for k in 0..<16 { saved[k] = 0 }
      if usePred {
        let base = leftPred ? 0 : 8
        for k in 1..<8 {
          let v = predicted(k)
          saved[base + k] = Int16(truncatingIfNeeded: v)
          var s = v * scale
          if pquantizer == 0 && s != 0 { s += s < 0 ? -q : q }
          block[k * step] = Int16(truncatingIfNeeded: s)
        }
      }
    }
    return true
  }

  // MARK: Inter blocks

  /// Adds the inverse transform of a [w]x[h] residual block to [dst]: the fast transform (with
  /// its lone-DC shortcut) or, for RES_FASTTX = 0 streams, the legacy one.
  @inline(__always)
  func addResidual(_ block: UnsafeMutablePointer<Int16>, loneDc: Bool, to dst: UnsafeMutablePointer<UInt8>,
                   stride: Int, w: Int, h: Int) {
    if !seq.resFastTx {
      Vc1LegacyTransform.add(block, to: dst, stride: stride, w: w, h: h)
      return
    }
    switch (w, h) {
    case (8, 8):
      if loneDc { Vc1Transform.addConstant(Vc1Transform.dc8x8(Int32(block[0])), to: dst, stride: stride, w: 8, h: 8); return }
      Vc1Transform.inverse8x8(block)
    case (8, 4):
      if loneDc { Vc1Transform.addConstant(Vc1Transform.dc8x4(Int32(block[0])), to: dst, stride: stride, w: 8, h: 4); return }
      Vc1Transform.inverse8x4(block)
    case (4, 8):
      if loneDc { Vc1Transform.addConstant(Vc1Transform.dc4x8(Int32(block[0])), to: dst, stride: stride, w: 4, h: 8); return }
      Vc1Transform.inverse4x8(block)
    default:
      if loneDc { Vc1Transform.addConstant(Vc1Transform.dc4x4(Int32(block[0])), to: dst, stride: stride, w: 4, h: 4); return }
      Vc1Transform.inverse4x4(block)
    }
    Vc1Transform.add(block, to: dst, stride: stride, w: w, h: h)
  }

  /// The inverse transform of an intra block in place.
  @inline(__always)
  func inverseIntra(_ block: UnsafeMutablePointer<Int16>) {
    if seq.resFastTx { Vc1Transform.inverse8x8(block) } else { Vc1LegacyTransform.inverse8x8(block) }
  }


  /// Decodes inter block [n] and adds its residual to [dst]. [ttmb] is the macroblock transform
  /// type state (-1: read TTBLK). Returns the sub-block coded pattern (bit 0 top-left, 1 top-right,
  /// 2 bottom-left, 3 bottom-right) and the transform type used, or nil on a bad code.
  func decodeInterBlock(_ block: UnsafeMutablePointer<Int16>, n: Int, quant: Vc1Quant, ttmb: Int,
                        firstBlock: Bool, dst: UnsafeMutablePointer<UInt8>, stride: Int) -> (pattern: Int, tt: Int)? {
    block.update(repeating: 0, count: 64)
    let q = quant.value
    var tt = ttmb & 7
    var subPattern = 0 // bits set: sub-block NOT coded (decoder's own layout below)
    if ttmb == -1 {
      let s = bits.vlc(codes.ttblk[ttIndex])
      guard s >= 0 else { return nil }
      tt = Vc1Tt.fromTtblk[ttIndex][s]
    }
    var subblocks4x4 = 0xF // coded 4x4 sub-blocks, bit j for sub-block j (0 TL … 3 BR)
    if tt == Vc1Tt.t4x4 {
      let s = bits.vlc(codes.subblock[ttIndex])
      guard s >= 0 else { return nil }
      let codedPattern = s + 1 // bit 3 = top-left … bit 0 = bottom-right
      subblocks4x4 = 0
      for j in 0..<4 where codedPattern & (8 >> j) != 0 { subblocks4x4 |= 1 << j }
    }
    // Two-halves pattern for 8x4 / 4x8: bit 1 first half not coded, bit 0 second half not coded.
    if tt != Vc1Tt.t8x8 && tt != Vc1Tt.t4x4
      && ((ttmbf || (ttmb != -1 && ttmb & 8 != 0 && !firstBlock)) || (!seq.resRtmFlag && !firstBlock)) {
      subPattern = bits.decode012()
      if subPattern != 0 { subPattern ^= 3 }
      if tt == Vc1Tt.t8x4Top || tt == Vc1Tt.t8x4Bottom { tt = Vc1Tt.t8x4 }
      if tt == Vc1Tt.t4x8Right || tt == Vc1Tt.t4x8Left { tt = Vc1Tt.t4x8 }
    }
    if tt == Vc1Tt.t8x4Top || tt == Vc1Tt.t8x4Bottom {
      subPattern = tt == Vc1Tt.t8x4Top ? 1 : 2
      tt = Vc1Tt.t8x4
    }
    if tt == Vc1Tt.t4x8Right || tt == Vc1Tt.t4x8Left {
      subPattern = tt == Vc1Tt.t4x8Left ? 1 : 2
      tt = Vc1Tt.t4x8
    }
    let scale = q * 2 + (quant.explicit ? 0 : halfpq)
    let acSet = codes.ac[codingSet2]
    let interlacedScan = fcm != .progressive

    /// Reads coefficients into [block] + [offset] along [scan] (at most [count]); returns how many
    /// positions were consumed (1 means a lone DC).
    func readCoefficients(scan: [UInt8], count: Int, offset: Int) -> Int? {
      var i = 0
      while true {
        guard let coef = decodeAcCoefficient(acSet) else { return nil }
        i += coef.run
        if i >= count { break }
        var v = coef.value * scale
        if pquantizer == 0 { v += v < 0 ? -q : q }
        block[offset + Int(scan[i])] = Int16(truncatingIfNeeded: v)
        i += 1
        if coef.last { break }
      }
      return i
    }

    var pattern = 0
    switch tt {
    case Vc1Tt.t8x8:
      pattern = 0xF
      guard let used = readCoefficients(scan: interlacedScan ? Vc1Tables.interlaced8x8 : Vc1Tables.scan8x8[0],
                                        count: 64, offset: 0) else { return nil }
      addResidual(block, loneDc: used == 1, to: dst, stride: stride, w: 8, h: 8)
    case Vc1Tt.t4x4:
      pattern = subblocks4x4
      let scan = interlacedScan ? Vc1Tables.interlaced4x4 : Vc1Tables.progressive4x4
      for j in 0..<4 where subblocks4x4 & (1 << j) != 0 {
        let off = (j & 1) * 4 + (j & 2) * 16
        guard let used = readCoefficients(scan: scan, count: 16, offset: off) else { return nil }
        let d = dst + (j & 1) * 4 + (j & 2) * 2 * stride
        addResidual(block + off, loneDc: used == 1, to: d, stride: stride, w: 4, h: 4)
      }
    case Vc1Tt.t8x4:
      let scan = interlacedScan ? Vc1Tables.interlaced8x4 : (seq.isAdvanced ? Vc1Tables.advanced8x4 : Vc1Tables.simple8x4)
      for j in 0..<2 where subPattern & (2 >> j) == 0 {
        pattern |= j == 0 ? 3 : 12
        let off = j * 32
        guard let used = readCoefficients(scan: scan, count: 32, offset: off) else { return nil }
        let d = dst + j * 4 * stride
        addResidual(block + off, loneDc: used == 1, to: d, stride: stride, w: 8, h: 4)
      }
    default: // 4x8
      let scan = interlacedScan ? Vc1Tables.interlaced4x8 : (seq.isAdvanced ? Vc1Tables.advanced4x8 : Vc1Tables.simple4x8)
      for j in 0..<2 where subPattern & (2 >> j) == 0 {
        pattern |= j == 0 ? 5 : 10
        let off = j * 4
        guard let used = readCoefficients(scan: scan, count: 32, offset: off) else { return nil }
        let d = dst + j * 4
        addResidual(block + off, loneDc: used == 1, to: d, stride: stride, w: 4, h: 8)
      }
    }
    return (pattern, tt)
  }
}
