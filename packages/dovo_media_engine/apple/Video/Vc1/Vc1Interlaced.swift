// OWNER: NAT-06
//
// VC-1 Advanced profile interlaced macroblocks: field pictures (SMPTE 421M 10.x: one or two
// reference fields, 1MV/4MV, forward/backward/direct/interpolated B fields) and interlaced frame
// pictures (9.x: frame or field vectors, 2MV-field and 4MV-field modes, FIELDTX residuals).

import Foundation

extension Vc1Context {
  // MARK: Shared

  private func readInterlacedCbp() -> Int? {
    guard let vlc = cbpVlc else { return nil }
    let s = bits.vlc(vlc)
    return s >= 0 ? s + 1 : nil
  }

  /// Decodes the coded inter blocks of the current macroblock and records the loop filter data.
  private func decodeInterResidual(cbp: Int, quant: Vc1Quant, fieldTx: Bool = false) -> Bool {
    var ttmb = ttfrm
    if !ttmbf && cbp != 0 { ttmb = bits.vlc(codes.ttmb[ttIndex]); guard ttmb >= 0 else { return false } }
    var firstBlock = true
    var blockCbp: UInt32 = 0, blockTt: UInt32 = 0
    for n in 0..<6 where (cbp >> (5 - n)) & 1 != 0 {
      let (dst, stride) = interDestination(n, fieldTx: fieldTx && n < 4)
      guard let r = decodeInterBlock(blocks + n * 64, n: n, quant: quant, ttmb: ttmb, firstBlock: firstBlock,
                                     dst: dst, stride: stride) else { return false }
      blockCbp |= UInt32(r.pattern) << (4 * n)
      blockTt |= UInt32(r.tt) << (4 * n)
      if !ttmbf && ttmb < 8 { ttmb = -1 }
      firstBlock = false
    }
    let mbi = mbIndex(mbX, mbY)
    cbpBits[mbi] = blockCbp
    ttBits[mbi] = blockTt
    return true
  }

  /// An intra macroblock of an interlaced picture (field or frame).
  private func decodeInterlacedIntra(hasCoeffsBit: Bool?, fieldTxBit: Bool) -> Bool {
    let mbi = mbIndex(mbX, mbY)
    mbIntra = true
    var ft = false
    if fieldTxBit { ft = bits.flag() }
    var cbp = 0
    let quant: Vc1Quant
    if fieldMode {
      // Field pictures: MQUANT, ACPRED, then CBPCY.
      quant = macroblockQuant()
      acPred = bits.flag()
      if hasCoeffsBit == true { guard let c = readInterlacedCbp() else { return false }; cbp = c }
    } else {
      // Interlaced frames: FIELDTX, coefficients flag, CBPCY, ACPRED, MQUANT.
      if hasCoeffsBit ?? bits.flag() { guard let c = readInterlacedCbp() else { return false }; cbp = c }
      acPred = bits.flag()
      quant = macroblockQuant()
    }
    qscale[mbi] = UInt8(quant.value)
    fieldTx[mbi] = ft ? 1 : 0
    mbIntraBits[mbi] = 0x3F
    cbpBits[mbi] = 0xFFFFFF
    ttBits[mbi] = 0
    overlapMb[mbi] = (seq.overlap && pq >= 9 && pictType == .p) ? 1 : 0
    for n in 0..<4 { blkIntra[blockIndex(mbX, mbY, n)] = 1 }
    if fcm == .frame { predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 1, dir: 0) }
    else { predictMv(n: 0, dmvX: 0, dmvY: 0, oneMv: true, predFlag: 0, dir: 0) }
    storeDirect(.zero, intra: true)
    return decodeIntraBlocks(cbp: cbp, quant: quant, simpleIntra: false, predictCbp: false, fieldTx: ft,
                             toPlane: pictType == .p)
  }

  // MARK: Field pictures

  func decodePMbField() -> Bool {
    let mbi = mbIndex(mbX, mbY)
    clearDc()
    guard let modeVlc = mbModeVlc else { return false }
    let mode = bits.vlc(modeVlc)
    guard mode >= 0 else { return false }
    if mode <= 1 { return decodeInterlacedIntra(hasCoeffsBit: mode & 1 != 0, fieldTxBit: false) }
    mbIntra = false
    markInterBlocks()
    mbIntraBits[mbi] = 0
    overlapMb[mbi] = 0
    var coeffs: Bool
    if mode <= 5 {
      var d = (dx: 0, dy: 0, predFlag: 0)
      if mode & 1 != 0 { d = readMvDataInterlaced() }
      predictMv(n: 0, dmvX: d.dx, dmvY: d.dy, oneMv: true, predFlag: d.predFlag, dir: 0)
      mcOneMv(dir: 0)
      coeffs = mode & 2 == 0
      storeDirect([Int(curMv[0][0].x), Int(curMv[0][0].y)], intra: false,
                  opposite: mvField[0][blockIndex(mbX, mbY, 0)] != 0)
    } else {
      guard let fv = fourMvVlc else { return false }
      let pattern = bits.vlc(fv)
      for n in 0..<4 {
        var d = (dx: 0, dy: 0, predFlag: 0)
        if pattern & (8 >> n) != 0 { d = readMvDataInterlaced() }
        predictMv(n: n, dmvX: d.dx, dmvY: d.dy, oneMv: false, predFlag: d.predFlag, dir: 0)
        mcFourMvLuma(n: n, dir: 0)
      }
      mcFourMvChroma(dir: 0, intra: [false, false, false, false])
      let dom = dominantLumaMv(dir: 0)
      storeDirect([dom.0, dom.1], intra: false, opposite: dom.2 > 2)
      coeffs = mode & 1 != 0
    }
    var cbp = 0
    if coeffs { guard let c = readInterlacedCbp() else { return false }; cbp = c }
    let quant = cbp != 0 ? macroblockQuant() : Vc1Quant(value: pq, explicit: false)
    qscale[mbi] = UInt8(quant.value)
    return decodeInterResidual(cbp: cbp, quant: quant)
  }

  func decodeBMbField() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    clearDc()
    guard let modeVlc = mbModeVlc else { return false }
    let mode = bits.vlc(modeVlc)
    guard mode >= 0 else { return false }
    if mode <= 1 { return decodeInterlacedIntra(hasCoeffsBit: mode & 1 != 0, fieldTxBit: false) }
    mbIntra = false
    markInterBlocks()
    mbIntraBits[mbi] = 0
    let forward = rawForward ? bits.flag() : planeForward[pi] != 0
    var dmvX = [0, 0], dmvY = [0, 0], predFlag = [0, 0]
    var coeffs: Bool
    if mode <= 5 {
      var interpMvp = false
      if forward {
        bmvType = .forward
      } else {
        switch bits.decode012() {
        case 0: bmvType = .backward
        case 1: bmvType = .direct
        default: bmvType = .interpolated; interpMvp = bits.flag()
        }
      }
      if bmvType != .direct && mode & 1 != 0 {
        let k = bmvType == .backward ? 1 : 0
        let d = readMvDataInterlaced()
        dmvX[k] = d.dx; dmvY[k] = d.dy; predFlag[k] = d.predFlag
      }
      if interpMvp {
        let d = readMvDataInterlaced()
        dmvX[1] = d.dx; dmvY[1] = d.dy; predFlag[1] = d.predFlag
      }
      if bmvType == .direct { dmvX = [0, 0]; dmvY = [0, 0]; predFlag = [0, 0] }
      predictBMvField(n: 0, dmvX: dmvX, dmvY: dmvY, oneMv: true, predFlag: predFlag)
      if bmvType == .direct || bmvType == .interpolated {
        mcOneMv(dir: 0)
        mcOneMv(dir: 1, avg: true)
      } else {
        mcOneMv(dir: bmvType == .backward ? 1 : 0)
      }
      coeffs = mode & 2 == 0
    } else {
      if forward { bmvType = .forward } else { bmvType = .backward }
      guard let fv = fourMvVlc else { return false }
      let pattern = bits.vlc(fv)
      let dir = bmvType == .backward ? 1 : 0
      for n in 0..<4 {
        dmvX = [0, 0]; dmvY = [0, 0]; predFlag = [0, 0]
        if pattern & (8 >> n) != 0 {
          let d = readMvDataInterlaced()
          dmvX[dir] = d.dx; dmvY[dir] = d.dy; predFlag[dir] = d.predFlag
        }
        predictBMvField(n: n, dmvX: dmvX, dmvY: dmvY, oneMv: false, predFlag: predFlag)
        mcFourMvLuma(n: n, dir: dir)
      }
      mcFourMvChroma(dir: dir, intra: [false, false, false, false])
      coeffs = mode & 1 != 0
    }
    var cbp = 0
    if coeffs { guard let c = readInterlacedCbp() else { return false }; cbp = c }
    let quant = cbp != 0 ? macroblockQuant() : Vc1Quant(value: pq, explicit: false)
    qscale[mbi] = UInt8(quant.value)
    return decodeInterResidual(cbp: cbp, quant: quant)
  }

  // MARK: Interlaced frame pictures

  private func setFieldMv(_ on: Bool) {
    for n in 0..<4 { blkFieldMv[blockIndex(mbX, mbY, n)] = on ? 1 : 0 }
  }

  func decodePMbFrame() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    clearDc()
    let skipped = rawSkip ? bits.flag() : planeSkip[pi] != 0
    if skipped {
      mbIntra = false
      markInterBlocks()
      mbIntraBits[mbi] = 0
      qscale[mbi] = 0
      setFieldMv(false)
      fieldTx[mbi] = 0
      predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 1, dir: 0)
      mcOneMv(dir: 0)
      storeDirect([Int(curMv[0][0].x), Int(curMv[0][0].y)], intra: false)
      cbpBits[mbi] = 0
      ttBits[mbi] = 0
      return true
    }
    guard let modeVlc = mbModeVlc else { return false }
    let symbol = bits.vlc(modeVlc)
    let table = Vc1Tables.frameMbModes[fourMvSwitch ? 1 : 0]
    guard symbol >= 0, symbol < table.count else { return false }
    let mode = table[symbol]
    switch mode.type {
    case .fourMvField, .twoMvField: setFieldMv(true)
    default: setFieldMv(false)
    }
    if mode.type == .intra { return decodeInterlacedIntra(hasCoeffsBit: nil, fieldTxBit: true) }
    mbIntra = false
    markInterBlocks()
    mbIntraBits[mbi] = 0
    overlapMb[mbi] = 0
    var cbp = 0
    if mode.cbp { guard let c = readInterlacedCbp() else { return false }; cbp = c }
    var twoMvPattern = 0, fourMvPattern = 0
    if mode.type == .twoMvField { twoMvPattern = bits.vlc(twoMvVlc!) }
    else if mode.type == .fourMv || mode.type == .fourMvField { fourMvPattern = bits.vlc(fourMvVlc!) }
    fieldTx[mbi] = mode.fieldTx ? 1 : 0
    switch mode.type {
    case .fourMv, .fourMvField:
      for n in 0..<4 {
        var d = (dx: 0, dy: 0, predFlag: 0)
        if fourMvPattern & (8 >> n) != 0 { d = readMvDataInterlaced() }
        predictMvFrame(n: n, dmvX: d.dx, dmvY: d.dy, mvn: 4, dir: 0)
        mcFourMvLuma(n: n, dir: 0)
      }
      mcChromaFour(dir: 0, dir2: 0)
    case .twoMvField:
      for half in 0..<2 {
        var d = (dx: 0, dy: 0, predFlag: 0)
        if twoMvPattern & (2 >> half) != 0 { d = readMvDataInterlaced() }
        predictMvFrame(n: half * 2, dmvX: d.dx, dmvY: d.dy, mvn: 2, dir: 0)
        mcFourMvLuma(n: half * 2, dir: 0)
        mcFourMvLuma(n: half * 2 + 1, dir: 0)
      }
      mcChromaFour(dir: 0, dir2: 0)
    default:
      var d = (dx: 0, dy: 0, predFlag: 0)
      if mode.mv { d = readMvDataInterlaced() }
      predictMvFrame(n: 0, dmvX: d.dx, dmvY: d.dy, mvn: 1, dir: 0)
      mcOneMv(dir: 0)
    }
    storeDirect([Int(curMv[0][0].x), Int(curMv[0][0].y)], [Int(curMv[0][2].x), Int(curMv[0][2].y)], intra: false)
    let quant = cbp != 0 ? macroblockQuant() : Vc1Quant(value: pq, explicit: false)
    qscale[mbi] = UInt8(quant.value)
    return decodeInterResidual(cbp: cbp, quant: quant, fieldTx: mode.fieldTx)
  }

  /// The direction a one-vector forward or backward macroblock leaves unused gets the predictor a
  /// two-field macroblock would (the top field's, copied to the bottom field), and the macroblock
  /// counts as field-predicted for the neighbours that follow.
  private func predictUnusedDirection(_ dir: Int) {
    setFieldMv(true)
    let other = 1 - dir
    predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 2, dir: other)
    for n in 0..<2 {
      mv[other][blockIndex(mbX, mbY, n + 2)] = mv[other][blockIndex(mbX, mbY, n)]
      curMv[other][n + 2] = curMv[other][n]
    }
  }

  func decodeBMbFrame() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    clearDc()
    let skipped = rawSkip ? bits.flag() : planeSkip[pi] != 0
    var twoMv = false
    var symbol = 0
    let table = Vc1Tables.frameMbModes[0]
    if !skipped {
      guard let modeVlc = mbModeVlc else { return false }
      symbol = bits.vlc(modeVlc)
      guard symbol >= 0, symbol < table.count else { return false }
      twoMv = table[symbol].type == .twoMvField
      setFieldMv(twoMv)
      if table[symbol].type == .intra { return decodeInterlacedIntra(hasCoeffsBit: nil, fieldTxBit: true) }
    } else {
      setFieldMv(false)
    }
    mbIntra = false
    markInterBlocks()
    mbIntraBits[mbi] = 0
    let direct = rawDirect ? bits.flag() : planeDirect[pi] != 0
    var type: Vc1BType = .backward
    var mvSwitch = false
    if direct {
      let b0 = colocatedMv(block: 0), b2 = colocatedMv(block: twoMv ? 2 : 0)
      for d in 0..<2 {
        for n in 0..<4 {
          let src = n < 2 || !twoMv ? b0 : b2
          let v = SIMD2<Int>(vc1ScaleMv(src.x, bfraction, inverse: d == 1, quarterSample: quarterSample),
                             vc1ScaleMv(src.y, bfraction, inverse: d == 1, quarterSample: quarterSample))
          curMv[d][n] = [Int32(v.x), Int32(v.y)]
          mv[d][blockIndex(mbX, mbY, n)] = SIMD2<Int16>(v.x, v.y)
        }
      }
    } else {
      switch bits.decode012() {
      case 0: type = bfraction >= 128 ? .backward : .forward
      case 1: type = bfraction >= 128 ? .forward : .backward
      default: type = .interpolated
      }
      if twoMv && type != .interpolated { mvSwitch = bits.flag() }
    }
    if skipped {
      qscale[mbi] = 0
      fieldTx[mbi] = 0
      var dir = 0
      if !direct {
        if type == .interpolated {
          predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 1, dir: 0)
          predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 1, dir: 1)
        } else {
          dir = type == .backward ? 1 : 0
          predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 1, dir: dir)
          predictUnusedDirection(dir)
        }
      }
      mcOneMv(dir: dir)
      if direct || type == .interpolated { mcOneMv(dir: 1, avg: true) }
      cbpBits[mbi] = 0
      ttBits[mbi] = 0
      return true
    }
    let mode = table[symbol]
    var cbp = 0
    if mode.cbp { guard let c = readInterlacedCbp() else { return false }; cbp = c }
    var twoMvPattern = 0, fourMvPattern = 0
    if !direct {
      if type == .interpolated && twoMv { fourMvPattern = bits.vlc(fourMvVlc!) }
      else if type == .interpolated || twoMv { twoMvPattern = bits.vlc(twoMvVlc!) }
    }
    fieldTx[mbi] = mode.fieldTx ? 1 : 0
    func read(_ present: Bool) -> (Int, Int) {
      guard present else { return (0, 0) }
      let d = readMvDataInterlaced()
      return (d.dx, d.dy)
    }
    if direct {
      if twoMv {
        for n in 0..<4 { mcFourMvLuma(n: n, dir: 0); mcFourMvLuma(n: n, dir: 1, avg: true) }
        mcChromaFour(dir: 0, dir2: 0)
        mcChromaFour(dir: 1, dir2: 1, avg: true)
      } else {
        mcOneMv(dir: 0)
        mcOneMv(dir: 1, avg: true)
      }
    } else if twoMv && type == .interpolated {
      for i in 0..<4 {
        let dir = (i == 1 || i == 3) ? 1 : 0
        let (dx, dy) = read((fourMvPattern >> (3 - i)) & 1 != 0)
        let j = i > 1 ? 2 : 0
        predictMvFrame(n: j, dmvX: dx, dmvY: dy, mvn: 2, dir: dir)
        mcFourMvLuma(n: j, dir: dir, avg: dir == 1)
        mcFourMvLuma(n: j + 1, dir: dir, avg: dir == 1)
      }
      mcChromaFour(dir: 0, dir2: 0)
      mcChromaFour(dir: 1, dir2: 1, avg: true)
    } else if type == .interpolated {
      var (dx, dy) = read(twoMvPattern & 2 != 0)
      predictMvFrame(n: 0, dmvX: dx, dmvY: dy, mvn: 1, dir: 0)
      mcOneMv(dir: 0)
      (dx, dy) = read(twoMvPattern & 1 != 0)
      predictMvFrame(n: 0, dmvX: dx, dmvY: dy, mvn: 1, dir: 1)
      mcOneMv(dir: 1, avg: true)
    } else if twoMv {
      let dir = type == .backward ? 1 : 0
      let dir2 = mvSwitch ? 1 - dir : dir
      var (dx, dy) = read(twoMvPattern & 2 != 0)
      predictMvFrame(n: 0, dmvX: dx, dmvY: dy, mvn: 2, dir: dir)
      (dx, dy) = read(twoMvPattern & 1 != 0)
      predictMvFrame(n: 2, dmvX: dx, dmvY: dy, mvn: 2, dir: dir2)
      if mvSwitch {
        // Each direction keeps its one field vector for the whole macroblock (what neighbours
        // predict from).
        for n in 0..<2 {
          mv[dir][blockIndex(mbX, mbY, n + 2)] = mv[dir][blockIndex(mbX, mbY, n)]
          curMv[dir][n + 2] = curMv[dir][n]
          mv[dir2][blockIndex(mbX, mbY, n)] = mv[dir2][blockIndex(mbX, mbY, n + 2)]
          curMv[dir2][n] = curMv[dir2][n + 2]
        }
      } else {
        predictMvFrame(n: 0, dmvX: 0, dmvY: 0, mvn: 2, dir: 1 - dir)
        predictMvFrame(n: 2, dmvX: 0, dmvY: 0, mvn: 2, dir: 1 - dir)
      }
      mcFourMvLuma(n: 0, dir: dir); mcFourMvLuma(n: 1, dir: dir)
      mcFourMvLuma(n: 2, dir: dir2); mcFourMvLuma(n: 3, dir: dir2)
      mcChromaFour(dir: dir, dir2: dir2)
    } else {
      let dir = type == .backward ? 1 : 0
      let (dx, dy) = read(mode.mv)
      predictMvFrame(n: 0, dmvX: dx, dmvY: dy, mvn: 1, dir: dir)
      predictUnusedDirection(dir)
      mcOneMv(dir: dir)
    }
    let quant = cbp != 0 ? macroblockQuant() : Vc1Quant(value: pq, explicit: false)
    qscale[mbi] = UInt8(quant.value)
    return decodeInterResidual(cbp: cbp, quant: quant, fieldTx: mode.fieldTx)
  }
}
