// OWNER: NAT-05
//
// Subtitles burnt into Dolby Vision profile 5 video on the TV (AirPlay, NativeHlsBurn.swift).
//
// A profile 5 picture is not Y'CbCr: its samples are a reshaped IPT-PQ-c2 signal, and only a Dolby
// Vision display turns them into colour, per frame, with the reshaping curves and colour matrices of
// the frame's RPU (reference processing unit, the NAL unit of type 62 at the end of each access
// unit). So the burn variant keeps the stream Dolby Vision: the base layer is decoded as plain HEVC,
// the subtitle is written into its samples as the codewords the TV will turn back into the
// subtitle's colour, the pictures are re-encoded and each frame's RPU is put back unchanged.
//
// The colour of a subtitle sample goes the display's way backwards: sRGB at the graphics white of
// ITU-R BT.2408 (203 cd/m²) → linear BT.2020 → LMS (the RPU's LMS matrix after the BT.2020
// Hunt-Pointer-Estevez transform) → PQ → I'P'T' (the inverse of the RPU's non-linear matrix, plus its
// offsets) → base layer codewords (the inverse of the frame's reshaping: each polynomial or
// multivariate (MMR) piece solved for the codeword it maps to the wanted value).

import CoreVideo
import Foundation

/// The parts of a Dolby Vision RPU that map base layer codewords to colour.
struct DolbyVisionRpu {
  /// One piece of a component's reshaping curve: a polynomial in the component itself, or a
  /// multivariate polynomial in all three (constant, then per order the 7 terms y, u, v, yu, yv,
  /// uv, yuv raised to that order).
  enum Piece: Equatable {
    case polynomial([Double])
    case mmr(constant: Double, terms: [[Double]])
  }

  struct Curve: Equatable {
    /// Normalised (0…1) piece boundaries, ascending.
    var pivots: [Double]
    var pieces: [Piece]
  }

  var baseBitDepth = 10
  var curves: [Curve] = []
  /// I'P'T' → L'M'S' (row-major) and the offsets subtracted from I'P'T' first.
  var nonlinear: [Double] = []
  var nonlinearOffset: [Double] = []
  /// LMS → the LMS the BT.2020 Hunt-Pointer-Estevez transform takes (row-major).
  var linear: [Double] = []

  // MARK: Reshaping

  /// The reshaped signal (normalised) of normalised base codewords (y, u, v).
  func reshape(_ s: SIMD3<Double>) -> SIMD3<Double> {
    var out = SIMD3<Double>.zero
    for c in 0..<3 { out[c] = component(c, s) }
    return out
  }

  private func component(_ c: Int, _ s: SIMD3<Double>) -> Double {
    let curve = curves[c]
    let x = min(max(s[c], 0), 1)
    var i = 0
    while i + 1 < curve.pieces.count, x >= curve.pivots[i + 1] { i += 1 }
    var v: Double
    switch curve.pieces[i] {
    case .polynomial(let k):
      v = 0
      for p in k.indices.reversed() { v = v * x + k[p] }
    case .mmr(let constant, let terms):
      let y = min(max(s[0], 0), 1), u = min(max(s[1], 0), 1), w = min(max(s[2], 0), 1)
      let base = [y, u, w, y * u, y * w, u * w, y * u * w]
      v = constant
      var power = base
      for order in terms.indices {
        if order > 0 { for k in 0..<7 { power[k] *= base[k] } }
        for k in 0..<7 { v += terms[order][k] * power[k] }
      }
    }
    return min(max(v, curve.pivots.first ?? 0), curve.pivots.last ?? 1)
  }

  /// The normalised base codewords whose reshaped signal is closest to [target]: each
  /// polynomial component searched over every codeword, multivariate components refined by
  /// Newton steps from there.
  func codewords(for target: SIMD3<Double>) -> SIMD3<Double> {
    let top = Double((1 << baseBitDepth) - 1)
    var s = target
    var polynomial = [true, true, true]
    for c in 0..<3 {
      if curves[c].pieces.contains(where: { if case .mmr = $0 { return true } else { return false } }) {
        polynomial[c] = false
        continue
      }
      var best = (error: Double.infinity, code: 0.0)
      var probe = s
      for code in 0...Int(top) {
        probe[c] = Double(code) / top
        let e = abs(component(c, probe) - target[c])
        if e < best.error { best = (e, probe[c]) }
      }
      s[c] = best.code
    }
    if polynomial.contains(false) {
      for _ in 0..<24 {
        let f = reshape(s) - target
        var jacobian = [[Double]](repeating: [0, 0, 0], count: 3)
        let h = 1 / top
        for j in 0..<3 where !polynomial[j] {
          var t = s
          t[j] = min(t[j] + h, 1)
          let step = t[j] - s[j]
          guard step > 0 else { continue }
          let g = reshape(t) - target
          for i in 0..<3 { jacobian[i][j] = (g[i] - f[i]) / step }
        }
        // Solve only for the multivariate components (the polynomial ones are fixed above).
        let free = (0..<3).filter { !polynomial[$0] }
        guard let delta = Self.solve(jacobian, f, free) else { break }
        var moved = 0.0
        for (k, j) in free.enumerated() {
          let next = min(max(s[j] - delta[k], 0), 1)
          moved = max(moved, abs(next - s[j]))
          s[j] = next
        }
        if moved < 0.25 / top { break }
      }
    }
    return SIMD3((s.x * top).rounded() / top, (s.y * top).rounded() / top, (s.z * top).rounded() / top)
  }

  /// Least-squares step for the [free] unknowns of J · d = f.
  private static func solve(_ j: [[Double]], _ f: SIMD3<Double>, _ free: [Int]) -> [Double]? {
    let n = free.count
    var a = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
    var b = [Double](repeating: 0, count: n)
    for r in 0..<n {
      for c in 0..<n { for i in 0..<3 { a[r][c] += j[i][free[r]] * j[i][free[c]] } }
      for i in 0..<3 { b[r] += j[i][free[r]] * f[i] }
    }
    // Gaussian elimination with partial pivoting.
    for col in 0..<n {
      guard let p = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[p][col]) > 1e-12 else { return nil }
      a.swapAt(col, p)
      b.swapAt(col, p)
      for r in (col + 1)..<n where r < n {
        let m = a[r][col] / a[col][col]
        for c in col..<n { a[r][c] -= m * a[col][c] }
        b[r] -= m * b[col]
      }
    }
    var x = [Double](repeating: 0, count: n)
    for r in stride(from: n - 1, through: 0, by: -1) {
      var v = b[r]
      for c in (r + 1)..<n where c < n { v -= a[r][c] * x[c] }
      x[r] = v / a[r][r]
    }
    return x
  }

  // MARK: Colour

  /// BT.2020 linear RGB → the Hunt-Pointer-Estevez LMS that Dolby Vision is referred to: the HPE
  /// matrix (XYZ → LMS) times BT.2020's RGB → XYZ for its primaries and D65 white.
  private static let rgbToHpe: [Double] = [0.440797, 0.535359, 0.023820, 0.161981, 0.758627, 0.079374, 0, 0.025776, 0.974196]
  /// BT.709 linear RGB → BT.2020 linear RGB (ITU-R BT.2087).
  private static let bt709To2020: [Double] = [0.6274, 0.3293, 0.0433, 0.0691, 0.9195, 0.0114, 0.0164, 0.0880, 0.8956]

  /// The reshaped signal (normalised I'P'T') of an sRGB colour (0…1 per channel) shown with its
  /// white at [whiteNits].
  func signal(srgb: SIMD3<Double>, whiteNits: Double = 203) -> SIMD3<Double> {
    let linear709 = SIMD3(Self.srgbToLinear(srgb.x), Self.srgbToLinear(srgb.y), Self.srgbToLinear(srgb.z))
    let rgb2020 = Self.apply(Self.bt709To2020, linear709) * (whiteNits / 10000)
    let hpe = Self.apply(Self.rgbToHpe, rgb2020)
    guard let lmsFromHpe = Self.inverse(linear), let pqToIpt = Self.inverse(nonlinear) else { return SIMD3(0, 0.5, 0.5) }
    let lms = Self.apply(lmsFromHpe, hpe)
    let pq = SIMD3(Self.pq(lms.x), Self.pq(lms.y), Self.pq(lms.z))
    return Self.apply(pqToIpt, pq) + SIMD3(nonlinearOffset[0], nonlinearOffset[1], nonlinearOffset[2])
  }

  /// The inverse of [signal]: the BT.2020 linear RGB (1 = 10000 cd/m²) a reshaped signal shows.
  func linearBt2020(fromSignal ipt: SIMD3<Double>) -> SIMD3<Double>? {
    guard let hpeToRgb = Self.inverse(Self.rgbToHpe) else { return nil }
    let pq = Self.apply(nonlinear, ipt - SIMD3(nonlinearOffset[0], nonlinearOffset[1], nonlinearOffset[2]))
    let lms = SIMD3(Self.pqToLinear(pq.x), Self.pqToLinear(pq.y), Self.pqToLinear(pq.z))
    return Self.apply(hpeToRgb, Self.apply(linear, lms))
  }

  static func srgbToLinear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

  private static let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
  private static let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32

  /// SMPTE ST 2084: linear (1 = 10000 cd/m²) to PQ.
  static func pq(_ v: Double) -> Double {
    let p = pow(max(v, 0), m1)
    return pow((c1 + c2 * p) / (1 + c3 * p), m2)
  }

  static func pqToLinear(_ e: Double) -> Double {
    let p = pow(max(e, 0), 1 / m2)
    return pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
  }

  private static func apply(_ m: [Double], _ v: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z, m[3] * v.x + m[4] * v.y + m[5] * v.z, m[6] * v.x + m[7] * v.y + m[8] * v.z)
  }

  private static func inverse(_ m: [Double]) -> [Double]? {
    guard m.count == 9 else { return nil }
    let det = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
    guard abs(det) > 1e-12 else { return nil }
    return [
      (m[4] * m[8] - m[5] * m[7]) / det, (m[2] * m[7] - m[1] * m[8]) / det, (m[1] * m[5] - m[2] * m[4]) / det,
      (m[5] * m[6] - m[3] * m[8]) / det, (m[0] * m[8] - m[2] * m[6]) / det, (m[2] * m[3] - m[0] * m[5]) / det,
      (m[3] * m[7] - m[4] * m[6]) / det, (m[1] * m[6] - m[0] * m[7]) / det, (m[0] * m[4] - m[1] * m[3]) / det,
    ]
  }
}

/// Reads the RPUs of a stream in order (an RPU may reuse the mapping or colour matrices of an
/// earlier one).
struct DolbyVisionRpuReader {
  private var mappings: [Int: (pivots: [[Double]], pieces: [[DolbyVisionRpu.Piece]], depth: Int)] = [:]
  private var colour: (nonlinear: [Double], offset: [Double], linear: [Double])?

  /// The RPU of NAL unit [nal] (from its two-byte header on, emulation prevention bytes in place),
  /// or nil when it isn't one this reader understands.
  mutating func read(nal: [UInt8]) -> DolbyVisionRpu? {
    guard nal.count > 8, nal[0] >> 1 & 0x3F == 62 else { return nil }
    // Unescape (00 00 03 → 00 00) and drop the header, then the 0x19 prefix and trailing zeros.
    var bytes: [UInt8] = []
    bytes.reserveCapacity(nal.count)
    var zeros = 0
    for b in nal.dropFirst(2) {
      if zeros >= 2, b == 3 {
        zeros = 0
        continue
      }
      bytes.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    guard bytes.first == 0x19 else { return nil }
    bytes.removeFirst()
    while bytes.last == 0 { bytes.removeLast() }
    guard bytes.last == 0x80 else { return nil }
    var r = NativeBits(bytes)
    func ue() -> Int {
      var leading = 0
      while r.read(1) == 0, leading < 32 { leading += 1 }
      return leading == 0 ? 0 : (1 << leading) - 1 + Int(r.read(leading))
    }
    func se() -> Int {
      let k = ue()
      return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
    }
    guard r.read(6) == 2 else { return nil }                 // rpu_type
    let format = Int(r.read(11))
    r.skip(8)                                                 // vdr_rpu_profile, vdr_rpu_level
    guard r.bit(), format & 0x700 == 0 else { return nil }   // vdr_seq_info_present
    r.skip(1)                                                 // chroma_resampling_explicit_filter_flag
    let coefficientType = Int(r.read(2))
    guard coefficientType <= 1 else { return nil }
    let denominator = coefficientType == 0 ? ue() : 32
    guard (13...32).contains(denominator) else { return nil }
    r.skip(2 + 1)                                             // vdr_rpu_normalized_idc, bl_video_full_range_flag
    let baseDepth = ue() + 8
    let elDepth = (ue() & 0xFF) + 8
    _ = ue()                                                  // vdr_bit_depth_minus8
    guard (8...16).contains(baseDepth), (8...16).contains(elDepth) else { return nil }
    r.skip(1)                                                 // spatial_resampling_filter_flag
    let dmCompression = Int(r.read(3))
    r.skip(1)                                                 // el_spatial_resampling_filter_flag
    let noResidual = r.bit()
    let dmPresent = r.bit()
    guard dmCompression == 0 else { return nil }
    func coefficient() -> Double {
      if coefficientType == 1 { return Double(Float(bitPattern: r.read(32))) }
      let whole = se()
      let fraction = Int(r.read(denominator))
      return Double(whole) + Double(fraction) / Double(UInt64(1) << UInt64(denominator))
    }
    var mapping: (pivots: [[Double]], pieces: [[DolbyVisionRpu.Piece]], depth: Int)
    if r.bit() {                                              // use_prev_vdr_rpu
      guard let previous = mappings[ue()] ?? mappings[0] else { return nil }
      mapping = previous
    } else {
      let id = ue()
      _ = ue()                                                // mapping_color_space
      _ = ue()                                                // mapping_chroma_format_idc
      let top = Double((1 << baseDepth) - 1)
      var pivots: [[Double]] = []
      for _ in 0..<3 {
        let count = ue() + 2
        guard count <= 9 else { return nil }
        var pivot = 0, list: [Double] = []
        for _ in 0..<count {
          pivot += Int(r.read(baseDepth))
          list.append(Double(min(pivot, 0xFFFF)) / top)
        }
        pivots.append(list)
      }
      // Residual (enhancement layer) quantisation never occurs in profile 5.
      guard noResidual else { return nil }
      _ = ue()                                                // num_x_partitions_minus1
      _ = ue()                                                // num_y_partitions_minus1
      var pieces: [[DolbyVisionRpu.Piece]] = []
      for c in 0..<3 {
        var list: [DolbyVisionRpu.Piece] = []
        for _ in 0..<(pivots[c].count - 1) {
          switch ue() {
          case 0:
            let order = ue() + 1
            guard order <= 2 else { return nil }
            if order == 1, r.bit() { return nil }             // linear_interp_flag: undocumented
            list.append(.polynomial((0...order).map { _ in coefficient() }))
          case 1:
            let order = Int(r.read(2)) + 1
            guard order <= 3 else { return nil }
            let constant = coefficient()
            let terms = (0..<order).map { _ in (0..<7).map { _ in coefficient() } }
            list.append(.mmr(constant: constant, terms: terms))
          default:
            return nil
          }
        }
        pieces.append(list)
      }
      mapping = (pivots, pieces, baseDepth)
      mappings[id] = mapping
    }
    if dmPresent {
      _ = ue()                                                // affected_dm_metadata_id
      _ = ue()                                                // current_dm_metadata_id
      _ = ue()                                                // scene_refresh_flag
      let nonlinear = (0..<9).map { _ in Double(r.readSigned(16)) / 8192 }
      let offset = (0..<3).map { _ in Double(r.read(32)) / Double(1 << 28) }
      let linear = (0..<9).map { _ in Double(r.readSigned(16)) / 16384 }
      colour = (nonlinear, offset, linear)
    }
    guard r.bitsLeft >= 0, let colour else { return nil }
    var rpu = DolbyVisionRpu()
    rpu.baseBitDepth = mapping.depth
    rpu.curves = (0..<3).map { DolbyVisionRpu.Curve(pivots: mapping.pivots[$0], pieces: mapping.pieces[$0]) }
    rpu.nonlinear = colour.nonlinear
    rpu.nonlinearOffset = colour.offset
    rpu.linear = colour.linear
    return rpu
  }
}

/// Writes a subtitle into the base layer of a Dolby Vision profile 5 picture.
enum DolbyVisionBurn {
  /// Draws [subtitle] (BGRA, premultiplied sRGB, the picture's size) into [picture] (4:2:0
  /// 10-bit bi-planar, full range, as decoded) with the codewords [rpu] maps to each sample's
  /// colour, blended by the subtitle's alpha in the codeword domain.
  static func compose(_ subtitle: CVPixelBuffer, into picture: CVPixelBuffer, rpu: DolbyVisionRpu) {
    let width = min(CVPixelBufferGetWidth(subtitle), CVPixelBufferGetWidth(picture))
    let height = min(CVPixelBufferGetHeight(subtitle), CVPixelBufferGetHeight(picture))
    CVPixelBufferLockBaseAddress(subtitle, .readOnly)
    CVPixelBufferLockBaseAddress(picture, [])
    defer {
      CVPixelBufferUnlockBaseAddress(picture, [])
      CVPixelBufferUnlockBaseAddress(subtitle, .readOnly)
    }
    guard let src = CVPixelBufferGetBaseAddress(subtitle)?.assumingMemoryBound(to: UInt8.self),
          let lumaBase = CVPixelBufferGetBaseAddressOfPlane(picture, 0),
          let chromaBase = CVPixelBufferGetBaseAddressOfPlane(picture, 1) else { return }
    let srcStride = CVPixelBufferGetBytesPerRow(subtitle)
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(picture, 1)
    let top = Double((1 << rpu.baseBitDepth) - 1)
    var cache: [UInt32: SIMD3<Double>] = [:]
    func target(_ b: UInt8, _ g: UInt8, _ r: UInt8, _ a: UInt8) -> SIMD3<Double> {
      // Un-premultiply, then the codewords for that colour (the same colours repeat: cached).
      let s = Double(a)
      let rgb = SIMD3(Double(r) / s, Double(g) / s, Double(b) / s)
      let key = UInt32(min(255, Int((rgb.x * 255).rounded()))) << 16 | UInt32(min(255, Int((rgb.y * 255).rounded()))) << 8
        | UInt32(min(255, Int((rgb.z * 255).rounded())))
      if let known = cache[key] { return known }
      let made = rpu.codewords(for: rpu.signal(srgb: SIMD3(min(rgb.x, 1), min(rgb.y, 1), min(rgb.z, 1)))) * top
      cache[key] = made
      return made
    }
    // Chroma sample by chroma sample: the four luma samples under it.
    for cy in 0..<(height / 2) {
      let chroma = (chromaBase + cy * chromaStride).assumingMemoryBound(to: UInt16.self)
      for cx in 0..<(width / 2) {
        var alphaSum = 0.0, uSum = 0.0, vSum = 0.0
        for dy in 0..<2 {
          let y = cy * 2 + dy
          let row = src + y * srcStride
          let luma = (lumaBase + y * lumaStride).assumingMemoryBound(to: UInt16.self)
          for dx in 0..<2 {
            let x = cx * 2 + dx
            let p = row + x * 4
            let a = p[3]
            guard a > 0 else { continue }
            let t = target(p[0], p[1], p[2], a)
            let alpha = Double(a) / 255
            let old = Double(luma[x] >> 6)
            luma[x] = UInt16(min(max((old * (1 - alpha) + t.x * alpha).rounded(), 0), top)) << 6
            alphaSum += alpha
            uSum += t.y * alpha
            vSum += t.z * alpha
          }
        }
        guard alphaSum > 0 else { continue }
        let coverage = alphaSum / 4
        let u = uSum / alphaSum, v = vSum / alphaSum
        let oldU = Double(chroma[cx * 2] >> 6), oldV = Double(chroma[cx * 2 + 1] >> 6)
        chroma[cx * 2] = UInt16(min(max((oldU * (1 - coverage) + u * coverage).rounded(), 0), top)) << 6
        chroma[cx * 2 + 1] = UInt16(min(max((oldV * (1 - coverage) + v * coverage).rounded(), 0), top)) << 6
      }
    }
  }

  /// The RPU NAL units (type 62) of a length-prefixed access unit.
  static func rpuUnits(_ sample: Data, lengthSize: Int) -> [Data] {
    var out: [Data] = []
    sample.withUnsafeBytes { raw in
      for unit in AnnexB.lengthPrefixedUnits(raw, lengthSize: lengthSize) where !unit.isEmpty {
        if raw[unit.lowerBound] >> 1 & 0x3F == 62 { out.append(Data(raw[unit])) }
      }
    }
    return out
  }
}
