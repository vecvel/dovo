import CoreVideo
import DovoCore
import Foundation

/// Rust software video decoder wrapped behind `NativeVideoDecoder`.
final class CoreVideoDecoder: NativeVideoDecoder {
  private let handle: OpaquePointer
  private let track: MediaTrack
  private let pixelOutput = CoreVideoPixelOutput()

  init?(track: MediaTrack) {
    let opened: OpaquePointer? = Self.withCTrack(track) { ptr in
      dovo_video_decoder_open(ptr)
    }
    guard let handle = opened else { return nil }
    self.handle = handle
    self.track = track
  }

  deinit {
    dovo_video_decoder_free(handle)
  }

  var width: Int {
    let w = Int(dovo_video_decoder_width(handle))
    return w > 0 ? w : track.width
  }

  var height: Int {
    let h = Int(dovo_video_decoder_height(handle))
    return h > 0 ? h : track.height
  }

  func decode(_ packet: Data, ptsNs: Int64, dtsNs: Int64?, keyframe: Bool) -> [NativePicture] {
    let count = packet.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
      let ptr = raw.bindMemory(to: UInt8.self).baseAddress
      return Int(dovo_video_decoder_decode(handle, ptr, packet.count, ptsNs, dtsNs ?? Int64.min, keyframe ? 1 : 0))
    }
    return collectPictures(count: count)
  }

  func flush() -> [NativePicture] {
    let count = Int(dovo_video_decoder_flush(handle))
    return collectPictures(count: count)
  }

  func reset() {
    dovo_video_decoder_reset(handle)
  }

  private func collectPictures(count: Int) -> [NativePicture] {
    guard count > 0 else { return [] }
    var out: [NativePicture] = []
    out.reserveCapacity(count)
    for i in 0..<count {
      var cPic = DovoVideoPicture()
      guard dovo_video_decoder_picture(handle, i, &cPic) == 1 else { continue }
      guard let pixels = pixelOutput.make(from: cPic, track: track) else { continue }
      let durationNs: Int64? = cPic.duration_ns == Int64.min ? nil : cPic.duration_ns
      let fieldOrder: NativeFieldOrder
      switch Int32(cPic.field_order) {
      case Int32(DOVO_FIELD_TOP_FIRST): fieldOrder = .topFirst
      case Int32(DOVO_FIELD_BOTTOM_FIRST): fieldOrder = .bottomFirst
      default: fieldOrder = .progressive
      }
      var picture = NativePicture(pixels: pixels, ptsNs: cPic.pts_ns, durationNs: durationNs)
      picture.fieldOrder = fieldOrder
      picture.repeatFirstField = cPic.repeat_first_field != 0
      out.append(picture)
    }
    return out
  }

  private static func withCTrack<R>(_ t: MediaTrack, _ body: (UnsafePointer<DovoTrack>) -> R) -> R {
    let cid = Data(t.codecId.utf8)
    let fourCC = t.fourCC.map { Data($0.utf8) }
    let opt = { (v: Int?) -> Int64 in v.map(Int64.init) ?? Int64.min }
    let withBytes: (Data?, (DovoBytes) -> R) -> R = { data, fn in
      guard let data else { return fn(DovoBytes(ptr: nil, len: 0)) }
      if data.isEmpty {
        var sentinel: UInt8 = 0
        return withUnsafePointer(to: &sentinel) { p in
          fn(DovoBytes(ptr: p, len: 0))
        }
      }
      return data.withUnsafeBytes { raw in
        fn(DovoBytes(ptr: raw.bindMemory(to: UInt8.self).baseAddress, len: data.count))
      }
    }
    return withBytes(cid) { cidBytes in
      withBytes(t.codecPrivate) { privBytes in
        withBytes(fourCC) { fccBytes in
          let withMastering: ((UnsafePointer<Double>?, Int) -> R) -> R = { fn in
            guard let m = t.colour.mastering, !m.isEmpty else { return fn(nil, 0) }
            return m.withUnsafeBufferPointer { buf in fn(buf.baseAddress, m.count) }
          }
          return withMastering { mPtr, mLen in
            var c = DovoTrack()
            c.number = Int64(t.number)
            c.kind = Int32(t.kind.rawValue)
            c.is_default = t.isDefault ? 1 : 0
            c.is_forced = t.isForced ? 1 : 0
            c.is_enabled = t.isEnabled ? 1 : 0
            c.unsupported_encoding = t.unsupportedEncoding ? 1 : 0
            c.codec_id = cidBytes
            c.codec_private = privBytes
            c.four_cc = fccBytes
            c.language = DovoBytes(ptr: nil, len: 0)
            c.name = DovoBytes(ptr: nil, len: 0)
            c.default_duration_ns = t.defaultDurationNs ?? Int64.min
            c.width = Int64(t.width)
            c.height = Int64(t.height)
            c.display_width = opt(t.displayWidth)
            c.display_height = opt(t.displayHeight)
            c.interlaced = Int64(t.interlaced)
            c.field_order = Int64(t.fieldOrder)
            c.sample_rate = t.sampleRate
            c.output_sample_rate = t.outputSampleRate ?? .nan
            c.channels = Int64(t.channels)
            c.bit_depth = opt(t.bitDepth)
            c.stripped_header = DovoBytes(ptr: nil, len: 0)
            c.codec_delay_ns = t.codecDelayNs
            c.colour_matrix = opt(t.colour.matrix)
            c.colour_transfer = opt(t.colour.transfer)
            c.colour_primaries = opt(t.colour.primaries)
            c.max_cll = opt(t.colour.maxCll)
            c.max_fall = opt(t.colour.maxFall)
            c.full_range = t.colour.fullRange ? 1 : 0
            c.mastering = mPtr
            c.mastering_len = mLen
            c.dolby_vision_type = DovoBytes(ptr: nil, len: 0)
            c.dolby_vision_record = DovoBytes(ptr: nil, len: 0)
            return withUnsafePointer(to: &c, body)
          }
        }
      }
    }
  }
}

// MARK: - Pixel Buffer Output

private protocol CoreVideoSample: FixedWidthInteger & UnsignedInteger & SIMDScalar {}
extension UInt8: CoreVideoSample {}
extension UInt16: CoreVideoSample {}

private final class CoreVideoPixelOutput {
  private struct AttachmentKey: Equatable {
    var primaries: Int?
    var transfer: Int?
    var matrix: Int?
    var fullRange = false
    var sarH = 0
    var sarV = 0
    var siting = 0
    var isRgb = false
  }

  private enum OutputKind {
    case biPlanar(bits: Int, shiftX: Int, shiftY: Int)
    case bgra
    case rgba64
  }

  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0
  private var poolFormat: OSType = 0
  private var poolKey = AttachmentKey()
  private var unsupported: Set<OSType> = []

  func make(from pic: DovoVideoPicture, track: MediaTrack) -> CVPixelBuffer? {
    let width = Int(pic.width), height = Int(pic.height)
    guard width > 0, height > 0, let yPtr = pic.y, let cbPtr = pic.cb, let crPtr = pic.cr else { return nil }
    let bitDepth = max(8, min(16, Int(pic.bit_depth)))
    let sx = Int(pic.chroma_shift_x), sy = Int(pic.chroma_shift_y)
    let isRgb = pic.is_rgb != 0
    let yStride = Int(pic.y_stride), cStride = Int(pic.c_stride)
    // The planes must hold every row the writers read (the core checks the same; this side never
    // reads past what it was told).
    guard sx <= 1, sy <= 1, !isRgb || (sx, sy) == (0, 0),
          Self.holds(Int(pic.y_len), stride: yStride, rows: height, row: width),
          Self.holds(Int(pic.c_len), stride: cStride, rows: (height + sy) >> sy, row: (width + sx) >> sx)
    else { return nil }

    let key = resolvedAttachments(pic: pic, track: track, width: width, height: height, isRgb: isRgb)
    for (format, kind) in candidates(bitDepth: bitDepth, shiftX: sx, shiftY: sy, rgb: isRgb, fullRange: key.fullRange) {
      var attached = key
      var remap = false
      if case .biPlanar(16, _, _) = kind, key.fullRange {
        remap = true
        attached.fullRange = false
      }
      guard let buffer = buffer(width: width, height: height, format: format, key: attached) else { continue }
      CVPixelBufferLockBaseAddress(buffer, [])
      defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
      let written: Bool
      if pic.is_u16 != 0 {
        let y = yPtr.assumingMemoryBound(to: UInt16.self)
        let cb = cbPtr.assumingMemoryBound(to: UInt16.self)
        let cr = crPtr.assumingMemoryBound(to: UInt16.self)
        written = write(kind: kind, y: y, cb: cb, cr: cr, yStride: yStride, cStride: cStride,
                        width: width, height: height, bitDepth: bitDepth, shiftX: sx, shiftY: sy,
                        fullToVideo: remap, to: buffer)
      } else {
        let y = yPtr.assumingMemoryBound(to: UInt8.self)
        let cb = cbPtr.assumingMemoryBound(to: UInt8.self)
        let cr = crPtr.assumingMemoryBound(to: UInt8.self)
        written = write(kind: kind, y: y, cb: cb, cr: cr, yStride: yStride, cStride: cStride,
                        width: width, height: height, bitDepth: bitDepth, shiftX: sx, shiftY: sy,
                        fullToVideo: remap, to: buffer)
      }
      guard written else { return nil }
      if Int32(pic.field_order) != Int32(DOVO_FIELD_PROGRESSIVE) {
        let topFirst = Int32(pic.field_order) == Int32(DOVO_FIELD_TOP_FIRST)
        CVBufferSetAttachment(buffer, kCVImageBufferFieldCountKey, 2 as CFNumber, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferFieldDetailKey,
                              topFirst ? kCVImageBufferFieldDetailSpatialFirstLineEarly
                                       : kCVImageBufferFieldDetailSpatialFirstLineLate,
                              .shouldPropagate)
      } else {
        CVBufferRemoveAttachment(buffer, kCVImageBufferFieldCountKey)
        CVBufferRemoveAttachment(buffer, kCVImageBufferFieldDetailKey)
      }
      return buffer
    }
    return nil
  }

  /// Whether a plane of [length] samples holds [rows] rows of [row] samples [stride] apart.
  private static func holds(_ length: Int, stride: Int, rows: Int, row: Int) -> Bool {
    guard stride >= row, rows > 0 else { return false }
    let (span, overflow) = (rows - 1).multipliedReportingOverflow(by: stride)
    return !overflow && span <= length - row
  }

  private func write<P: CoreVideoSample>(kind: OutputKind, y: UnsafePointer<P>, cb: UnsafePointer<P>, cr: UnsafePointer<P>,
                                         yStride: Int, cStride: Int, width: Int, height: Int, bitDepth: Int,
                                         shiftX: Int, shiftY: Int, fullToVideo: Bool, to buffer: CVPixelBuffer) -> Bool {
    switch kind {
    case let .biPlanar(bits, outShiftX, outShiftY):
      return writeBiPlanar(y: y, cb: cb, cr: cr, yStride: yStride, cStride: cStride, width: width, height: height,
                           bitDepth: bitDepth, shiftX: shiftX, shiftY: shiftY, bits: bits,
                           outShiftX: outShiftX, outShiftY: outShiftY, fullToVideo: fullToVideo, to: buffer)
    case .bgra:
      return writeRgb(gPlane: y, bPlane: cb, rPlane: cr, yStride: yStride, cStride: cStride,
                      width: width, height: height, bitDepth: bitDepth, wide: false, to: buffer)
    case .rgba64:
      return writeRgb(gPlane: y, bPlane: cb, rPlane: cr, yStride: yStride, cStride: cStride,
                      width: width, height: height, bitDepth: bitDepth, wide: true, to: buffer)
    }
  }

  private func buffer(width: Int, height: Int, format: OSType, key: AttachmentKey) -> CVPixelBuffer? {
    if unsupported.contains(format) { return nil }
    if pool == nil || width != poolWidth || height != poolHeight || format != poolFormat || key != poolKey {
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVBufferPropagatedAttachmentsKey: attachments(for: key, height: height),
      ]
      let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 4]
      var created: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                    attributes as CFDictionary, &created) == kCVReturnSuccess,
            let created else {
        unsupported.insert(format)
        pool = nil
        return nil
      }
      pool = created
      poolWidth = width
      poolHeight = height
      poolFormat = format
      poolKey = key
    }
    guard let pool else { return nil }
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess else { return nil }
    return out
  }

  private func resolvedAttachments(pic: DovoVideoPicture, track: MediaTrack, width: Int, height: Int,
                                   isRgb: Bool) -> AttachmentKey {
    let clean: (Int?) -> Int? = { v in (v != nil && v != 2) ? v : nil }
    let streamOpt: (Int64) -> Int? = { v in v == Int64.min ? nil : clean(Int(v)) }
    let primaries = clean(track.colour.primaries) ?? streamOpt(pic.colour_primaries)
    let transfer = clean(track.colour.transfer) ?? streamOpt(pic.colour_transfer)
    let matrix = isRgb ? nil : (clean(track.colour.matrix) ?? streamOpt(pic.colour_matrix))
    let fullRange = track.colour.fullRange || pic.full_range != 0
    var sarH = 0, sarV = 0
    let tw = track.width > 0 ? track.width : width
    let th = track.height > 0 ? track.height : height
    if let dw = track.displayWidth, let dh = track.displayHeight, dw > 0, dh > 0, dw * th != dh * tw {
      (sarH, sarV) = Self.reduced(dw * th, dh * tw)
    } else if pic.sar_h > 0, pic.sar_v > 0, pic.sar_h != pic.sar_v {
      (sarH, sarV) = Self.reduced(Int(pic.sar_h), Int(pic.sar_v))
    }
    return AttachmentKey(primaries: primaries, transfer: transfer, matrix: matrix, fullRange: fullRange,
                         sarH: sarH, sarV: sarV, siting: Int(pic.chroma_siting), isRgb: isRgb)
  }

  private func attachments(for key: AttachmentKey, height: Int) -> [CFString: Any] {
    var out: [CFString: Any] = [:]
    let hd = height > 576
    if let primaries = key.primaries {
      switch primaries {
      case 1: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_709_2
      case 5: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_EBU_3213
      case 6, 7: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_SMPTE_C
      case 9: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_2020
      case 12: out[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_P3_D65
      default: break
      }
    } else if !key.isRgb {
      out[kCVImageBufferColorPrimariesKey] = hd ? kCVImageBufferColorPrimaries_ITU_R_709_2
                                                : kCVImageBufferColorPrimaries_SMPTE_C
    }
    if let transfer = key.transfer {
      switch transfer {
      case 1, 6, 14, 15: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_709_2
      case 7: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_SMPTE_240M_1995
      case 13: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_sRGB
      case 16: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
      case 18: out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
      default: break
      }
    } else if !key.isRgb {
      out[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_709_2
    }
    if !key.isRgb {
      if let matrix = key.matrix {
        switch matrix {
        case 1: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case 5, 6: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case 7: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
        case 9, 10: out[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        default: break
        }
      } else {
        out[kCVImageBufferYCbCrMatrixKey] = hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                                              : kCVImageBufferYCbCrMatrix_ITU_R_601_4
      }
      let location: CFString
      switch Int32(key.siting) {
      case Int32(DOVO_CHROMA_SITING_CENTER): location = kCVImageBufferChromaLocation_Center
      case Int32(DOVO_CHROMA_SITING_TOP_LEFT): location = kCVImageBufferChromaLocation_TopLeft
      default: location = kCVImageBufferChromaLocation_Left
      }
      out[kCVImageBufferChromaLocationTopFieldKey] = location
      out[kCVImageBufferChromaLocationBottomFieldKey] = location
    }
    if key.sarH > 0, key.sarV > 0, key.sarH != key.sarV {
      out[kCVImageBufferPixelAspectRatioKey] = [
        kCVImageBufferPixelAspectRatioHorizontalSpacingKey: key.sarH,
        kCVImageBufferPixelAspectRatioVerticalSpacingKey: key.sarV,
      ]
    }
    return out
  }

  private func candidates(bitDepth: Int, shiftX: Int, shiftY: Int, rgb: Bool, fullRange: Bool) -> [(OSType, OutputKind)] {
    if rgb {
      return bitDepth > 8 ? [(kCVPixelFormatType_64RGBALE, .rgba64), (kCVPixelFormatType_32BGRA, .bgra)]
        : [(kCVPixelFormatType_32BGRA, .bgra)]
    }
    func format(_ bits: Int, _ sx: Int, _ sy: Int) -> OSType? {
      switch (bits, sx, sy, fullRange) {
      case (8, 1, 1, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      case (8, 1, 1, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      case (8, 1, 0, false): return kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
      case (8, 1, 0, true): return kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
      case (8, 0, 0, false): return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
      case (8, 0, 0, true): return kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
      case (10, 1, 1, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      case (10, 1, 1, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
      case (10, 1, 0, false): return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
      case (10, 1, 0, true): return kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
      case (10, 0, 0, false): return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
      case (10, 0, 0, true): return kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
      case (16, 1, 0, _): return kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange
      case (16, 0, 0, _): return kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange
      default: return nil
      }
    }
    let sx = shiftX == 0 ? 0 : 1
    let sy = sx == 0 ? 0 : (shiftY == 0 ? 0 : 1)
    var out: [(OSType, OutputKind)] = []
    func add(_ bits: Int, _ outSx: Int, _ outSy: Int) {
      if let f = format(bits, outSx, outSy) { out.append((f, .biPlanar(bits: bits, shiftX: outSx, shiftY: outSy))) }
    }
    if bitDepth > 10 { add(16, sx, 0) }
    add(bitDepth > 8 ? 10 : 8, sx, sy)
    if (sx, sy) != (1, 1) { add(bitDepth > 8 ? 10 : 8, 1, 1) }
    return out
  }

  private struct Conversion {
    let down: Int32
    let up: Int32
    let round: Int32
    let maxValue: Int32
    let remap: Int32
    let lumaScale: Int32
    let chromaScale: Int32
    let half: Int32

    init(bitDepth: Int, bits: Int, fullToVideo: Int32 = 0) {
      let kept = bits == 16 ? bitDepth : min(bitDepth, bits)
      down = Int32(bitDepth - kept)
      up = Int32(bits == 8 ? 0 : 16 - kept)
      round = down > 0 ? 1 << (down - 1) : 0
      maxValue = (1 << Int32(kept)) - 1
      remap = bits == 16 ? fullToVideo : 0
      let levels = Double((1 << bitDepth) - 1)
      lumaScale = Int32((56064 / levels * 32768).rounded())
      chromaScale = Int32(57344 >> bitDepth)
      half = Int32(1 << (bitDepth - 1))
    }

    var identity: Bool { down == 0 && up == 0 && remap == 0 }

    @inline(__always)
    func apply(_ v: SIMD8<Int32>) -> SIMD8<Int32> {
      if remap == 1 { return SIMD8(repeating: 4096) &+ ((v &* lumaScale &+ 16384) &>> 15) }
      if remap == 2 { return SIMD8(repeating: 32768) &+ ((v &- half) &* chromaScale) }
      if down == 0 { return v &<< up }
      return pointwiseMin((v &+ round) &>> down, SIMD8(repeating: maxValue)) &<< up
    }

    @inline(__always)
    func apply(_ v: Int32) -> Int32 {
      if remap == 1 { return 4096 + ((v * lumaScale + 16384) >> 15) }
      if remap == 2 { return 32768 + (v - half) * chromaScale }
      if down == 0 { return v << up }
      return min((v + round) >> down, maxValue) << up
    }
  }

  private static func bandCount(_ height: Int) -> Int {
    height >= 256 ? min(max(1, ProcessInfo.processInfo.activeProcessorCount), 8) : 1
  }

  @inline(__always)
  private static func load8<P: CoreVideoSample>(_ p: UnsafePointer<P>) -> SIMD8<Int32> {
    SIMD8<Int32>(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<P>.self))
  }

  @inline(__always)
  private static func store8<P: CoreVideoSample>(_ v: SIMD8<Int32>, _ p: UnsafeMutablePointer<P>) {
    UnsafeMutableRawPointer(p).storeBytes(of: SIMD8<P>(truncatingIfNeeded: v), as: SIMD8<P>.self)
  }

  private func writeBiPlanar<P: CoreVideoSample>(
    y yBase: UnsafePointer<P>, cb cbBase: UnsafePointer<P>, cr crBase: UnsafePointer<P>,
    yStride srcYStride: Int, cStride srcCStride: Int, width: Int, height: Int, bitDepth: Int,
    shiftX: Int, shiftY: Int, bits: Int, outShiftX: Int, outShiftY: Int, fullToVideo: Bool,
    to buffer: CVPixelBuffer
  ) -> Bool {
    guard let yRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let cRaw = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return false }
    let dstYStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let dstCStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let lumaConv = Conversion(bitDepth: bitDepth, bits: bits, fullToVideo: fullToVideo ? 1 : 0)
    let chromaConv = Conversion(bitDepth: bitDepth, bits: bits, fullToVideo: fullToVideo ? 2 : 0)
    let cw = (width + outShiftX) >> outShiftX
    let ch = (height + outShiftY) >> outShiftY
    let rowShift = max(0, shiftY - outShiftY)
    let pairX = outShiftX > shiftX, pairY = outShiftY > shiftY
    let lastChromaRow = max(0, ((height + shiftY) >> shiftY) - 1)
    let lastChromaColumn = max(0, ((width + shiftX) >> shiftX) - 1)
    let bands = Self.bandCount(height)
    let work: (Int) -> Void = { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for row in y0..<y1 {
        let src = yBase + row * srcYStride
        if bits == 8 {
          Self.lumaRow(src, (yRaw + row * dstYStride).assumingMemoryBound(to: UInt8.self), width, lumaConv)
        } else {
          Self.lumaRow(src, (yRaw + row * dstYStride).assumingMemoryBound(to: UInt16.self), width, lumaConv)
        }
      }
      let c0 = band * ch / bands, c1 = (band + 1) * ch / bands
      for row in c0..<c1 {
        let dst = cRaw + row * dstCStride
        if pairX || pairY {
          let r0 = pairY ? min(2 * row, lastChromaRow) : (row >> rowShift)
          let r1 = pairY ? min(2 * row + 1, lastChromaRow) : r0
          Self.reducedChromaRow(dst, bits: bits, cw,
                                cbBase + r0 * srcCStride, cbBase + r1 * srcCStride,
                                crBase + r0 * srcCStride, crBase + r1 * srcCStride,
                                pairX, lastChromaColumn, chromaConv)
        } else {
          let sRow = row >> rowShift
          let u = cbBase + sRow * srcCStride
          let v = crBase + sRow * srcCStride
          if bits == 8 {
            Self.interleave8(u, v, dst.assumingMemoryBound(to: UInt8.self), cw, chromaConv)
          } else {
            Self.interleave16(u, v, dst.assumingMemoryBound(to: UInt16.self), cw, chromaConv)
          }
        }
      }
    }
    if bands > 1 {
      DispatchQueue.concurrentPerform(iterations: bands, execute: work)
    } else {
      work(0)
    }
    return true
  }

  @inline(__always)
  private static func lumaRow<P: CoreVideoSample, O: CoreVideoSample>(
    _ src: UnsafePointer<P>, _ dst: UnsafeMutablePointer<O>, _ count: Int, _ conv: Conversion
  ) {
    if P.self == O.self && conv.identity {
      UnsafeMutableRawPointer(dst).copyMemory(from: src, byteCount: count * MemoryLayout<P>.stride)
      return
    }
    var x = 0
    while x + 8 <= count {
      store8(conv.apply(load8(src + x)), dst + x)
      x += 8
    }
    while x < count {
      dst[x] = O(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: src[x])))
      x += 1
    }
  }

  @inline(__always)
  private static func interleave8<P: CoreVideoSample>(
    _ u: UnsafePointer<P>, _ v: UnsafePointer<P>, _ dst: UnsafeMutablePointer<UInt8>, _ count: Int, _ conv: Conversion
  ) {
    var x = 0
    while x + 8 <= count {
      let cb = SIMD8<UInt16>(truncatingIfNeeded: conv.apply(load8(u + x)))
      let cr = SIMD8<UInt16>(truncatingIfNeeded: conv.apply(load8(v + x)))
      UnsafeMutableRawPointer(dst + 2 * x).storeBytes(of: cb | (cr &<< 8), as: SIMD8<UInt16>.self)
      x += 8
    }
    while x < count {
      dst[2 * x] = UInt8(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: u[x])))
      dst[2 * x + 1] = UInt8(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: v[x])))
      x += 1
    }
  }

  @inline(__always)
  private static func interleave16<P: CoreVideoSample>(
    _ u: UnsafePointer<P>, _ v: UnsafePointer<P>, _ dst: UnsafeMutablePointer<UInt16>, _ count: Int, _ conv: Conversion
  ) {
    var x = 0
    while x + 8 <= count {
      let cb = SIMD8<UInt32>(truncatingIfNeeded: conv.apply(load8(u + x)))
      let cr = SIMD8<UInt32>(truncatingIfNeeded: conv.apply(load8(v + x)))
      UnsafeMutableRawPointer(dst + 2 * x).storeBytes(of: cb | (cr &<< 16), as: SIMD8<UInt32>.self)
      x += 8
    }
    while x < count {
      dst[2 * x] = UInt16(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: u[x])))
      dst[2 * x + 1] = UInt16(truncatingIfNeeded: conv.apply(Int32(truncatingIfNeeded: v[x])))
      x += 1
    }
  }

  private static func reducedChromaRow<P: CoreVideoSample>(
    _ dst: UnsafeMutableRawPointer, bits: Int, _ count: Int,
    _ u0: UnsafePointer<P>, _ u1: UnsafePointer<P>,
    _ v0: UnsafePointer<P>, _ v1: UnsafePointer<P>,
    _ pairX: Bool, _ lastColumn: Int, _ conv: Conversion
  ) {
    @inline(__always) func sample(_ a: UnsafePointer<P>, _ b: UnsafePointer<P>, _ x: Int) -> Int32 {
      if pairX {
        // An odd width's last pair is its last sample twice.
        let x0 = 2 * x, x1 = min(2 * x + 1, lastColumn)
        let s = Int32(a[x0]) + Int32(a[x1]) + Int32(b[x0]) + Int32(b[x1])
        return (s + 2) >> 2
      }
      return (Int32(a[x]) + Int32(b[x]) + 1) >> 1
    }
    if bits == 8 {
      let d = dst.assumingMemoryBound(to: UInt8.self)
      for x in 0..<count {
        d[2 * x] = UInt8(truncatingIfNeeded: conv.apply(sample(u0, u1, x)))
        d[2 * x + 1] = UInt8(truncatingIfNeeded: conv.apply(sample(v0, v1, x)))
      }
    } else {
      let d = dst.assumingMemoryBound(to: UInt16.self)
      for x in 0..<count {
        d[2 * x] = UInt16(truncatingIfNeeded: conv.apply(sample(u0, u1, x)))
        d[2 * x + 1] = UInt16(truncatingIfNeeded: conv.apply(sample(v0, v1, x)))
      }
    }
  }

  private func writeRgb<P: CoreVideoSample>(
    gPlane: UnsafePointer<P>, bPlane: UnsafePointer<P>, rPlane: UnsafePointer<P>,
    yStride: Int, cStride: Int, width: Int, height: Int, bitDepth: Int, wide: Bool, to buffer: CVPixelBuffer
  ) -> Bool {
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let down = Int32(max(0, bitDepth - 8))
    let up = Int32(max(0, 16 - bitDepth)), back = Int32(max(0, 2 * bitDepth - 16))
    let bands = Self.bandCount(height)
    let work: (Int) -> Void = { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        let g = gPlane + y * yStride, b = bPlane + y * cStride, r = rPlane + y * cStride
        let row = base + y * stride
        var x = 0
        if wide {
          @inline(__always) func s16(_ v: SIMD8<Int32>) -> SIMD8<UInt64> {
            SIMD8<UInt64>(truncatingIfNeeded: (v &<< up) | (v &>> back))
          }
          let alpha = SIMD8<UInt64>(repeating: 0xFFFF << 48)
          while x + 8 <= width {
            let px = s16(Self.load8(r + x)) | (s16(Self.load8(g + x)) &<< 16)
              | (s16(Self.load8(b + x)) &<< 32) | alpha
            (row + 8 * x).storeBytes(of: px, as: SIMD8<UInt64>.self)
            x += 8
          }
          let d = row.assumingMemoryBound(to: UInt16.self)
          @inline(__always) func w(_ v: P) -> UInt16 {
            let i = Int32(v)
            return UInt16(truncatingIfNeeded: (i << up) | (i >> back))
          }
          while x < width {
            d[4 * x] = w(r[x]); d[4 * x + 1] = w(g[x]); d[4 * x + 2] = w(b[x]); d[4 * x + 3] = 0xFFFF
            x += 1
          }
        } else {
          let alpha = SIMD8<UInt32>(repeating: 0xFF00_0000)
          while x + 8 <= width {
            let px = SIMD8<UInt32>(truncatingIfNeeded: Self.load8(b + x) &>> down)
              | (SIMD8<UInt32>(truncatingIfNeeded: Self.load8(g + x) &>> down) &<< 8)
              | (SIMD8<UInt32>(truncatingIfNeeded: Self.load8(r + x) &>> down) &<< 16) | alpha
            (row + 4 * x).storeBytes(of: px, as: SIMD8<UInt32>.self)
            x += 8
          }
          let d = row.assumingMemoryBound(to: UInt8.self)
          while x < width {
            d[4 * x] = UInt8(truncatingIfNeeded: Int32(b[x]) >> down)
            d[4 * x + 1] = UInt8(truncatingIfNeeded: Int32(g[x]) >> down)
            d[4 * x + 2] = UInt8(truncatingIfNeeded: Int32(r[x]) >> down)
            d[4 * x + 3] = 0xFF
            x += 1
          }
        }
      }
    }
    if bands > 1 {
      DispatchQueue.concurrentPerform(iterations: bands, execute: work)
    } else {
      work(0)
    }
    return true
  }

  private static func reduced(_ h: Int, _ v: Int) -> (h: Int, v: Int) {
    var a = h, b = v
    while b != 0 { (a, b) = (b, a % b) }
    let g = max(a, 1)
    return (h / g, v / g)
  }
}
