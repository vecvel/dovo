// OWNER: NAT-06
//
// VC-1 picture layer (SMPTE 421M 7.1 and 9.1): the Simple/Main and Advanced picture headers, the
// field picture headers of interlaced streams, VOPDQUANT, and bitplane coding (8.7).

import Foundation

extension Vc1Context {
  private static let pmode: [[Vc1MvMode]] = [
    [.halfPelBilinear, .oneMv, .halfPel, .intensity, .mixed],
    [.oneMv, .mixed, .halfPel, .intensity, .halfPelBilinear],
  ]
  private static let pmode2: [[Vc1MvMode]] = [
    [.halfPelBilinear, .oneMv, .halfPel, .mixed],
    [.oneMv, .mixed, .halfPel, .halfPelBilinear],
  ]

  // MARK: Bitplanes

  /// Decodes a bitplane for the current picture's macroblocks into [plane] (stride mbWidth).
  /// Returns true when it is coded raw (one bit per macroblock in the macroblock layer).
  func decodeBitplane(_ plane: Vc1Array<UInt8>) -> Bool {
    let width = mbWidth, height = mbHeight, stride = mbWidth
    let data = plane.pointer
    let invert = bits.bit()
    let imode = bits.vlc(codes.imode)
    switch imode {
    case 0: // raw
      return true
    case 1, 2: // norm-2, diff-2
      var p = 0
      var y = 0, offset = 0
      @inline(__always) func put(_ v: Int) {
        data[(p / width) * stride + p % width] = UInt8(v)
        p += 1
      }
      if (width * height) & 1 == 1 { put(bits.bit()); y = 1; offset = 1 }
      _ = offset
      while y < width * height {
        let code = bits.vlc(codes.norm2)
        put(code & 1)
        put(code >> 1)
        y += 2
      }
    case 3, 4: // norm-6, diff-6
      if height % 3 == 0 && width % 3 != 0 {
        // 2x3 tiles.
        var y = 0
        while y < height {
          var x = width & 1
          while x < width {
            let code = bits.vlc(codes.norm6)
            let r = data + y * stride + x
            r[0] = UInt8(code & 1); r[1] = UInt8((code >> 1) & 1)
            r[stride] = UInt8((code >> 2) & 1); r[stride + 1] = UInt8((code >> 3) & 1)
            r[2 * stride] = UInt8((code >> 4) & 1); r[2 * stride + 1] = UInt8((code >> 5) & 1)
            x += 2
          }
          y += 3
        }
        if width & 1 == 1 { decodeColSkip(data, width: 1, height: height, stride: stride) }
      } else {
        // 3x2 tiles.
        var y = height & 1
        while y < height {
          var x = width % 3
          while x < width {
            let code = bits.vlc(codes.norm6)
            let r = data + y * stride + x
            r[0] = UInt8(code & 1); r[1] = UInt8((code >> 1) & 1); r[2] = UInt8((code >> 2) & 1)
            r[stride] = UInt8((code >> 3) & 1); r[stride + 1] = UInt8((code >> 4) & 1)
            r[stride + 2] = UInt8((code >> 5) & 1)
            x += 3
          }
          y += 2
        }
        let x = width % 3
        if x > 0 { decodeColSkip(data, width: x, height: height, stride: stride) }
        if height & 1 == 1 { decodeRowSkip(data + x, width: width - x, height: 1, stride: stride) }
      }
    case 5:
      decodeRowSkip(data, width: width, height: height, stride: stride)
    case 6:
      decodeColSkip(data, width: width, height: height, stride: stride)
    default:
      return true
    }
    if imode == 2 || imode == 4 {
      // Differential: predict from the left / above.
      let inv = UInt8(invert)
      data[0] ^= inv
      for x in 1..<max(width, 1) { data[x] ^= data[x - 1] }
      for y in 1..<max(height, 1) {
        let r = data + y * stride
        r[0] ^= r[-stride]
        for x in 1..<max(width, 1) {
          if r[x - 1] != r[x - stride] { r[x] ^= inv } else { r[x] ^= r[x - 1] }
        }
      }
    } else if invert == 1 {
      for y in 0..<height { for x in 0..<width { data[y * stride + x] ^= 1 } }
    }
    return false
  }

  private func decodeRowSkip(_ plane: UnsafeMutablePointer<UInt8>, width: Int, height: Int, stride: Int) {
    for y in 0..<height {
      let r = plane + y * stride
      if bits.bit() == 0 {
        for x in 0..<width { r[x] = 0 }
      } else {
        for x in 0..<width { r[x] = UInt8(bits.bit()) }
      }
    }
  }

  private func decodeColSkip(_ plane: UnsafeMutablePointer<UInt8>, width: Int, height: Int, stride: Int) {
    for x in 0..<width {
      if bits.bit() == 0 {
        for y in 0..<height { plane[y * stride + x] = 0 }
      } else {
        for y in 0..<height { plane[y * stride + x] = UInt8(bits.bit()) }
      }
    }
  }

  // MARK: Shared pieces

  private func readQuantizer() -> Bool {
    pqindex = bits.read(5)
    guard pqindex > 0 else { return false }
    pq = Vc1Tables.pquant[seq.quantizerMode == 0 ? 0 : 1][pqindex]
    halfpq = pqindex < 9 ? bits.bit() : 0
    switch seq.quantizerMode {
    case 0: pquantizer = pqindex < 9 ? 1 : 0
    case 2: pquantizer = 0
    case 1: pquantizer = bits.bit()
    default: pquantizer = 1
    }
    dquantfrm = false
    return true
  }

  /// VOPDQUANT (7.1.1.31).
  private func readVopDquant() {
    if seq.dquant != 2 {
      dquantfrm = bits.flag()
      guard dquantfrm else { return }
      dqprofile = bits.read(2)
      switch dqprofile {
      case 1, 2: // double edges, single edge
        dqsbedge = bits.read(2)
      case 3: // all macroblocks
        dqbilevel = bits.flag()
        if !dqbilevel { halfpq = 0; return }
      default:
        break
      }
    } else {
      dquantfrm = true
      dqprofile = 0 // all four edges
    }
    let diff = bits.read(3)
    altpq = diff == 7 ? bits.read(5) : pq + diff + 1
  }

  private func setMvRange() {
    kx = mvrange + 9 + (mvrange >> 1)
    ky = mvrange + 8
    rangeX = 1 << (kx - 1)
    rangeY = 1 << (ky - 1)
  }

  private func setTtIndex() {
    ttIndex = pq < 5 ? 0 : (pq < 13 ? 1 : 2)
  }

  private func readTransformType() {
    if seq.vsTransform {
      ttmbf = bits.flag()
      ttfrm = ttmbf ? Vc1Tt.fromTtfrm[bits.read(2)] : Vc1Tt.t8x8
    } else {
      ttmbf = true
      ttfrm = Vc1Tt.t8x8
    }
  }

  private func setMotionPrecision(_ mode: Vc1MvMode) {
    quarterSample = mode != .halfPel && mode != .halfPelBilinear
    mspel = mode != .halfPelBilinear
  }

  private func readBfraction() -> Bool {
    let index = bits.vlc(codes.bfraction)
    guard index >= 0, index < Vc1Tables.bfraction.count, Vc1Tables.bfraction[index] >= 0 else { return false }
    bfraction = Vc1Tables.bfraction[index]
    return true
  }

  private func selectCodingSets() {
    let intra = pictType == .i || isBI
    let y = intra ? yAcTable : cAcTable
    switch y {
    case 0: codingSet = pqindex <= 8 ? 6 : 2
    case 1: codingSet = 0
    default: codingSet = 4
    }
    switch cAcTable {
    case 0: codingSet2 = pqindex <= 8 ? 7 : 3
    case 1: codingSet2 = 1
    default: codingSet2 = 5
    }
  }

  /// Records LUMSCALE/LUMSHIFT for both fields of the forward reference (progressive and
  /// interlaced frame P pictures).
  private func compensateForward(scale: Int, shift: Int) {
    for parity in 0..<2 {
      pendingIntensity.append(Vc1IntensityOp(target: .forward, parity: parity, scale: scale, shift: shift))
    }
  }

  // MARK: Simple / Main

  /// Parses a Simple/Main picture header. False for streams this decoder can't take.
  func parseSimpleMainHeader() -> Bool {
    fcm = .progressive
    secondField = false
    curFieldType = 0
    mbHeight = (height + 15) >> 4
    isBI = false
    if seq.finterpFlag { bits.skip(1) } // INTERPFRM
    bits.skip(2) // FRMCNT
    rangeredfrm = seq.rangeRed ? bits.flag() : false
    if bits.flag() {
      pictType = .p
    } else if seq.maxBFrames > 0 && !bits.flag() {
      pictType = .b
    } else {
      pictType = .i
    }
    if pictType == .b {
      guard readBfraction() else { return false }
      if bfraction == 0 { pictType = .i; isBI = true }
    }
    if pictType == .i { bits.skip(7) } // BF (buffer fullness)
    pendingIntensity.removeAll()
    if pictType == .i { rnd = 1 }
    if pictType == .p { rnd ^= 1 }
    guard readQuantizer() else { return false }
    if seq.extendedMv { mvrange = bits.unary(stop: 0, limit: 3) } else { mvrange = 0 }
    setMvRange()
    if seq.multires && pictType != .b && !isBI {
      // RESPIC (7.1.1.10): I pictures set the coded size, P pictures repeat it.
      respic = bits.read(2)
      if pictType == .i {
        let size = multiresSize(respic)
        configure(width: size.width, height: size.height)
        mbHeight = (height + 15) >> 4
        multiresScale = respic
      }
    }
    // X8 intra coding of I and BI pictures (sequence flag RES_X8).
    x8Picture = seq.resX8 && pictType == .i ? bits.flag() : false
    switch pictType {
    case .p:
      setTtIndex()
      let lowquant = pq > 12 ? 0 : 1
      mvMode = Self.pmode[lowquant][bits.unary(stop: 1, limit: 4)]
      if mvMode == .intensity {
        mvMode2 = Self.pmode2[lowquant][bits.unary(stop: 1, limit: 3)]
        let scale = bits.read(6), shift = bits.read(6)
        compensateForward(scale: scale, shift: shift)
      }
      setMotionPrecision(mvMode == .intensity ? mvMode2 : mvMode)
      if mvMode == .mixed || (mvMode == .intensity && mvMode2 == .mixed) {
        rawMvType = decodeBitplane(planeMvType)
      } else {
        rawMvType = false
        planeMvType.clear()
      }
      rawSkip = decodeBitplane(planeSkip)
      mvTableIndex = bits.read(2)
      cbpVlc = codes.pCbp[bits.read(2)]
      if seq.dquant != 0 { readVopDquant() }
      readTransformType()
    case .b:
      setTtIndex()
      mvMode = bits.flag() ? .oneMv : .halfPelBilinear
      quarterSample = mvMode == .oneMv
      mspel = quarterSample
      rawDirect = decodeBitplane(planeDirect)
      rawSkip = decodeBitplane(planeSkip)
      mvTableIndex = bits.read(2)
      cbpVlc = codes.pCbp[bits.read(2)]
      if seq.dquant != 0 { readVopDquant() }
      readTransformType()
    default:
      break
    }
    if !x8Picture {
      cAcTable = bits.decode012()
      if pictType == .i { yAcTable = bits.decode012() }
      dcTable = bits.bit()
    }
    if isBI { pictType = .b }
    selectCodingSets()
    return true
  }

  /// The coded size of a Simple/Main multiresolution picture with RESPIC [respic] (Figure 33):
  /// each halved dimension rounded up to whole macroblocks.
  func multiresSize(_ respic: Int) -> (width: Int, height: Int) {
    var x = 16 * ((seq.codedWidth + 15) / 16), y = 16 * ((seq.codedHeight + 15) / 16)
    if respic & 1 != 0 { x = (x / 2 + 15) & ~15 }
    if respic & 2 != 0 { y = (y / 2 + 15) & ~15 }
    return (x, y)
  }

  // MARK: Advanced

  /// Parses an Advanced profile picture header; [second] for the header of a second field
  /// (which starts at PQINDEX). False for an invalid or unsupported header.
  func parseAdvancedHeader(second: Bool) -> Bool {
    numref = 0
    skippedPicture = false
    if second {
      guard fcm == .field else { return false }
      secondField = true
      setSecondFieldType()
      return parseCommon()
    }
    secondField = false
    guard parseFrameLayer() else { return false }
    if skippedPicture { return true }
    return parseCommon()
  }

  /// A picture header repeated in a slice header (PIC_HEADER_FLAG, 7.1.2): the frame header and,
  /// in a field picture, the header of the field the slice belongs to. It describes the picture
  /// already being decoded, so it changes nothing that was set up for it (intensity
  /// compensation, reference fields of the other field).
  func parseRepeatedHeader() -> Bool {
    let field = secondField, coding = fcm
    numref = 0
    guard parseFrameLayer(), !skippedPicture, fcm == coding else { return false }
    secondField = field
    if field { setSecondFieldType() }
    let ok = parseCommon()
    pendingIntensity.removeAll()
    return ok
  }

  private func setSecondFieldType() {
    if fptype & 4 != 0 {
      pictType = .b
      isBI = fptype & 1 != 0
    } else {
      pictType = fptype & 1 != 0 ? .p : .i
      isBI = false
    }
  }

  /// The frame-level part of an Advanced header: FCM through BFRACTION.
  private func parseFrameLayer() -> Bool {
    isBI = false
    if seq.interlace {
      fcm = Vc1FrameCoding(rawValue: bits.decode012()) ?? .progressive
    } else {
      fcm = .progressive
    }
    mbHeight = fcm == .field ? mbHeightFrame >> 1 : (height + 15) >> 4
    if fcm == .field {
      fptype = bits.read(3)
      if fptype & 4 != 0 { pictType = .b; isBI = fptype & 2 != 0 } else { pictType = fptype & 2 != 0 ? .p : .i }
    } else {
      switch bits.unary(stop: 0, limit: 4) {
      case 0: pictType = .p
      case 1: pictType = .b
      case 2: pictType = .i
      case 3: pictType = .b; isBI = true
      default: pictType = .p; skippedPicture = true
      }
    }
    if seq.tfcntrFlag { bits.skip(8) }
    tff = true
    rff = false
    rptfrm = 0
    if seq.broadcast {
      if !seq.interlace || seq.psf {
        rptfrm = bits.read(2)
      } else {
        tff = bits.flag()
        rff = bits.flag()
      }
    }
    if seq.panScanFlag, bits.flag() {
      // PS_PRESENT: one window per displayed field or frame (8.9.1); without it the most recent
      // windows stay in force (8.9.3).
      let count: Int
      if seq.interlace && !seq.psf {
        count = seq.broadcast ? 2 + (rff ? 1 : 0) : 2
      } else {
        count = seq.broadcast ? 1 + rptfrm : 1
      }
      panScan = (0..<count).map { _ in
        Vc1PanScanWindow(horizontalOffset: bits.read(18), verticalOffset: bits.read(18),
                         width: bits.read(14), height: bits.read(14))
      }
    }
    if skippedPicture { return true }
    rnd = Int32(bits.bit())
    if seq.interlace { bits.skip(1) } // UVSAMP
    if fcm == .field {
      if !seq.refDistFlag {
        refdist = 0
      } else if pictType != .b {
        refdist = bits.read(2)
        if refdist == 3 { refdist += bits.unary(stop: 0, limit: 14) }
        guard refdist <= 16 else { return false }
      }
      if pictType == .b {
        guard readBfraction() else { return false }
        frfd = (bfraction * refdist) >> 8
        brfd = max(refdist - frfd - 1, 0)
      }
    } else if fcm == .progressive {
      if seq.finterpFlag { bits.skip(1) }
      if pictType == .b && !isBI {
        guard readBfraction() else { return false }
        if bfraction == 0 { isBI = true }
      }
    }
    return true
  }

  /// The part of the header every field (or frame) carries, from PQINDEX on.
  private func parseCommon() -> Bool {
    pendingIntensity.removeAll()
    // The first field is the top one when TFF is set.
    curFieldType = fieldMode && tff == secondField ? 1 : 0
    guard readQuantizer() else { return false }
    if seq.postprocFlag { bits.skip(2) }
    let intra = pictType == .i || isBI
    if intra {
      if fcm == .frame { rawFieldTx = decodeBitplane(planeFieldTx) } else { rawFieldTx = false; planeFieldTx.clear() }
      rawAcPred = decodeBitplane(planeAcPred)
      condover = 0
      if seq.overlap && pq <= 8 {
        condover = bits.decode012()
        if condover == 2 { rawOverflags = decodeBitplane(planeOverflags) }
      }
    } else if pictType == .p {
      if fieldMode {
        numref = bits.bit()
        if numref == 0 {
          reffield = bits.bit()
          refFieldType[0] = reffield ^ (curFieldType == 0 ? 1 : 0)
        }
      }
      mvrange = seq.extendedMv ? bits.unary(stop: 0, limit: 3) : 0
      if seq.interlace {
        dmvrange = seq.extendedDmv ? bits.unary(stop: 0, limit: 3) : 0
        if fcm == .frame {
          fourMvSwitch = bits.flag()
          intcomp = bits.flag()
          if intcomp {
            let scale = bits.read(6), shift = bits.read(6)
            compensateForward(scale: scale, shift: shift)
          }
          rawSkip = decodeBitplane(planeSkip)
          let modeTable = bits.read(2)
          mbModeVlc = fourMvSwitch ? codes.frame4MvMode[modeTable] : codes.frameMvMode[modeTable]
          mvVlc = codes.oneRefMv[bits.read(2)]
          cbpVlc = codes.interlacedCbp[bits.read(3)]
          twoMvVlc = codes.twoMvPattern[bits.read(2)]
          if fourMvSwitch { fourMvVlc = codes.fourMvPattern[bits.read(2)] }
          quarterSample = true
          mspel = true
        }
      }
      setMvRange()
      setTtIndex()
      if fcm != .frame {
        let lowquant = pq > 12 ? 0 : 1
        mvMode = Self.pmode[lowquant][bits.unary(stop: 1, limit: 4)]
        if mvMode == .intensity {
          mvMode2 = Self.pmode2[lowquant][bits.unary(stop: 1, limit: 3)]
          // INTCOMPFIELD: bit 0 the top reference field (LUMSCALE1/LUMSHIFT1), bit 1 the bottom one
          // (the second pair when both are compensated, else the first).
          let fields = fieldMode ? bits.decode210() ^ 3 : 3
          var s1 = 32, h1 = 0, s2 = 32, h2 = 0
          if fields & 1 != 0 { s1 = bits.read(6); h1 = bits.read(6) }
          if fields & 2 != 0 && fieldMode { s2 = bits.read(6); h2 = bits.read(6) }
          else if !fieldMode { s2 = s1; h2 = h1 }
          if !fieldMode {
            compensateForward(scale: s1, shift: h1)
          } else {
            for parity in 0..<2 where fields & (1 << parity) != 0 {
              // In a second field the opposite-parity reference is this frame's first field.
              let target: Vc1IntensityOp.Target = secondField && parity != curFieldType ? .currentFrame : .forward
              pendingIntensity.append(Vc1IntensityOp(target: target, parity: parity,
                                                     scale: parity == 0 ? s1 : s2, shift: parity == 0 ? h1 : h2))
            }
          }
        }
        setMotionPrecision(mvMode == .intensity ? mvMode2 : mvMode)
      }
      let mixed = mvMode == .mixed || (mvMode == .intensity && mvMode2 == .mixed)
      if fieldMode {
        let modeTable = bits.read(3)
        let mvTable = bits.read(2 + numref)
        mvVlc = numref == 0 ? codes.oneRefMv[mvTable] : codes.twoRefMv[mvTable]
        cbpVlc = codes.interlacedCbp[bits.read(3)]
        if mixed {
          fourMvVlc = codes.fourMvPattern[bits.read(2)]
          mbModeVlc = codes.fieldMixedMode[modeTable]
        } else {
          mbModeVlc = codes.field1MvMode[modeTable]
        }
      } else if fcm == .progressive {
        if mixed { rawMvType = decodeBitplane(planeMvType) } else { rawMvType = false; planeMvType.clear() }
        rawSkip = decodeBitplane(planeSkip)
        mvTableIndex = bits.read(2)
        cbpVlc = codes.pCbp[bits.read(2)]
      }
      if seq.dquant != 0 { readVopDquant() }
      readTransformType()
    } else { // B
      if fcm == .frame {
        guard readBfraction(), bfraction != 0 else { return false }
      }
      mvrange = seq.extendedMv ? bits.unary(stop: 0, limit: 3) : 0
      setMvRange()
      setTtIndex()
      if fieldMode {
        dmvrange = seq.extendedDmv ? bits.unary(stop: 0, limit: 3) : 0
        let lowquant = pq > 12 ? 0 : 1
        mvMode = Self.pmode2[lowquant][bits.unary(stop: 1, limit: 3)]
        quarterSample = mvMode == .oneMv || mvMode == .mixed
        mspel = mvMode != .halfPelBilinear
        rawForward = decodeBitplane(planeForward)
        let modeTable = bits.read(3)
        mbModeVlc = mvMode == .mixed ? codes.fieldMixedMode[modeTable] : codes.field1MvMode[modeTable]
        mvVlc = codes.twoRefMv[bits.read(3)]
        cbpVlc = codes.interlacedCbp[bits.read(3)]
        if mvMode == .mixed { fourMvVlc = codes.fourMvPattern[bits.read(2)] }
        numref = 1
      } else if fcm == .frame {
        dmvrange = seq.extendedDmv ? bits.unary(stop: 0, limit: 3) : 0
        bits.skip(1) // INTCOMP (always 0)
        intcomp = false
        mvMode = .oneMv
        fourMvSwitch = false
        quarterSample = true
        mspel = true
        rawDirect = decodeBitplane(planeDirect)
        rawSkip = decodeBitplane(planeSkip)
        mbModeVlc = codes.frameMvMode[bits.read(2)]
        mvVlc = codes.oneRefMv[bits.read(2)]
        cbpVlc = codes.interlacedCbp[bits.read(3)]
        twoMvVlc = codes.twoMvPattern[bits.read(2)]
        fourMvVlc = codes.fourMvPattern[bits.read(2)]
      } else {
        mvMode = bits.flag() ? .oneMv : .halfPelBilinear
        quarterSample = mvMode == .oneMv
        mspel = quarterSample
        rawDirect = decodeBitplane(planeDirect)
        rawSkip = decodeBitplane(planeSkip)
        mvTableIndex = bits.read(2)
        cbpVlc = codes.pCbp[bits.read(2)]
      }
      if seq.dquant != 0 { readVopDquant() }
      readTransformType()
    }
    cAcTable = bits.decode012()
    if intra {
      yAcTable = bits.decode012()
    } else if fcm != .progressive && !quarterSample {
      rangeX <<= 1
      rangeY <<= 1
    }
    dcTable = bits.bit()
    if intra && seq.dquant != 0 { readVopDquant() }
    if isBI { pictType = .b }
    selectCodingSets()
    return true
  }
}
