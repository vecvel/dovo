// OWNER: NAT-06
//
// VC-1 progressive macroblock layer (SMPTE 421M 7.1.3, 8.1–8.4): I, P (1MV and 4MV, skipped,
// intra) and B (direct, forward, backward, interpolated) macroblocks, and the picture loops over
// a slice's rows. Intra blocks go to the 16-bit intra plane (smoothed and written by
// Vc1PostFilter), inter residuals straight onto the motion-compensated prediction.

import Foundation

extension Vc1Context {
  // MARK: Shared pieces

  /// Coded block prediction for luma block [n] (8.1.1.5): predicts, stores and returns the bit.
  func predictCoded(_ n: Int, bit: Int) -> Int {
    let xy = blockIndex(mbX, mbY, n)
    let a = Int(codedBlock[xy - 1]), b = Int(codedBlock[xy - 1 - b8Stride]), c = Int(codedBlock[xy - b8Stride])
    let v = bit ^ (b == c ? a : c)
    codedBlock[xy] = UInt8(v)
    return v
  }

  /// Whether the neighbours of block [n] above (A) and to the left (C) are intra.
  func intraNeighbours(_ n: Int) -> (a: Bool, c: Bool) {
    if n < 4 {
      let xy = blockIndex(mbX, mbY, n)
      let a = (n == 2 || n == 3 || !firstSliceLine) && blkIntra[xy - b8Stride] != 0
      let c = (n == 1 || n == 3 || mbX != 0) && blkIntra[xy - 1] != 0
      return (a, c)
    }
    let mbi = mbIndex(mbX, mbY)
    let bit = UInt8(1 << n)
    return (!firstSliceLine && mbIntraBits[mbi - mbStride] & bit != 0, mbX != 0 && mbIntraBits[mbi - 1] & bit != 0)
  }

  /// Stores an inverse-transformed intra block [n] into the intra plane (field-interleaved luma
  /// when [fieldTx]).
  func storeIntra(_ block: UnsafePointer<Int16>, n: Int, fieldTx: Bool = false) {
    let p = n < 4 ? 0 : n - 3
    let v = intraDestination(p)
    var dst: UnsafeMutablePointer<Int16>
    var stride = v.stride
    if p == 0 {
      dst = v.base + mbY * 16 * v.stride + mbX * 16 + (n & 1) * 8
      if fieldTx { dst += (n >> 1) * v.stride; stride *= 2 } else { dst += (n >> 1) * 8 * v.stride }
    } else {
      dst = v.base + mbY * 8 * v.stride + mbX * 8
    }
    for y in 0..<8 { (dst + y * stride).update(from: block + y * 8, count: 8) }
  }

  /// Writes an intra block of a B picture straight to the samples.
  func putIntraDirect(_ block: UnsafePointer<Int16>, n: Int, fieldTx: Bool = false) {
    let p = n < 4 ? 0 : n - 3
    let d = destination(p)
    var dst: UnsafeMutablePointer<UInt8>
    var stride = d.stride
    if p == 0 {
      dst = d.base + mbY * 16 * d.stride + mbX * 16 + (n & 1) * 8
      if fieldTx { dst += (n >> 1) * d.stride; stride *= 2 } else { dst += (n >> 1) * 8 * d.stride }
    } else {
      dst = d.base + mbY * 8 * d.stride + mbX * 8
    }
    Vc1Transform.put(block, blockStride: 8, to: dst, stride: stride, bias: 128)
  }

  /// The destination of inter block [n] of the current macroblock and its line step.
  func interDestination(_ n: Int, fieldTx: Bool = false) -> (UnsafeMutablePointer<UInt8>, Int) {
    if n >= 4 {
      let d = destination(n - 3)
      return (d.base + mbY * 8 * d.stride + mbX * 8, d.stride)
    }
    let d = destination(0)
    let base = d.base + mbY * 16 * d.stride + mbX * 16 + (n & 1) * 8
    if fieldTx { return (base + (n >> 1) * d.stride, d.stride * 2) }
    return (base + (n >> 1) * 8 * d.stride, d.stride)
  }

  /// Decodes the six intra blocks of the current macroblock. [toPlane] stores them for the
  /// post filter (I and P pictures); otherwise they are written at once (B pictures).
  func decodeIntraBlocks(cbp: Int, quant: Vc1Quant, simpleIntra: Bool, predictCbp: Bool,
                         fieldTx: Bool = false, toPlane: Bool = true) -> Bool {
    for n in 0..<6 {
      var coded = (cbp >> (5 - n)) & 1
      if predictCbp && n < 4 { coded = predictCoded(n, bit: coded) }
      let block = blocks + n * 64
      let avail = simpleIntra ? (a: true, c: true) : intraNeighbours(n)
      guard decodeIntraBlock(block, n: n, coded: coded != 0, quant: quant,
                             codingSet: n < 4 ? codingSet : codingSet2,
                             aAvail: avail.a, cAvail: avail.c, simpleIntra: simpleIntra) else { return false }
      Vc1Transform.inverse8x8(block)
      if n < 4 { blkIntra[blockIndex(mbX, mbY, n)] = 1 }
      if toPlane { storeIntra(block, n: n, fieldTx: fieldTx) } else { putIntraDirect(block, n: n, fieldTx: fieldTx) }
    }
    return true
  }

  /// Clears the DC predictors of the current macroblock (inter blocks predict nothing).
  func clearDc() {
    for n in 0..<4 { dcLuma[blockIndex(mbX, mbY, n)] = 0 }
    let mbi = mbIndex(mbX, mbY)
    dcCb[mbi] = 0
    dcCr[mbi] = 0
  }

  func markInterBlocks() {
    for n in 0..<4 { blkIntra[blockIndex(mbX, mbY, n)] = 0 }
  }

  // MARK: Picture loops

  /// Decodes macroblock rows [rowStart]..<[rowEnd] of the current picture (a slice).
  func decodeRows(_ rowStart: Int, _ rowEnd: Int) -> Bool {
    if rowStart < mbHeight { sliceTop[rowStart] = 1 }
    if rowStart > 0 {
      // Coded-block prediction does not cross slices.
      let r = (2 * rowStart) * b8Stride
      (codedBlock.pointer + r).update(repeating: 0, count: b8Stride)
    }
    for y in rowStart..<min(rowEnd, mbHeight) {
      mbY = y
      firstSliceLine = y == rowStart
      for x in 0..<mbWidth {
        mbX = x
        let ok: Bool
        if pictType == .i || isBI {
          ok = decodeIntraMb()
        } else if pictType == .p {
          switch fcm {
          case .progressive: ok = decodePMb()
          case .field: ok = decodePMbField()
          case .frame: ok = decodePMbFrame()
          }
        } else {
          switch fcm {
          case .progressive: ok = decodeBMb()
          case .field: ok = decodeBMbField()
          case .frame: ok = decodeBMbFrame()
          }
        }
        if !ok || bits.bitsLeft < -64 { return false }
      }
    }
    return true
  }

  // MARK: I macroblocks

  func decodeIntraMb() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    mbIntra = true
    var ft = false
    var quant = Vc1Quant(value: pq, explicit: false)
    var overflag = false
    if seq.isAdvanced {
      if fcm == .frame { ft = rawFieldTx ? bits.flag() : planeFieldTx[pi] != 0 }
      let cbp = bits.vlc(codes.intraCbp)
      guard cbp >= 0 else { return false }
      acPred = rawAcPred ? bits.flag() : planeAcPred[pi] != 0
      if condover == 2 { overflag = rawOverflags ? bits.flag() : planeOverflags[pi] != 0 }
      quant = macroblockQuant()
      qscale[mbi] = UInt8(quant.value)
      fieldTx[mbi] = ft ? 1 : 0
      overlapMb[mbi] = (seq.overlap && (pq >= 9 || condover == 1 || (condover == 2 && overflag))) ? 1 : 0
      mbIntraBits[mbi] = 0x3F
      cbpBits[mbi] = 0xFFFFFF
      ttBits[mbi] = 0
      return decodeIntraBlocks(cbp: cbp, quant: quant, simpleIntra: false, predictCbp: true, fieldTx: ft)
    }
    let cbp = bits.vlc(codes.intraCbp)
    guard cbp >= 0 else { return false }
    acPred = bits.flag()
    qscale[mbi] = UInt8(pq)
    overlapMb[mbi] = (seq.overlap && pq >= 9) ? 1 : 0
    mbIntraBits[mbi] = 0x3F
    cbpBits[mbi] = 0xFFFFFF
    ttBits[mbi] = 0
    return decodeIntraBlocks(cbp: cbp, quant: quant, simpleIntra: true, predictCbp: true)
  }

  // MARK: P macroblocks

  func decodePMb() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    let fourMv = rawMvType ? bits.flag() : planeMvType[pi] != 0
    let skipped = rawSkip ? bits.flag() : planeSkip[pi] != 0
    var blockCbp: UInt32 = 0, blockTt: UInt32 = 0, intraBits: UInt8 = 0
    var ttmb = ttfrm
    var firstBlock = true
    clearDc()
    overlapMb[mbi] = (seq.overlap && pq >= 9) ? 1 : 0
    if !fourMv {
      if skipped {
        mbIntra = false
        markInterBlocks()
        qscale[mbi] = 0
        predictMv(n: 0, dmvX: 0, dmvY: 0, oneMv: true, predFlag: 0, dir: 0)
        mcOneMv(dir: 0)
        storeDirect([Int(curMv[0][0].x), Int(curMv[0][0].y)], intra: false)
      } else {
        let d = readMvData()
        mbIntra = d.intra
        predictMv(n: 0, dmvX: d.dx, dmvY: d.dy, oneMv: true, predFlag: 0, dir: 0)
        var quant = Vc1Quant(value: pq, explicit: false)
        var cbp = 0
        if mbIntra && !d.coeffs {
          quant = macroblockQuant()
          acPred = bits.flag()
        } else if d.coeffs {
          if mbIntra { acPred = bits.flag() }
          cbp = bits.vlc(cbpVlc!)
          guard cbp >= 0 else { return false }
          quant = macroblockQuant()
        }
        qscale[mbi] = UInt8(quant.value)
        if !ttmbf && !mbIntra && d.coeffs { ttmb = bits.vlc(codes.ttmb[ttIndex]); guard ttmb >= 0 else { return false } }
        if mbIntra {
          markInterBlocks()
          for n in 0..<4 { blkIntra[blockIndex(mbX, mbY, n)] = 1 }
          mbIntraBits[mbi] = 0x3F
          guard decodeIntraBlocks(cbp: cbp, quant: quant, simpleIntra: false, predictCbp: false) else { return false }
          blockCbp = 0xFFFFFF
          intraBits = 0x3F
          storeDirect(.zero, intra: true)
        } else {
          markInterBlocks()
          mcOneMv(dir: 0)
          for n in 0..<6 where (cbp >> (5 - n)) & 1 != 0 {
            let (dst, stride) = interDestination(n)
            guard let r = decodeInterBlock(blocks + n * 64, n: n, quant: quant, ttmb: ttmb, firstBlock: firstBlock,
                                           dst: dst, stride: stride) else { return false }
            blockCbp |= UInt32(r.pattern) << (4 * n)
            blockTt |= UInt32(r.tt) << (4 * n)
            if !ttmbf && ttmb < 8 { ttmb = -1 }
            firstBlock = false
          }
          storeDirect([Int(curMv[0][0].x), Int(curMv[0][0].y)], intra: false)
        }
      }
    } else {
      if skipped {
        mbIntra = false
        markInterBlocks()
        qscale[mbi] = 0
        for n in 0..<4 {
          predictMv(n: n, dmvX: 0, dmvY: 0, oneMv: false, predFlag: 0, dir: 0)
          mcFourMvLuma(n: n, dir: 0)
        }
        let t = mcFourMvChroma(dir: 0, intra: [false, false, false, false])
        storeDirect(t ?? .zero, intra: t == nil)
      } else {
        let cbp = bits.vlc(cbpVlc!)
        guard cbp >= 0 else { return false }
        var isIntra = [Bool](repeating: false, count: 6)
        var isCoded = [Bool](repeating: false, count: 6)
        var intraCount = 0
        var codedInter = false
        for n in 0..<4 {
          var d = (dx: 0, dy: 0, coeffs: false, intra: false)
          mbIntra = false
          if (cbp >> (5 - n)) & 1 != 0 { d = readMvData() }
          mbIntra = d.intra
          blkIntra[blockIndex(mbX, mbY, n)] = 0
          predictMv(n: n, dmvX: d.dx, dmvY: d.dy, oneMv: false, predFlag: 0, dir: 0)
          if !mbIntra { mcFourMvLuma(n: n, dir: 0) }
          isIntra[n] = mbIntra
          isCoded[n] = d.coeffs
          if mbIntra { intraCount += 1 }
          blkIntra[blockIndex(mbX, mbY, n)] = mbIntra ? 1 : 0
          if !mbIntra && d.coeffs { codedInter = true }
        }
        for n in 4..<6 {
          isIntra[n] = intraCount >= 3
          isCoded[n] = (cbp >> (5 - n)) & 1 != 0
          if !isIntra[n] && isCoded[n] { codedInter = true }
        }
        let t = mcFourMvChroma(dir: 0, intra: Array(isIntra[0..<4]))
        storeDirect(t ?? .zero, intra: t == nil)
        for n in 0..<6 where isIntra[n] { intraBits |= UInt8(1 << n) }
        mbIntraBits[mbi] = intraBits
        if intraCount == 0 && !codedInter {
          qscale[mbi] = UInt8(pq)
        } else {
          let quant = macroblockQuant()
          qscale[mbi] = UInt8(quant.value)
          var intraPred = false
          for n in 0..<6 where isIntra[n] {
            let nb = intraNeighbours(n)
            if nb.a || nb.c { intraPred = true; break }
          }
          acPred = intraPred ? bits.flag() : false
          if !ttmbf && codedInter { ttmb = bits.vlc(codes.ttmb[ttIndex]); guard ttmb >= 0 else { return false } }
          for n in 0..<6 {
            mbIntra = isIntra[n]
            let block = blocks + n * 64
            if isIntra[n] {
              let avail = intraNeighbours(n)
              guard decodeIntraBlock(block, n: n, coded: isCoded[n], quant: quant,
                                     codingSet: n < 4 ? codingSet : codingSet2,
                                     aAvail: avail.a, cAvail: avail.c, simpleIntra: false) else { return false }
              Vc1Transform.inverse8x8(block)
              storeIntra(block, n: n)
              blockCbp |= 0xF << (4 * n)
            } else if isCoded[n] {
              let (dst, stride) = interDestination(n)
              guard let r = decodeInterBlock(block, n: n, quant: quant, ttmb: ttmb, firstBlock: firstBlock,
                                             dst: dst, stride: stride) else { return false }
              blockCbp |= UInt32(r.pattern) << (4 * n)
              blockTt |= UInt32(r.tt) << (4 * n)
              if !ttmbf && ttmb < 8 { ttmb = -1 }
              firstBlock = false
            }
          }
          mbIntra = false
        }
      }
    }
    if mbIntraBits[mbi] == 0 { mbIntraBits[mbi] = intraBits }
    cbpBits[mbi] = blockCbp
    ttBits[mbi] = blockTt
    return true
  }

  // MARK: B macroblocks

  /// Motion compensation of a progressive B macroblock.
  func mcB(direct: Bool, type: Vc1BType) {
    if direct || type == .interpolated {
      mcOneMv(dir: 0)
      mcOneMv(dir: 1, avg: true)
    } else {
      mcOneMv(dir: type == .backward ? 1 : 0)
    }
  }

  func decodeBMb() -> Bool {
    let mbi = mbIndex(mbX, mbY), pi = planeIndex(mbX, mbY)
    let direct = rawDirect ? bits.flag() : planeDirect[pi] != 0
    let skipped = rawSkip ? bits.flag() : planeSkip[pi] != 0
    var dmvX = [0, 0], dmvY = [0, 0]
    var type: Vc1BType = .backward
    var coeffs = false
    var ttmb = ttfrm
    var firstBlock = true
    mbIntra = false
    clearDc()
    markInterBlocks()
    qscale[mbi] = 0
    mbIntraBits[mbi] = 0
    if !direct {
      if !skipped {
        let d = readMvData()
        mbIntra = d.intra
        coeffs = d.coeffs
        dmvX = [d.dx, d.dx]
        dmvY = [d.dy, d.dy]
      }
      if skipped || !mbIntra {
        switch bits.decode012() {
        case 0: type = bfraction >= 128 ? .backward : .forward
        case 1: type = bfraction >= 128 ? .forward : .backward
        default: type = .interpolated; dmvX[0] = 0; dmvY[0] = 0
        }
      }
    }
    if skipped {
      if direct { type = .interpolated }
      predictBMv(dmvX: dmvX, dmvY: dmvY, direct: direct, type: type)
      mcB(direct: direct, type: type)
      return true
    }
    var cbp = 0
    var quant = Vc1Quant(value: pq, explicit: false)
    if direct {
      cbp = bits.vlc(cbpVlc!)
      guard cbp >= 0 else { return false }
      quant = macroblockQuant()
      qscale[mbi] = UInt8(quant.value)
      if !ttmbf { ttmb = bits.vlc(codes.ttmb[ttIndex]); guard ttmb >= 0 else { return false } }
      predictBMv(dmvX: [0, 0], dmvY: [0, 0], direct: true, type: type)
      mcB(direct: true, type: type)
    } else {
      if !coeffs && !mbIntra {
        predictBMv(dmvX: dmvX, dmvY: dmvY, direct: false, type: type)
        mcB(direct: false, type: type)
        return true
      }
      if mbIntra && !coeffs {
        quant = macroblockQuant()
        qscale[mbi] = UInt8(quant.value)
        acPred = bits.flag()
        predictBMv(dmvX: dmvX, dmvY: dmvY, direct: false, type: type)
      } else {
        if type == .interpolated {
          let d = readMvData()
          dmvX[0] = d.dx
          dmvY[0] = d.dy
          if !d.coeffs {
            predictBMv(dmvX: dmvX, dmvY: dmvY, direct: false, type: type)
            mcB(direct: false, type: type)
            return true
          }
        }
        predictBMv(dmvX: dmvX, dmvY: dmvY, direct: false, type: type)
        if !mbIntra { mcB(direct: false, type: type) }
        if mbIntra { acPred = bits.flag() }
        cbp = bits.vlc(cbpVlc!)
        guard cbp >= 0 else { return false }
        quant = macroblockQuant()
        qscale[mbi] = UInt8(quant.value)
        if !ttmbf && !mbIntra { ttmb = bits.vlc(codes.ttmb[ttIndex]); guard ttmb >= 0 else { return false } }
      }
    }
    if mbIntra {
      mbIntraBits[mbi] = 0x3F
      return decodeIntraBlocks(cbp: cbp, quant: quant, simpleIntra: false, predictCbp: false, toPlane: false)
    }
    for n in 0..<6 where (cbp >> (5 - n)) & 1 != 0 {
      let (dst, stride) = interDestination(n)
      guard decodeInterBlock(blocks + n * 64, n: n, quant: quant, ttmb: ttmb, firstBlock: firstBlock,
                             dst: dst, stride: stride) != nil else { return false }
      if !ttmbf && ttmb < 8 { ttmb = -1 }
      firstBlock = false
    }
    return true
  }
}
