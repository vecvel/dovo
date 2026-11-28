// OWNER: NAT-08
//
// Dovo's own Windows Media Video 7 and 8 decoder (FourCC WMV1 / WMV2), and the MS-MPEG-4 v1, v2 and
// v3 variants they grew from (MPG4, MP42, MP43 / DIV3 and their other FourCCs), for the software
// video path (docs/v1.2/player/NATIVE_ENGINE.md, step 5). All share the H.263 / MPEG-4 Part 2
// macroblock structure with their own codes, so they reuse that decoder's planes, half-sample
// prediction, transform and output:
//
// - Versions 1 and 2: H.263 macroblock syntax (version 2 with its own type and intra pattern codes),
//   DC sizes as MPEG-4's codes inverted, fixed coefficient tables, vectors with twice H.263's range;
//   version 1 predicts DC from the last block of the component only.
// - Pictures: I and P (no B); slices of whole macroblock rows; per-picture choice of the
//   coefficient, DC and motion vector tables, or per macroblock with the high-bitrate signal.
// - Intra: a coded block pattern predicted from its neighbours, DC prediction and AC prediction with
//   three scans, the "inter-intra" prediction of small low-bitrate version 7 streams.
// - Inter: one motion vector per macroblock from two vector tables; version 8 adds the top/left
//   vector choice, the quarter-sample "mspel" filter, the adaptive 8×4 / 4×8 block transform, skip
//   maps, four pattern tables, its own inverse DCT and the in-loop deblocking filter.
// - J-frames: version 8 key frames coded by the spatial predictor (WmvJFrame).
// - Coefficients: the three escape modes, the third with stream-defined level and run lengths.
//
// The formats are unpublished; the decoding follows the reference behaviour, and the code tables
// come from WmvTables (generated).

import CoreVideo
import Foundation

final class WmvDecoder: NativeVideoDecoder {
  enum Version: Int, Comparable {
    case mpeg4v1 = 1, mpeg4v2 = 2, mpeg4v3 = 3, wmv1 = 4, wmv2 = 5
    static func < (a: Version, b: Version) -> Bool { a.rawValue < b.rawValue }
  }

  /// The FourCCs of each version (the many names MPEG-4 v3 shipped under included).
  static let fourCCs: [String: Version] = [
    "MPG4": .mpeg4v1, "MP41": .mpeg4v1, "MP42": .mpeg4v2, "DIV2": .mpeg4v2,
    "MP43": .mpeg4v3, "DIV3": .mpeg4v3, "MPG3": .mpeg4v3, "DIV4": .mpeg4v3, "DIV5": .mpeg4v3, "DIV6": .mpeg4v3,
    "DVX3": .mpeg4v3, "AP41": .mpeg4v3, "COL0": .mpeg4v3, "COL1": .mpeg4v3,
    "WMV1": .wmv1, "WMV2": .wmv2, "GXVE": .wmv2,
  ]

  let version: Version
  let width: Int
  let height: Int
  private let durationNs: Int64?
  private let mbW: Int, mbH: Int, mbCount: Int

  private let buffer = M4vPacketBuffer()
  private var reference: M4vFrame
  private var work: M4vFrame
  private let pool: BiPlanarPicturePool?
  private var haveReference = false
  private let codes = WmvCodes.shared

  // Stream settings (version 8: the extra data; versions 3 and 7: picture headers).
  private var bitRate = 0
  private var flipflopRounding = false
  private var sliceHeight: Int
  private var mspelBit = false, loopFilter = false, abtFlag = false, jTypeBit = false
  private var topLeftMvFlag = false, perMbRlBit = false

  // The picture being decoded.
  private var isIntraPicture = true
  private var qscale = 1
  private var rlIndex = 0, rlChromaIndex = 0, dcIndex = 0, mvIndex = 0
  private var perMbRl = false
  private var useSkipCode = false
  private var interIntraPred = false
  private var noRounding = 0
  private var esc3Level = 0, esc3Run = 0
  /// Version 1: the last DC level of luma, Cb and Cr (its only DC prediction).
  private var lastDc = [128, 128, 128]
  private var mspel = false
  private var cbpTable = 3
  private var perMbAbt = false, abtType = 0, perBlockAbt = false
  private var hshift = 0
  private var pictureSerial: Int32 = 0

  // Per macroblock / block state.
  private var intraSerial: [Int32]
  private var skipped: [Bool]
  private var mvs: [SIMD2<Int32>]
  private var codedBlock: [UInt8]
  /// DC (16 per block: DC, first row 1…7, first column 1…7, unused): luma blocks then Cb then Cr.
  private var pred: [Int32]
  private let blocks = UnsafeMutablePointer<Int16>.allocate(capacity: 64 * 12)
  private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
  private var jFrame: WmvJFrame?
  /// Inter, intra, intra after top prediction and intra after left prediction scans.
  private let scans: [[UInt8]]

  /// A decoder for a track whose private data is a BITMAPINFOHEADER with one of the FourCCs.
  static func make(track: MediaTrack) -> NativeVideoDecoder? {
    guard let header = track.codecPrivate, header.count >= 40 else { return nil }
    guard let version = fourCCs[Bytes.fourCC(Bytes.u32le(header, 16)).uppercased()] else { return nil }
    let w = Int(Int32(bitPattern: Bytes.u32le(header, 4)))
    let h = abs(Int(Int32(bitPattern: Bytes.u32le(header, 8))))
    let extra = header.count > 40 ? header.subdata(in: (header.startIndex + 40)..<header.endIndex) : Data()
    return WmvDecoder(version: version, width: w > 0 ? w : track.width, height: h > 0 ? h : track.height, extra: extra,
                      durationNs: track.defaultDurationNs)
  }

  init?(version: Version, width: Int, height: Int, extra: Data, durationNs: Int64?) {
    guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
    self.version = version
    self.width = width
    self.height = height
    self.durationNs = durationNs
    mbW = (width + 15) / 16
    mbH = (height + 15) / 16
    mbCount = mbW * mbH
    sliceHeight = mbH
    reference = M4vFrame(width: mbW * 16, height: mbH * 16)
    work = M4vFrame(width: mbW * 16, height: mbH * 16)
    pool = BiPlanarPicturePool(width: width, height: height)
    intraSerial = [Int32](repeating: -1, count: mbCount)
    skipped = [Bool](repeating: false, count: mbCount)
    mvs = [SIMD2<Int32>](repeating: .zero, count: mbCount)
    codedBlock = [UInt8](repeating: 0, count: 4 * mbCount)
    pred = [Int32](repeating: 0, count: 6 * mbCount * 16)
    // Versions 1-3 scan as MPEG-4 Part 2 does; versions 7 and 8 have their own four scans.
    scans = version <= .mpeg4v3
      ? [M4vTables.zigzag, M4vTables.zigzag, M4vTables.alternateHorizontal, M4vTables.alternateVertical]
      : WmvCodes.shared.scan
    if version == .wmv2 {
      guard extra.count >= 4 else { return nil }
      var r = BitCursor([UInt8](extra.prefix(4)))
      r.skip(5)
      bitRate = r.read(11) * 1024
      mspelBit = r.flag()
      loopFilter = r.flag()
      abtFlag = r.flag()
      jTypeBit = r.flag()
      topLeftMvFlag = r.flag()
      perMbRlBit = r.flag()
      let code = r.read(3)
      guard code > 0 else { return nil }
      sliceHeight = max(1, mbH / code)
      jFrame = WmvJFrame(mbWidth: mbW, mbHeight: mbH)
    }
  }

  deinit {
    blocks.deallocate()
    scratch.deallocate()
  }

  func flush() -> [NativePicture] { [] }

  func reset() { haveReference = false }

  private func emit(_ frame: M4vFrame, _ ptsNs: Int64) -> [NativePicture] {
    guard let pixels = pool?.picture(from: frame) else { return [] }
    return [NativePicture(pixels: pixels, ptsNs: ptsNs, durationNs: durationNs)]
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    guard !packet.isEmpty else { return haveReference ? emit(reference, ptsNs) : [] }
    buffer.load(packet)
    var r = M4vBitReader(buffer)
    switch readHeader(&r) {
    case .invalid: return []
    case .repeatPicture: return haveReference ? emit(reference, ptsNs) : []
    case .picture: break
    }
    guard isIntraPicture || haveReference else { return [] }
    pictureSerial &+= 1
    let frame = work
    if isIntraPicture, version == .wmv2, let jFrame, jType {
      jFrame.decode(&r, frame: frame, qscale: qscale, loopFilter: loopFilter)
    } else {
      decodeMacroblocks(&r, into: frame)
    }
    if version == .mpeg4v3, isIntraPicture { readTrailingExtension(&r) }
    // Motion reads past the picture as if its edge samples repeated outwards from the macroblock
    // grid (the coded size), not from the display size: the samples decoded beyond the display
    // size stay part of the reference.
    frame.extendEdges(visibleWidth: mbW * 16, visibleHeight: mbH * 16)
    work = reference
    reference = frame
    haveReference = true
    return emit(frame, ptsNs)
  }

  // MARK: - Headers

  private enum HeaderResult { case picture, repeatPicture, invalid }
  private var jType = false

  @inline(__always)
  private func decode012(_ r: inout M4vBitReader) -> Int { r.flag() ? 1 + r.read(1) : 0 }

  private func readHeader(_ r: inout M4vBitReader) -> HeaderResult {
    let mbac = 50 * 1024, interIntraRate = 128 * 1024
    jType = false
    if version == .wmv2 {
      isIntraPicture = r.read(1) == 0
      if isIntraPicture { r.skip(7) }
      qscale = r.read(5)
      guard qscale > 0 else { return .invalid }
      if !isIntraPicture, r.peek(1) == 1, allSkippedPicture(r) { return .repeatPicture }
      if isIntraPicture {
        jType = jTypeBit && r.flag()
        if !jType {
          perMbRl = perMbRlBit && r.flag()
          if !perMbRl {
            rlChromaIndex = decode012(&r)
            rlIndex = decode012(&r)
          }
          dcIndex = r.read(1)
        }
        interIntraPred = false
        noRounding = 1
      } else {
        readSkipMap(&r)
        let map = [[0, 2, 1], [1, 0, 2], [2, 1, 0]]
        cbpTable = map[(qscale > 10 ? 1 : 0) + (qscale > 20 ? 1 : 0)][decode012(&r)]
        mspel = mspelBit && r.flag()
        if abtFlag {
          perMbAbt = !r.flag()
          if !perMbAbt { abtType = decode012(&r) }
        }
        perMbRl = perMbRlBit && r.flag()
        if !perMbRl {
          rlIndex = decode012(&r)
          rlChromaIndex = rlIndex
        }
        dcIndex = r.read(1)
        mvIndex = r.read(1)
        interIntraPred = false
        noRounding ^= 1
      }
    } else if version <= .mpeg4v2 {
      // Versions 1 and 2: version 1 opens with a start code and a frame number; coefficient
      // tables are fixed, slices given as a height (1) or a count (2).
      if version == .mpeg4v1 {
        guard r.read(32) == 0x100 else { return .invalid }
        r.skip(5)
      }
      let type = r.read(2) + 1
      guard type == 1 || type == 2 else { return .invalid }
      isIntraPicture = type == 1
      qscale = r.read(5)
      guard qscale > 0 else { return .invalid }
      if isIntraPicture {
        let code = r.read(5)
        if version == .mpeg4v1 {
          guard code > 0, code <= mbH else { return .invalid }
          sliceHeight = code
        } else {
          guard code >= 0x17 else { return .invalid }
          sliceHeight = max(1, mbH / (code - 0x16))
        }
        noRounding = 1
      } else {
        useSkipCode = version == .mpeg4v1 || r.flag()
        noRounding = 0
      }
      rlIndex = 2
      rlChromaIndex = 2
      perMbRl = false
      interIntraPred = false
    } else {
      let type = r.read(2) + 1
      guard type == 1 || type == 2 else { return .invalid }
      isIntraPicture = type == 1
      qscale = r.read(5)
      guard qscale > 0 else { return .invalid }
      if isIntraPicture {
        let code = r.read(5)
        guard code >= 0x17 else { return .invalid }
        sliceHeight = max(1, mbH / (code - 0x16))
        if version == .mpeg4v3 {
          rlChromaIndex = decode012(&r)
          rlIndex = decode012(&r)
          dcIndex = r.read(1)
        } else {
          r.skip(5) // frame rate
          bitRate = r.read(11) * 1024
          flipflopRounding = r.flag()
          perMbRl = bitRate > mbac && r.flag()
          if !perMbRl {
            rlChromaIndex = decode012(&r)
            rlIndex = decode012(&r)
          }
          dcIndex = r.read(1)
        }
        interIntraPred = false
        noRounding = 1
      } else {
        useSkipCode = r.flag()
        if version == .mpeg4v3 {
          rlIndex = decode012(&r)
          perMbRl = false
        } else {
          perMbRl = bitRate > mbac && r.flag()
          if !perMbRl { rlIndex = decode012(&r) }
        }
        rlChromaIndex = rlIndex
        dcIndex = r.read(1)
        mvIndex = r.read(1)
        interIntraPred = version == .wmv1 && width * height < 320 * 240 && bitRate <= interIntraRate
        noRounding = flipflopRounding ? noRounding ^ 1 : 0
      }
    }
    esc3Level = 0
    esc3Run = 0
    return r.overrun ? .invalid : .picture
  }

  /// MPEG-4 v3 I-pictures end with the frame rate, bit rate and rounding mode.
  private func readTrailingExtension(_ r: inout M4vBitReader) {
    let left = r.bitsLeft
    guard left >= 17, left < 25 else { return }
    r.skip(5)
    bitRate = r.read(11) * 1024
    flipflopRounding = r.flag()
  }

  /// Version 8: a skip map that marks every macroblock skipped means "repeat the last picture".
  private func allSkippedPicture(_ r: M4vBitReader) -> Bool {
    var probe = r
    let type = probe.read(2)
    var run = type == 3 ? mbW : mbH
    while run > 0 {
      let block = min(run, 25)
      guard probe.read(block) + 1 == 1 << block else { return false }
      run -= block
    }
    return true
  }

  /// The version 8 skip map: none, per macroblock, per row or per column.
  private func readSkipMap(_ r: inout M4vBitReader) {
    switch r.read(2) {
    case 0:
      for i in 0..<mbCount { skipped[i] = false }
    case 1:
      for i in 0..<mbCount { skipped[i] = r.flag() }
    case 2:
      for y in 0..<mbH {
        if r.flag() {
          for x in 0..<mbW { skipped[y * mbW + x] = true }
        } else {
          for x in 0..<mbW { skipped[y * mbW + x] = r.flag() }
        }
      }
    default:
      for x in 0..<mbW {
        if r.flag() {
          for y in 0..<mbH { skipped[y * mbW + x] = true }
        } else {
          for y in 0..<mbH { skipped[y * mbW + x] = r.flag() }
        }
      }
    }
  }

  // MARK: - Macroblocks

  private func decodeMacroblocks(_ r: inout M4vBitReader, into frame: M4vFrame) {
    var failed = false
    for mby in 0..<mbH {
      let sliceTop = (mby / sliceHeight) * sliceHeight
      if version == .mpeg4v1 { lastDc = [128, 128, 128] }
      for mbx in 0..<mbW {
        let mb = mby * mbW + mbx
        if failed || r.bitsLeft <= 0 && !(version == .wmv2 && !isIntraPicture && skipped[mb]) {
          failed = true
          conceal(mbx, mby, frame)
          continue
        }
        if !decodeMacroblock(&r, mbx: mbx, mby: mby, sliceTop: sliceTop, frame: frame) {
          failed = true
          conceal(mbx, mby, frame)
          continue
        }
        if version == .wmv2, loopFilter { deblock(mbx, mby, frame) }
      }
    }
  }

  private func conceal(_ mbx: Int, _ mby: Int, _ frame: M4vFrame) {
    let mb = mby * mbW + mbx
    mvs[mb] = .zero
    intraSerial[mb] = -1
    for k in 0..<4 { codedBlock[lumaIndex(mbx, mby, k)] = 0 }
    if haveReference {
      hshift = 0
      predict(frame, mbx: mbx, mby: mby, mv: .zero)
    } else {
      for row in 0..<16 { frame.y.pointer(mbx * 16, mby * 16 + row).update(repeating: 128, count: 16) }
      for row in 0..<8 {
        frame.cb.pointer(mbx * 8, mby * 8 + row).update(repeating: 128, count: 8)
        frame.cr.pointer(mbx * 8, mby * 8 + row).update(repeating: 128, count: 8)
      }
    }
  }

  @inline(__always)
  private func lumaIndex(_ mbx: Int, _ mby: Int, _ k: Int) -> Int { (mby * 2 + (k >> 1)) * mbW * 2 + mbx * 2 + (k & 1) }

  private func decodeMacroblock(_ r: inout M4vBitReader, mbx: Int, mby: Int, sliceTop: Int, frame: M4vFrame) -> Bool {
    if version <= .mpeg4v2 { return decodeMacroblockV12(&r, mbx: mbx, mby: mby, sliceTop: sliceTop, frame: frame) }
    let mb = mby * mbW + mbx
    var intra = isIntraPicture
    var cbp = 0
    if !isIntraPicture {
      let skip: Bool
      if version == .wmv2 { skip = skipped[mb] } else { skip = useSkipCode && r.flag() }
      if skip {
        mvs[mb] = .zero
        intraSerial[mb] = -1
        for k in 0..<4 { codedBlock[lumaIndex(mbx, mby, k)] = 0 }
        // A skipped macroblock copies the reference: no quarter-sample step left from the last one.
        hshift = 0
        predict(frame, mbx: mbx, mby: mby, mv: .zero)
        if version == .wmv2 { skippedThisPicture(mb, true) }
        return true
      }
      if version == .wmv2 { skippedThisPicture(mb, false) }
      guard let code = codes.interCbp[version == .wmv2 ? cbpTable : 3].read(&r) else { return false }
      intra = code & 0x40 == 0
      cbp = code & 0x3F
    } else {
      guard let code = codes.intraCbp.read(&r) else { return false }
      for i in 0..<6 {
        var bit = (code >> (5 - i)) & 1
        if i < 4 {
          let bx = mbx * 2 + (i & 1), by = mby * 2 + (i >> 1)
          func coded(_ x: Int, _ y: Int) -> UInt8 { x >= 0 && y >= 0 ? codedBlock[y * mbW * 2 + x] : 0 }
          let a = coded(bx - 1, by), b = coded(bx - 1, by - 1), c = coded(bx, by - 1)
          bit ^= Int(b == c ? a : c)
          codedBlock[by * mbW * 2 + bx] = UInt8(bit)
        }
        cbp |= bit << (5 - i)
      }
    }
    if !intra {
      intraSerial[mb] = -1
      for k in 0..<4 { codedBlock[lumaIndex(mbx, mby, k)] = 0 }
      let predicted = version == .wmv2 ? wmv2Predictor(&r, mbx: mbx, mby: mby, sliceTop: sliceTop)
        : medianPredictor(mbx: mbx, mby: mby, sliceTop: sliceTop)
      if cbp != 0 {
        if perMbRl {
          rlIndex = decode012(&r)
          rlChromaIndex = rlIndex
        }
        if version == .wmv2, abtFlag, perMbAbt {
          perBlockAbt = r.flag()
          if !perBlockAbt { abtType = decode012(&r) }
        } else {
          perBlockAbt = false
        }
      }
      guard let mv = readMotion(&r, predicted) else { return false }
      hshift = version == .wmv2 && mspel && (mv.x | mv.y) & 1 != 0 ? r.read(1) : 0
      mvs[mb] = mv
      predict(frame, mbx: mbx, mby: mby, mv: mv)
      for k in 0..<6 where cbp & (32 >> k) != 0 {
        guard interBlock(&r, k: k, mbx: mbx, mby: mby, frame: frame) else { return false }
      }
      return !r.overrun
    }
    mvs[mb] = .zero
    intraSerial[mb] = pictureSerial
    let acPred = r.flag()
    var aicDir = 0
    if interIntraPred, !isIntraPicture { aicDir = codes.interIntra.read(&r) ?? 0 }
    if perMbRl, cbp != 0 {
      rlIndex = decode012(&r)
      rlChromaIndex = rlIndex
    }
    for k in 0..<6 {
      guard intraBlock(&r, k: k, mbx: mbx, mby: mby, sliceTop: sliceTop, coded: cbp & (32 >> k) != 0, acPred: acPred,
                       aicDir: aicDir, frame: frame) else { return false }
    }
    return !r.overrun
  }

  /// Versions 1 and 2: H.263 macroblock syntax (version 2 with its own type and intra pattern
  /// codes), one vector with twice H.263's range, the fixed coefficient tables.
  private func decodeMacroblockV12(_ r: inout M4vBitReader, mbx: Int, mby: Int, sliceTop: Int, frame: M4vFrame) -> Bool {
    let mb = mby * mbW + mbx
    var intra = isIntraPicture
    var cbp: Int
    if !isIntraPicture {
      if useSkipCode, r.flag() {
        mvs[mb] = .zero
        intraSerial[mb] = -1
        hshift = 0
        predict(frame, mbx: mbx, mby: mby, mv: .zero)
        return true
      }
      // Version 2's own codes give 0-3 inter, 4-7 intra; version 1 reads H.263's P-picture MCBPC
      // (type << 2 | cbpc), of which only plain inter and intra are allowed.
      if version == .mpeg4v2 {
        guard let code = codes.v2MbType.read(&r) else { return false }
        intra = code >> 2 == 1
        cbp = code & 3
      } else {
        guard let code = M4vTables.mcbpcInter.read(&r), code >> 2 == 0 || code >> 2 == 3 else { return false }
        intra = code >> 2 == 3
        cbp = code & 3
      }
    } else {
      guard let code = version == .mpeg4v2 ? codes.v2IntraCbpc.read(&r) : M4vTables.mcbpcIntra.read(&r),
            code <= 3 else { return false }
      cbp = code
    }
    if !intra {
      guard let cbpy = M4vTables.cbpy.read(&r) else { return false }
      cbp |= cbpy << 2
      if version == .mpeg4v1 || cbp & 3 != 3 { cbp ^= 0x3C }
      let predicted = medianPredictor(mbx: mbx, mby: mby, sliceTop: sliceTop)
      func component(_ p: Int32) -> Int32? {
        guard let code = M4vTables.motionCode.read(&r) else { return nil }
        let v = Int(p) + code
        return Int32(v <= -64 ? v + 64 : (v >= 64 ? v - 64 : v))
      }
      guard let x = component(predicted.x), let y = component(predicted.y) else { return false }
      let mv = SIMD2(x, y)
      mvs[mb] = mv
      intraSerial[mb] = -1
      hshift = 0
      predict(frame, mbx: mbx, mby: mby, mv: mv)
      for k in 0..<6 where cbp & (32 >> k) != 0 {
        guard interBlock(&r, k: k, mbx: mbx, mby: mby, frame: frame) else { return false }
      }
      return !r.overrun
    }
    let acPred = version == .mpeg4v2 && r.flag()
    guard let cbpy = M4vTables.cbpy.read(&r) else { return false }
    cbp |= cbpy << 2
    if version == .mpeg4v1, !isIntraPicture { cbp ^= 0x3C }
    mvs[mb] = .zero
    intraSerial[mb] = pictureSerial
    for k in 0..<6 {
      guard intraBlock(&r, k: k, mbx: mbx, mby: mby, sliceTop: sliceTop, coded: cbp & (32 >> k) != 0, acPred: acPred,
                       aicDir: 0, frame: frame) else { return false }
    }
    return !r.overrun
  }

  private var skipMarks: [Bool] = []

  /// Remembers which version 8 macroblocks of this picture were skipped (for the loop filter).
  private func skippedThisPicture(_ mb: Int, _ value: Bool) {
    if skipMarks.count != mbCount { skipMarks = [Bool](repeating: false, count: mbCount) }
    skipMarks[mb] = value
  }

  // MARK: Motion

  private func mv(_ x: Int, _ y: Int) -> SIMD2<Int32> {
    x >= 0 && x < mbW && y >= 0 && y < mbH ? mvs[y * mbW + x] : .zero
  }

  @inline(__always)
  private static func median(_ a: Int32, _ b: Int32, _ c: Int32) -> Int32 { max(min(a, b), min(max(a, b), c)) }

  /// The H.263 median predictor (first slice row: the left vector).
  private func medianPredictor(mbx: Int, mby: Int, sliceTop: Int) -> SIMD2<Int32> {
    let a = mv(mbx - 1, mby)
    if mby == sliceTop { return a }
    let b = mv(mbx, mby - 1), c = mv(mbx + 1, mby - 1)
    return SIMD2(Self.median(a.x, b.x, c.x), Self.median(a.y, b.y, c.y))
  }

  /// Version 8: where neighbours differ a lot, one bit picks the left or the top vector.
  private func wmv2Predictor(_ r: inout M4vBitReader, mbx: Int, mby: Int, sliceTop: Int) -> SIMD2<Int32> {
    let a = mv(mbx - 1, mby), b = mv(mbx, mby - 1)
    var diff: Int32 = 0
    if mbx > 0, mby != sliceTop, !mspel, topLeftMvFlag { diff = max(abs(a.x - b.x), abs(a.y - b.y)) }
    if diff >= 8 { return r.flag() ? b : a }
    return medianPredictor(mbx: mbx, mby: mby, sliceTop: sliceTop)
  }

  private func readMotion(_ r: inout M4vBitReader, _ predicted: SIMD2<Int32>) -> SIMD2<Int32>? {
    guard let symbol = codes.mv[mvIndex].read(&r) else { return nil }
    var x: Int, y: Int
    if symbol != 0 {
      x = symbol >> 8
      y = symbol & 0xFF
    } else {
      x = r.read(6)
      y = r.read(6)
    }
    func wrap(_ v: Int) -> Int32 { Int32(v <= -64 ? v + 64 : (v >= 64 ? v - 64 : v)) }
    return SIMD2(wrap(x + Int(predicted.x) - 32), wrap(y + Int(predicted.y) - 32))
  }

  /// Motion-compensated prediction of a macroblock from the reference picture.
  private func predict(_ frame: M4vFrame, mbx: Int, mby: Int, mv: SIMD2<Int32>) {
    let ref = reference
    let x = mbx * 16, y = mby * 16
    if version == .wmv2, mspel {
      var dxy = 2 * (Int((mv.y & 1) << 1) | Int(mv.x & 1)) + hshift
      var sx = x + Int(mv.x >> 1), sy = y + Int(mv.y >> 1)
      sx = max(-16, min(sx, width))
      sy = max(-16, min(sy, height))
      if sx <= -16 || sx >= width { dxy &= ~3 }
      if sy <= -16 || sy >= height { dxy &= ~4 }
      for k in 0..<4 {
        let ox = (k & 1) * 8, oy = (k >> 1) * 8
        WmvMspel.block(dxy, frame.y.pointer(x + ox, y + oy), UnsafePointer(ref.y.pointer(sx + ox, sy + oy)), ref.y.stride,
                       scratch: scratch)
      }
    } else {
      let ix = max(-32, min(x + Int(mv.x >> 1), ref.y.width + 14))
      let iy = max(-32, min(y + Int(mv.y >> 1), ref.y.height + 14))
      M4vMotion.halfPel(UnsafePointer(ref.y.pointer(ix, iy)), ref.y.stride, frame.y.pointer(x, y), frame.y.stride, w: 16,
                        h: 16, dx: Int(mv.x & 1), dy: Int(mv.y & 1), rounding: noRounding, average: false)
    }
    // Chroma: half-sample, the vector halved with quarter positions rounded to half.
    let cx = (mv.x >> 1) | (mv.x & 1), cy = (mv.y >> 1) | (mv.y & 1)
    var ix = x / 2 + Int(cx >> 1), iy = y / 2 + Int(cy >> 1)
    var dx = Int(cx & 1), dy = Int(cy & 1)
    if version == .wmv2, mspel {
      // With mspel the chroma position is held within half the display size, its half-sample
      // step dropped at the right and bottom limits.
      ix = max(-8, min(ix, width >> 1))
      iy = max(-8, min(iy, height >> 1))
      if ix == width >> 1 { dx = 0 }
      if iy == height >> 1 { dy = 0 }
    } else {
      ix = max(-16, min(ix, ref.cb.width + 6))
      iy = max(-16, min(iy, ref.cb.height + 6))
    }
    for (src, dst) in [(ref.cb, frame.cb), (ref.cr, frame.cr)] {
      M4vMotion.halfPel(UnsafePointer(src.pointer(ix, iy)), src.stride, dst.pointer(x / 2, y / 2), dst.stride, w: 8, h: 8,
                        dx: dx, dy: dy, rounding: noRounding, average: false)
    }
  }

  // MARK: Blocks

  @inline(__always)
  private func target(_ frame: M4vFrame, _ mbx: Int, _ mby: Int, _ k: Int) -> (UnsafeMutablePointer<UInt8>, Int) {
    switch k {
    case 4: return (frame.cb.pointer(mbx * 8, mby * 8), frame.cb.stride)
    case 5: return (frame.cr.pointer(mbx * 8, mby * 8), frame.cr.stride)
    default: return (frame.y.pointer(mbx * 16 + (k & 1) * 8, mby * 16 + (k >> 1) * 8), frame.y.stride)
    }
  }

  @inline(__always)
  private func dequant(_ level: Int) -> Int16 {
    guard level != 0 else { return 0 }
    let q = qscale * 2 * abs(level) + ((qscale - 1) | 1)
    return Int16(clamping: level < 0 ? -q : q)
  }

  private func inverse(_ blk: UnsafeMutablePointer<Int16>, add dst: UnsafeMutablePointer<UInt8>, _ stride: Int, intra: Bool) {
    if version == .wmv2 {
      WmvIdct.transform8x8(blk)
    } else {
      M4vIdct.transform(blk)
    }
    M4vIdct.store(blk, to: dst, stride: stride, add: !intra)
  }

  private func interBlock(_ r: inout M4vBitReader, k: Int, mbx: Int, mby: Int, frame: M4vFrame) -> Bool {
    let blk = blocks + k * 64
    blk.update(repeating: 0, count: 64)
    let (dst, stride) = target(frame, mbx, mby, k)
    let table = 3 + rlIndex
    if version == .wmv2, abtFlag {
      if perBlockAbt { abtType = decode012(&r) }
      if abtType != 0 {
        let scan = abtType == 1 ? codes.abtScan8x4 : codes.abtScan4x8
        let parts = [2, 3, 1][decode012(&r)]
        let second = blocks + (6 + k) * 64
        second.update(repeating: 0, count: 64)
        if parts & 1 != 0 { guard coefficients(&r, blk, start: 0, table: table, intra: false, scan: scan) else { return false } }
        if parts & 2 != 0 { guard coefficients(&r, second, start: 0, table: table, intra: false, scan: scan) else { return false } }
        if abtType == 1 {
          WmvIdct.add8x4(blk, dst, stride)
          WmvIdct.add8x4(second, dst + 4 * stride, stride)
        } else {
          WmvIdct.add4x8(blk, dst, stride)
          WmvIdct.add4x8(second, dst + 4, stride)
        }
        return true
      }
    }
    guard coefficients(&r, blk, start: 0, table: table, intra: false, scan: scans[0]) else { return false }
    inverse(blk, add: dst, stride, intra: false)
    return true
  }

  /// Coefficients of one block into [blk] (raster order) from scan position [start]: inter levels
  /// are dequantised as they are read, intra levels kept as coded.
  private func coefficients(_ r: inout M4vBitReader, _ blk: UnsafeMutablePointer<Int16>, start: Int, table: Int,
                            intra: Bool, scan: [UInt8]) -> Bool {
    let rl = codes.rl[table]
    let runDiff = intra ? (version >= .wmv1 ? 1 : 0) : (version == .mpeg4v2 ? 0 : 1)
    var pos = start
    while true {
      guard let symbol = rl.read(&r) else { return false }
      var last: Int, run: Int, level: Int
      if symbol >= 0 {
        last = symbol >> 16
        run = (symbol >> 8) & 0xFF
        level = symbol & 0xFF
        if r.flag() { level = -level }
      } else if version == .mpeg4v1 {
        // Version 1 has only the fixed-length escape.
        last = r.read(1)
        run = r.read(6)
        level = r.read(8)
        if level >= 128 { level -= 256 }
      } else if r.flag() {
        // First escape: the level beyond the table's largest for the run.
        guard let s = rl.read(&r), s >= 0 else { return false }
        last = s >> 16
        run = (s >> 8) & 0xFF
        level = (s & 0xFF) + rl.maxLevel[last][run]
        if r.flag() { level = -level }
      } else if r.flag() {
        // Second escape: the run beyond the table's longest for the level.
        guard let s = rl.read(&r), s >= 0 else { return false }
        last = s >> 16
        level = s & 0xFF
        run = ((s >> 8) & 0xFF) + rl.maxRun[last][min(level, 63)] + runDiff
        if r.flag() { level = -level }
      } else if version <= .mpeg4v3 {
        last = r.read(1)
        run = r.read(6)
        level = r.read(8)
        if level >= 128 { level -= 256 }
      } else {
        last = r.read(1)
        if esc3Level == 0 {
          var length: Int
          if qscale < 8 {
            length = r.read(3)
            if length == 0 { length = 8 + r.read(1) }
          } else {
            length = 2
            while length < 8, r.peek(1) == 0 {
              length += 1
              r.skip(1)
            }
            if length < 8 { r.skip(1) }
          }
          esc3Level = length
          esc3Run = r.read(2) + 3
        }
        run = r.read(esc3Run)
        let negative = r.flag()
        level = r.read(esc3Level)
        if negative { level = -level }
      }
      pos += run
      // A coefficient past the block (or a non-final one on its last position) ends the block
      // without being stored, as the reference decoder does with such overflowing streams.
      if pos > 63 || (pos == 63 && last == 0) { return true }
      blk[Int(scan[pos])] = intra ? Int16(clamping: level) : dequant(level)
      pos += 1
      if last == 1 { return true }
      if r.overrun { return false }
    }
  }

  // MARK: Intra

  private func intraBlock(_ r: inout M4vBitReader, k: Int, mbx: Int, mby: Int, sliceTop: Int, coded: Bool, acPred: Bool,
                          aicDir: Int, frame: M4vFrame) -> Bool {
    let blk = blocks + k * 64
    blk.update(repeating: 0, count: 64)
    let chroma = k >= 4
    // DC.
    var level: Int
    if version <= .mpeg4v2 {
      // MPEG-4's DC size codes with every bit inverted, then the differential.
      guard let size = (chroma ? codes.v2DcSizeChroma : codes.v2DcSizeLuma).read(&r) else { return false }
      level = 0
      if size > 0 {
        let code = r.read(size)
        level = code >> (size - 1) == 0 ? code - (1 << size) + 1 : code
        if size > 8 { r.skip(1) }
      }
    } else {
      guard let symbol = codes.dc[dcIndex][chroma ? 1 : 0].read(&r) else { return false }
      level = symbol
      if symbol == 119 {
        level = r.read(8)
        if r.flag() { level = -level }
      } else if symbol != 0, r.flag() {
        level = -level
      }
    }
    let scale: Int
    switch version {
    case .mpeg4v1, .mpeg4v2: scale = 8
    case .mpeg4v3: scale = Int(chroma ? codes.dcScaleChroma[qscale] : codes.dcScaleLumaV3[qscale])
    default: scale = Int(chroma ? codes.dcScaleChroma[qscale] : codes.dcScaleLuma[qscale])
    }
    // Neighbours A (left), B (above left), C (above) on this component's block grid.
    let (bx, by, gridW, base): (Int, Int, Int, Int) = chroma
      ? (mbx, mby, mbW, (4 + k - 4) * mbCount)
      : (mbx * 2 + (k & 1), mby * 2 + (k >> 1), mbW * 2, 0)
    func index(_ x: Int, _ y: Int) -> Int? {
      guard x >= 0, y >= 0 else { return nil }
      let mx = chroma ? x : x / 2, my = chroma ? y : y / 2
      // Versions 2 and 3 start prediction afresh at each slice.
      if version <= .mpeg4v3, my < sliceTop { return nil }
      guard intraSerial[my * mbW + mx] == pictureSerial else { return nil }
      return base + y * gridW + x
    }
    let ia = index(bx - 1, by), ib = index(bx - 1, by - 1), ic = index(bx, by - 1)
    func dc(_ i: Int?) -> Int { i.map { Int(pred[$0 * 16]) } ?? 1024 }
    var a = (dc(ia) + scale / 2) / scale, c = (dc(ic) + scale / 2) / scale
    let b = (dc(ib) + scale / 2) / scale
    var fromTop: Bool
    if interIntraPred, !isIntraPicture {
      if k == 1 {
        fromTop = false
      } else if k == 2 {
        fromTop = true
      } else if k == 3 {
        fromTop = abs(a - b) < abs(b - c)
      } else {
        // Blocks 0, 4, 5 predict from the decoded pixels next to them.
        let (dst, stride) = target(frame, mbx, mby, k)
        func mean(_ p: UnsafeMutablePointer<UInt8>) -> Int {
          var sum = 0
          for y in 0..<8 { for x in 0..<8 { sum += Int(p[y * stride + x]) } }
          return (sum + (scale * 8) / 2) / (scale * 8)
        }
        a = mbx == 0 ? (1024 + scale / 2) / scale : mean(dst - 8)
        c = mby == 0 ? (1024 + scale / 2) / scale : mean(dst - 8 * stride)
        switch aicDir {
        case 0: fromTop = false
        case 1: fromTop = k == 0
        case 2: fromTop = k != 0
        default: fromTop = true
        }
      }
    } else if version <= .mpeg4v3 {
      fromTop = abs(a - b) <= abs(b - c)
    } else {
      fromTop = abs(a - b) < abs(b - c)
    }
    if version == .mpeg4v1 {
      // Version 1 predicts the DC level from the last block of the same component.
      let component = chroma ? k - 3 : 0
      level += lastDc[component]
      lastDc[component] = level
    } else {
      level += fromTop ? c : a
    }
    let own = (base + by * gridW + bx) * 16
    pred[own] = Int32(level * scale)
    // AC.
    if coded {
      let scan = acPred ? (fromTop ? scans[2] : scans[3]) : scans[1]
      let table = chroma ? 3 + rlChromaIndex : rlIndex
      guard coefficients(&r, blk, start: 1, table: table, intra: true, scan: scan) else { return false }
    }
    if acPred, let source = fromTop ? ic : ia {
      let p = source * 16
      for i in 1..<8 {
        let at = fromTop ? i : i * 8
        blk[at] = Int16(clamping: Int(blk[at]) + Int(pred[p + (fromTop ? i : 7 + i)]))
      }
    }
    for i in 1..<8 {
      pred[own + i] = Int32(blk[i])
      pred[own + 7 + i] = Int32(blk[i * 8])
    }
    for i in 1..<64 where blk[i] != 0 { blk[i] = dequant(Int(blk[i])) }
    blk[0] = Int16(clamping: level * scale)
    let (dst, stride) = target(frame, mbx, mby, k)
    inverse(blk, add: dst, stride, intra: true)
    return true
  }

  // MARK: Deblocking (version 8)

  private func deblock(_ mbx: Int, _ mby: Int, _ frame: M4vFrame) {
    let mb = mby * mbW + mbx
    func skip(_ m: Int) -> Bool { !isIntraPicture && m < skipMarks.count && skipMarks[m] }
    let ys = frame.y.stride, cs = frame.cb.stride
    let y = frame.y.pointer(mbx * 16, mby * 16)
    let cb = frame.cb.pointer(mbx * 8, mby * 8), cr = frame.cr.pointer(mbx * 8, mby * 8)
    let qc = skip(mb) ? 0 : qscale
    if qc > 0 {
      WmvLoopFilter.horizontalEdge(y + 8 * ys, ys, qc)
      WmvLoopFilter.horizontalEdge(y + 8 * ys + 8, ys, qc)
    }
    if mby > 0 {
      let qtt = skip(mb - mbW) ? 0 : qscale
      let qtc = qc > 0 ? qc : qtt
      if qtc > 0 {
        WmvLoopFilter.horizontalEdge(y, ys, qtc)
        WmvLoopFilter.horizontalEdge(y + 8, ys, qtc)
        WmvLoopFilter.horizontalEdge(cb, cs, qtc)
        WmvLoopFilter.horizontalEdge(cr, cs, qtc)
      }
      if qtt > 0 { WmvLoopFilter.verticalEdge(y - 8 * ys + 8, ys, qtt) }
      if mbx > 0 {
        let qdt = qtt > 0 || skip(mb - 1 - mbW) ? qtt : qscale
        if qdt > 0 {
          WmvLoopFilter.verticalEdge(y - 8 * ys, ys, qdt)
          WmvLoopFilter.verticalEdge(cb - 8 * cs, cs, qdt)
          WmvLoopFilter.verticalEdge(cr - 8 * cs, cs, qdt)
        }
      }
    }
    if qc > 0 {
      WmvLoopFilter.verticalEdge(y + 8, ys, qc)
      if mby + 1 == mbH { WmvLoopFilter.verticalEdge(y + 8 * ys + 8, ys, qc) }
    }
    if mbx > 0 {
      let qlc = qc > 0 || skip(mb - 1) ? qc : qscale
      if qlc > 0 {
        WmvLoopFilter.verticalEdge(y, ys, qlc)
        if mby + 1 == mbH {
          WmvLoopFilter.verticalEdge(y + 8 * ys, ys, qlc)
          WmvLoopFilter.verticalEdge(cb, cs, qlc)
          WmvLoopFilter.verticalEdge(cr, cs, qlc)
        }
      }
    }
  }
}

// MARK: - Code readers

/// A coefficient table: symbols are last << 16 | run << 8 | level, the escape −1.
struct WmvRunLevel {
  private let wmv: WmvVlc?
  private let m4v: M4vVlc?
  /// [last][run] and [last][level].
  let maxLevel: [[Int]]
  let maxRun: [[Int]]

  init(codes: [UInt32], lengths: [UInt8], run: [UInt8], level: [UInt8], last: Int) {
    var symbols: [Int] = []
    var maxLevel = [[Int]](repeating: [Int](repeating: 0, count: 64), count: 2)
    var maxRun = [[Int]](repeating: [Int](repeating: 0, count: 64), count: 2)
    for i in run.indices {
      let l = i >= last ? 1 : 0
      symbols.append(l << 16 | Int(run[i]) << 8 | Int(level[i]))
      maxLevel[l][Int(run[i])] = max(maxLevel[l][Int(run[i])], Int(level[i]))
      maxRun[l][Int(level[i])] = max(maxRun[l][Int(level[i])], Int(run[i]))
    }
    symbols.append(-1)
    wmv = WmvVlc(codes: codes, lengths: lengths, symbols: symbols)
    m4v = nil
    self.maxLevel = maxLevel
    self.maxRun = maxRun
  }

  /// One of the MPEG-4 Part 2 tables (intra B-16 or inter B-17).
  init(mpeg4Intra: Bool) {
    wmv = nil
    m4v = mpeg4Intra ? M4vTables.intraCoefficients : M4vTables.interCoefficients
    maxLevel = M4vTables.maxLevel[mpeg4Intra ? 1 : 0]
    maxRun = M4vTables.maxRun[mpeg4Intra ? 1 : 0]
  }

  @inline(__always)
  func read(_ r: inout M4vBitReader) -> Int? {
    if let wmv { return wmv.read(&r) }
    return m4v?.read(&r)
  }
}

/// The code readers of all three versions, built once.
final class WmvCodes {
  static let shared = WmvCodes()

  let intraCbp: WmvVlc
  let interCbp: [WmvVlc]
  let interIntra: WmvVlc
  /// Low, high and mid intra; then low, high and mid inter (also intra chroma).
  let rl: [WmvRunLevel]
  let mv: [WmvVlc]
  /// [table][luma 0 / chroma 1]: symbol 119 escapes.
  let dc: [[WmvVlc]]
  let dcScaleLuma = WmvTables.dcScaleLuma
  let dcScaleChroma = WmvTables.dcScaleChroma
  let dcScaleLumaV3 = WmvTables.dcScaleLumaV3
  let scan = [WmvTables.scan0, WmvTables.scan1, WmvTables.scan2, WmvTables.scan3]
  let abtScan8x4 = WmvTables.abtScan8x4 + [UInt8](repeating: 63, count: 32)
  let abtScan4x8 = WmvTables.abtScan4x8 + [UInt8](repeating: 63, count: 32)
  /// Version 2 macroblock types of P pictures (values as H.263's MCBPC 0…7) and intra patterns.
  let v2MbType = M4vVlc([
    ("1", 0), ("00", 1), ("011", 2), ("01001", 3), ("0101", 4), ("0100001", 5), ("0100000", 6), ("010001", 7),
  ])
  let v2IntraCbpc = M4vVlc([("1", 0), ("000", 1), ("001", 2), ("01", 3)])
  /// Versions 1 and 2: MPEG-4's DC size codes (Tables B-13 / B-14) with every bit inverted.
  let v2DcSizeLuma = WmvCodes.inverted([
    "011", "11", "10", "010", "001", "0001", "00001", "000001", "0000001", "00000001",
  ])
  let v2DcSizeChroma = WmvCodes.inverted([
    "11", "10", "01", "001", "0001", "00001", "000001", "0000001", "00000001", "000000001",
  ])

  private static func inverted(_ codes: [String]) -> M4vVlc {
    M4vVlc(codes.enumerated().map { (String($0.element.map { $0 == "0" ? "1" : "0" }), $0.offset) })
  }

  private init() {
    intraCbp = WmvVlc(codes: WmvTables.intraCbpCodes, lengths: WmvTables.intraCbpLengths)
    interCbp = [
      WmvVlc(codes: WmvTables.interCbp0Codes, lengths: WmvTables.interCbp0Lengths),
      WmvVlc(codes: WmvTables.interCbp1Codes, lengths: WmvTables.interCbp1Lengths),
      WmvVlc(codes: WmvTables.interCbp2Codes, lengths: WmvTables.interCbp2Lengths),
      WmvVlc(codes: WmvTables.interCbp3Codes, lengths: WmvTables.interCbp3Lengths),
    ]
    interIntra = WmvVlc(codes: WmvTables.interIntraCodes, lengths: WmvTables.interIntraLengths)
    rl = [
      WmvRunLevel(codes: WmvTables.lowIntraCodes, lengths: WmvTables.lowIntraLengths, run: WmvTables.lowIntraRun,
                  level: WmvTables.lowIntraLevel, last: WmvTables.lowIntraLast),
      WmvRunLevel(codes: WmvTables.highIntraCodes, lengths: WmvTables.highIntraLengths, run: WmvTables.highIntraRun,
                  level: WmvTables.highIntraLevel, last: WmvTables.highIntraLast),
      WmvRunLevel(mpeg4Intra: true),
      WmvRunLevel(codes: WmvTables.lowInterCodes, lengths: WmvTables.lowInterLengths, run: WmvTables.lowInterRun,
                  level: WmvTables.lowInterLevel, last: WmvTables.lowInterLast),
      WmvRunLevel(codes: WmvTables.highInterCodes, lengths: WmvTables.highInterLengths, run: WmvTables.highInterRun,
                  level: WmvTables.highInterLevel, last: WmvTables.highInterLast),
      WmvRunLevel(mpeg4Intra: false),
    ]
    mv = [
      WmvVlc(symbols: WmvTables.mv0Symbols.map(Int.init), lengths: WmvTables.mv0Lengths),
      WmvVlc(symbols: WmvTables.mv1Symbols.map(Int.init), lengths: WmvTables.mv1Lengths),
    ]
    dc = [
      [WmvVlc(codes: WmvTables.dcLuma0Codes, lengths: WmvTables.dcLuma0Lengths),
       WmvVlc(codes: WmvTables.dcChroma0Codes, lengths: WmvTables.dcChroma0Lengths)],
      [WmvVlc(codes: WmvTables.dcLuma1Codes, lengths: WmvTables.dcLuma1Lengths),
       WmvVlc(codes: WmvTables.dcChroma1Codes, lengths: WmvTables.dcChroma1Lengths)],
    ]
  }
}

private struct BitCursor {
  private let bytes: [UInt8]
  private var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  mutating func skip(_ n: Int) { position += n }

  mutating func flag() -> Bool { read(1) == 1 }

  mutating func read(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n {
      let byte = position >> 3
      let bit = byte < bytes.count ? Int(bytes[byte] >> (7 - UInt8(position & 7))) & 1 : 0
      v = v << 1 | bit
      position += 1
    }
    return v
  }
}
