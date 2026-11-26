// OWNER: NAT-08
//
// The headers of Dovo's MPEG-4 Part 2 / H.263 decoder (Mpeg4VideoDecoder):
//
// - ISO/IEC 14496-2 §6.2: visual object sequence and visual object (profile, colour), video object
//   layer (size, time base, interlace, sprites / global motion compensation, quantisation type and
//   matrices, quarter sample, complexity estimation, resync markers, data partitioning) and the
//   video object plane (VOP) header with its sprite trajectory, and the video packet header that
//   follows each resync marker.
// - ITU-T H.263 §5.1: the picture header (baseline, and PLUSPTYPE pictures that use no optional
//   mode) and the GOB header.
// - The H.263 variant of Flash video (FLV codec id 2): its own picture header and escape coding.

import Foundation

enum M4vVopType: Int {
  case i = 0, p = 1, b = 2, s = 3
}

/// A video object layer (14496-2 §6.2.3), or the fixed layer an H.263 picture implies.
struct M4vVol {
  enum Sprite: Int { case none = 0, staticSprite = 1, gmc = 2 }

  struct Complexity {
    var method = 0
    var shape = [Bool](repeating: false, count: 6) // opaque, transparent, intra_cae, inter_cae, no_update, upsampling
    var intraBlocks = false, interBlocks = false, inter4vBlocks = false, notCodedBlocks = false
    var dctCoefs = false, dctLines = false, vlcSymbols = false, vlcBits = false
    var apm = false, npm = false, interpolateMcQ = false, forwBackMcQ = false, halfpel2 = false, halfpel4 = false
    var sadct = false, quarterpel = false
  }

  var verid = 1
  var objectType = 1
  var parWidth = 1
  var parHeight = 1
  var lowDelay = false
  /// vol_control_parameters were present (low_delay among them).
  var controlParameters = false
  var shape = 0
  var timeResolution = 0
  var timeIncrementBits = 1
  var fixedRate = false
  var fixedIncrement = 0
  var width = 0
  var height = 0
  var interlaced = false
  var sprite = Sprite.none
  var warpingPoints = 0
  var warpingAccuracy = 0
  var brightnessChange = false
  var quantPrecision = 5
  var bitsPerPixel = 8
  var mpegQuant = false
  /// Raster-order matrices of MPEG quantisation.
  var intraMatrix = M4vTables.defaultIntraMatrix
  var interMatrix = M4vTables.defaultInterMatrix
  var quarterSample = false
  var complexity: Complexity?
  var resyncMarkers = false
  var dataPartitioned = false
  var reversibleVlc = false
  var newpred = false
  var reducedResolution = false
  var scalable = false
  var fullRange = false
  var colour = MediaColour()

  /// The H.263 / short-header layer: rectangular, 29.97 Hz time base, no optional tools.
  static func shortHeader(width: Int, height: Int) -> M4vVol {
    var v = M4vVol()
    v.width = width
    v.height = height
    v.lowDelay = true
    v.timeResolution = 30000
    v.timeIncrementBits = 15
    return v
  }

  /// Whether the layer uses only tools the decoder implements.
  var isSupported: Bool {
    shape == 0 && sprite != .staticSprite && !scalable && bitsPerPixel == 8 && width > 0 && height > 0
      && width <= 4096 && height <= 4096
  }

  /// Whether a hardware MPEG-4 Visual decoder (Simple profile tools only) can take the stream.
  var isSimpleProfile: Bool {
    objectType == 1 && !interlaced && sprite == .none && !mpegQuant && !quarterSample && lowDelay && !newpred
      && !reducedResolution && complexity == nil
  }

  /// Parses a video_object_layer() whose start code (0x20…0x2F) [r] has just passed; [verid] comes
  /// from the visual object header.
  static func parse(_ r: inout M4vBitReader, visualVerid: Int = 1) -> M4vVol? {
    var v = M4vVol()
    v.verid = visualVerid
    r.skip(1) // random_accessible_vol
    v.objectType = r.read(8)
    if r.flag() {
      v.verid = r.read(4)
      r.skip(3)
    }
    let aspect = r.read(4)
    switch aspect {
    case 2: (v.parWidth, v.parHeight) = (12, 11)
    case 3: (v.parWidth, v.parHeight) = (10, 11)
    case 4: (v.parWidth, v.parHeight) = (16, 11)
    case 5: (v.parWidth, v.parHeight) = (40, 33)
    case 15:
      v.parWidth = max(r.read(8), 1)
      v.parHeight = max(r.read(8), 1)
    default: break
    }
    if r.flag() { // vol_control_parameters
      v.controlParameters = true
      r.skip(2) // chroma_format
      v.lowDelay = r.flag()
      if r.flag() { r.skip(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1) }
    }
    v.shape = r.read(2)
    if v.shape == 3, v.verid != 1 { r.skip(4) }
    r.marker()
    v.timeResolution = r.read(16)
    r.marker()
    var bits = 1
    while (1 << bits) < v.timeResolution { bits += 1 }
    v.timeIncrementBits = bits
    v.fixedRate = r.flag()
    if v.fixedRate { v.fixedIncrement = r.read(bits) }
    guard v.shape != 2 else { return v } // binary only: no texture
    if v.shape == 0 {
      r.marker()
      v.width = r.read(13)
      r.marker()
      v.height = r.read(13)
      r.marker()
    }
    v.interlaced = r.flag()
    r.skip(1) // obmc_disable
    v.sprite = Sprite(rawValue: r.read(v.verid == 1 ? 1 : 2)) ?? .none
    if v.sprite != .none {
      if v.sprite != .gmc { r.skip(13 + 1 + 13 + 1 + 13 + 1 + 13 + 1) }
      v.warpingPoints = r.read(6)
      v.warpingAccuracy = r.read(2)
      v.brightnessChange = r.flag()
      if v.sprite != .gmc { r.skip(1) }
    }
    if v.verid != 1, v.shape != 0 { r.skip(1) }
    if r.flag() { // not_8_bit
      v.quantPrecision = r.read(4)
      v.bitsPerPixel = r.read(4)
    }
    if v.shape == 3 { r.skip(3) }
    v.mpegQuant = r.flag()
    if v.mpegQuant {
      if r.flag() { v.intraMatrix = readMatrix(&r, fallback: M4vTables.defaultIntraMatrix) }
      if r.flag() { v.interMatrix = readMatrix(&r, fallback: M4vTables.defaultInterMatrix) }
      if v.shape == 3 { return nil }
    }
    if v.verid != 1 { v.quarterSample = r.flag() }
    if !r.flag() { v.complexity = readComplexity(&r) }
    v.resyncMarkers = !r.flag()
    v.dataPartitioned = r.flag()
    if v.dataPartitioned { v.reversibleVlc = r.flag() }
    if v.verid != 1 {
      v.newpred = r.flag()
      if v.newpred { r.skip(3) }
      v.reducedResolution = r.flag()
    }
    v.scalable = r.flag()
    return r.overrun ? nil : v
  }

  /// A quantiser matrix in zigzag order, ended early by a 0 (the last value then repeats).
  private static func readMatrix(_ r: inout M4vBitReader, fallback: [UInt8]) -> [UInt8] {
    var m = fallback
    var last = 0
    for i in 0..<64 {
      let value = r.read(8)
      if value == 0 {
        for j in i..<64 { m[Int(M4vTables.zigzag[j])] = UInt8(last) }
        break
      }
      last = value
      m[Int(M4vTables.zigzag[i])] = UInt8(value)
    }
    return m
  }

  private static func readComplexity(_ r: inout M4vBitReader) -> Complexity {
    var c = Complexity()
    c.method = r.read(2)
    if c.method < 2 {
      if !r.flag() { for k in 0..<6 { c.shape[k] = r.flag() } }
      if !r.flag() {
        c.intraBlocks = r.flag()
        c.interBlocks = r.flag()
        c.inter4vBlocks = r.flag()
        c.notCodedBlocks = r.flag()
      }
      r.marker()
      if !r.flag() {
        c.dctCoefs = r.flag()
        c.dctLines = r.flag()
        c.vlcSymbols = r.flag()
        c.vlcBits = r.flag()
      }
      if !r.flag() {
        c.apm = r.flag()
        c.npm = r.flag()
        c.interpolateMcQ = r.flag()
        c.forwBackMcQ = r.flag()
        c.halfpel2 = r.flag()
        c.halfpel4 = r.flag()
      }
      r.marker()
      if c.method == 1, !r.flag() {
        c.sadct = r.flag()
        c.quarterpel = r.flag()
      }
    }
    return c
  }

  /// Skips the complexity estimates a VOP header carries for [type].
  func skipComplexity(_ r: inout M4vBitReader, type: M4vVopType) {
    guard let c = complexity, c.method == 0 else { return }
    var fields: [Bool] = []
    let texture = [c.intraBlocks, c.notCodedBlocks, c.dctCoefs, c.dctLines, c.vlcSymbols]
    switch type {
    case .i:
      fields = c.shape + texture
      for f in fields where f { r.skip(8) }
      if c.vlcBits { r.skip(4) }
      if c.sadct { r.skip(8) }
      return
    case .p, .b:
      fields = c.shape + texture
      for f in fields where f { r.skip(8) }
      if c.vlcBits { r.skip(4) }
      var motion = [c.interBlocks, c.inter4vBlocks, c.apm, c.npm, c.forwBackMcQ, c.halfpel2, c.halfpel4]
      if type == .b { motion.append(c.interpolateMcQ) }
      motion += [c.sadct, c.quarterpel]
      for f in motion where f { r.skip(8) }
    case .s:
      guard sprite == .staticSprite else { return }
      for f in texture where f { r.skip(8) }
      if c.vlcBits { r.skip(4) }
      for f in [c.interBlocks, c.inter4vBlocks, c.apm, c.npm, c.forwBackMcQ, c.halfpel2, c.halfpel4, c.interpolateMcQ]
      where f { r.skip(8) }
    }
  }

  /// Bits of macroblock_number in a video packet header for [count] macroblocks.
  static func macroblockNumberBits(_ count: Int) -> Int {
    var bits = 1
    while (1 << bits) < count { bits += 1 }
    return bits
  }
}

/// One video object plane header (14496-2 §6.2.5), or an H.263 picture header in the same terms.
struct M4vVop {
  var type = M4vVopType.i
  var moduloTimeBase = 0
  var timeIncrement = 0
  var coded = true
  var rounding = 0
  var intraDcThreshold = 0
  var topFieldFirst = true
  var alternateVerticalScan = false
  /// Sprite trajectory: up to four warping point displacements in half samples.
  var warp: [(du: Int, dv: Int)] = []
  var quant = 1
  var fcodeForward = 1
  var fcodeBackward = 1
  var reducedResolution = false
  /// H.263: GOB headers may follow; the GOB height in macroblock rows.
  var gobRows = 0
  /// Flash video H.263: 0 (H.263 escapes) or 1 (7- or 11-bit escape levels); −1 for others.
  var flashVersion = -1
  /// H.263 frames a decoder may drop (Flash video "disposable" inter frames).
  var droppable = false

  static func parse(_ r: inout M4vBitReader, vol: M4vVol) -> M4vVop? {
    var v = M4vVop()
    guard let type = M4vVopType(rawValue: r.read(2)) else { return nil }
    v.type = type
    while r.flag() {
      v.moduloTimeBase += 1
      if r.overrun { return nil }
    }
    r.marker()
    v.timeIncrement = r.read(vol.timeIncrementBits)
    r.marker()
    v.coded = r.flag()
    guard v.coded else { return v }
    if vol.newpred {
      let bits = min(vol.timeIncrementBits + 3, 15)
      r.skip(bits)
      if r.flag() { r.skip(bits) }
      r.marker()
    }
    if type == .p || (type == .s && vol.sprite == .gmc) { v.rounding = r.read(1) }
    if vol.reducedResolution, type == .p || type == .i { v.reducedResolution = r.flag() }
    vol.skipComplexity(&r, type: type)
    v.intraDcThreshold = r.read(3)
    if vol.interlaced {
      v.topFieldFirst = r.flag()
      v.alternateVerticalScan = r.flag()
    }
    if type == .s, vol.sprite != .none {
      if vol.warpingPoints > 0 { v.warp = readTrajectory(&r, points: vol.warpingPoints) }
      if vol.brightnessChange { return nil }
    }
    v.quant = r.read(vol.quantPrecision)
    guard v.quant > 0 else { return nil }
    if type != .i { v.fcodeForward = r.read(3) }
    if type == .b { v.fcodeBackward = r.read(3) }
    guard v.fcodeForward > 0, v.fcodeBackward > 0, !r.overrun else { return nil }
    return v
  }

  /// The time-increment widths (1–16) for which the VOP header at [reader] reads as valid: the
  /// marker after the increment set, and for a coded picture the marker before it set and a
  /// non-zero quantiser where the field sits for that width. Some encoders wrote a VOL whose
  /// width disagrees with their VOPs; the decoder narrows these sets over a few VOPs to find the
  /// real one.
  static func plausibleTimeBits(_ reader: M4vBitReader, vol: M4vVol) -> Set<Int> {
    var found = Set<Int>()
    for width in 1...16 {
      var r = reader
      guard let type = M4vVopType(rawValue: r.read(2)) else { return [] }
      while r.flag() { if r.overrun { return [] } }
      guard r.read(1) == 1 else { return [] }  // marker before the increment
      r.skip(width)
      guard r.read(1) == 1 else { continue }   // marker after it
      // Not coded: nothing more to check, except that an I-VOP is always coded.
      guard r.flag() else {
        if type != .i { found.insert(width) }
        continue
      }
      if type == .p || (type == .s && vol.sprite == .gmc) { r.skip(1) }
      if vol.reducedResolution, type == .p || type == .i { r.skip(1) }
      r.skip(3) // intra_dc_vlc_thr
      if vol.interlaced { r.skip(2) }
      // An S-VOP's sprite trajectory sits before the quantiser: the width can't be ruled out.
      if type == .s, vol.sprite != .none {
        found.insert(width)
        continue
      }
      if r.read(vol.quantPrecision) != 0, !r.overrun { found.insert(width) }
    }
    return found
  }

  /// sprite_trajectory(): each warping point's du and dv.
  static func readTrajectory(_ r: inout M4vBitReader, points: Int) -> [(du: Int, dv: Int)] {
    func component() -> Int {
      let length = r.vlc(M4vTables.spriteLength) ?? 0
      var value = 0
      if length > 0 {
        let code = r.read(length)
        value = code >> (length - 1) == 0 ? code - (1 << length) + 1 : code
      }
      r.marker()
      return value
    }
    var out: [(du: Int, dv: Int)] = []
    for _ in 0..<min(points, 4) {
      let du = component()
      let dv = component()
      out.append((du, dv))
    }
    return out
  }

  // MARK: H.263

  private static let sourceFormats: [(Int, Int)] = [(0, 0), (128, 96), (176, 144), (352, 288), (704, 576), (1408, 1152)]

  /// An H.263 picture header from its picture start code; the layer's size comes with it.
  static func parseH263(_ r: inout M4vBitReader) -> (M4vVop, width: Int, height: Int)? {
    guard r.read(22) == 0x20 else { return nil }
    var v = M4vVop()
    v.timeIncrement = r.read(8)
    guard r.flag(), !r.flag() else { return nil } // PTYPE bits 1 and 2
    r.skip(3) // split screen, document camera, freeze picture release
    let format = r.read(3)
    var width = 0, height = 0
    if format >= 1, format <= 5 {
      (width, height) = sourceFormats[format]
      v.type = r.flag() ? .p : .i
      // Unrestricted motion vectors, arithmetic coding, advanced prediction, PB-frames.
      guard r.read(4) == 0 else { return nil }
      v.quant = r.read(5)
      if r.flag() { r.skip(2) } // CPM / PSBI
    } else if format == 7 {
      // PLUSPTYPE: only pictures that use no optional mode.
      let ufep = r.read(3)
      var custom = false
      if ufep == 1 {
        let source = r.read(3)
        let options = r.read(11)
        guard options == 0, r.read(4) == 0b1000 else { return nil }
        if source == 6 {
          custom = true
        } else if source >= 1, source <= 5 {
          (width, height) = sourceFormats[source]
        } else {
          return nil
        }
      } else {
        return nil
      }
      let pictureType = r.read(3)
      guard pictureType <= 1 else { return nil }
      v.type = pictureType == 0 ? .i : .p
      guard r.read(2) == 0 else { return nil } // RPR, RRU
      v.rounding = r.read(1)
      guard r.read(3) == 0b001 else { return nil }
      if r.flag() { r.skip(2) } // CPM / PSBI
      if custom {
        let par = r.read(4)
        width = (r.read(9) + 1) * 4
        r.marker()
        height = r.read(9) * 4
        if par == 15 { r.skip(16) }
      }
      v.quant = r.read(5)
    } else {
      return nil
    }
    while r.flag() { // PEI / PSPARE
      r.skip(8)
      if r.overrun { return nil }
    }
    guard width > 0, height > 0, v.quant > 0 else { return nil }
    v.gobRows = height <= 400 ? 1 : (height <= 800 ? 2 : 4)
    return (v, width, height)
  }

  /// The Flash video H.263 picture header from its 17-bit start code.
  static func parseFlash(_ r: inout M4vBitReader) -> (M4vVop, width: Int, height: Int)? {
    guard r.read(17) == 1 else { return nil }
    var v = M4vVop()
    let version = r.read(5)
    guard version <= 1 else { return nil }
    v.flashVersion = version
    v.timeIncrement = r.read(8)
    var width = 0, height = 0
    switch r.read(3) {
    case 0:
      width = r.read(8)
      height = r.read(8)
    case 1:
      width = r.read(16)
      height = r.read(16)
    case 2: (width, height) = (352, 288)
    case 3: (width, height) = (176, 144)
    case 4: (width, height) = (128, 96)
    case 5: (width, height) = (320, 240)
    case 6: (width, height) = (160, 120)
    default: return nil
    }
    switch r.read(2) {
    case 0: v.type = .i
    case 1: v.type = .p
    case 2:
      v.type = .p
      v.droppable = true
    default: return nil
    }
    r.skip(1) // deblocking hint
    v.quant = r.read(5)
    while r.flag() {
      r.skip(8)
      if r.overrun { return nil }
    }
    guard width > 0, height > 0, v.quant > 0 else { return nil }
    return (v, width, height)
  }
}

// MARK: - Encoder identity

/// The encoder a stream came from, as its user data names it (the version strings of the three
/// common encoder families: a commercial one, an open one and an encoder library), else as its
/// FourCC implies; -1 where unknown.
struct M4vEncoder {
  var commercialVersion = -1, commercialBuild = -1
  var openBuild = -1
  var libraryBuild = -1
  /// The commercial encoder's packed bitstream flag (a B-picture rides in the anchor's packet).
  var packed = false

  /// Reads one user_data() string (the bytes after its start code, up to the next start code).
  mutating func read(_ text: [UInt8]) {
    var s = Scanner(text)
    // The commercial family: name, version, "Build" or "b", build, an optional packed flag.
    if s.literal("DivX"), let version = s.integer(), s.literal("Build") || s.literal("b"), let build = s.integer() {
      commercialVersion = version
      commercialBuild = build
      packed = s.next() == UInt8(ascii: "p")
    }
    // The encoder library: its old and new version strings (build numbers, or A.B.C as
    // A·2^16 + B·2^8 + C), or its bare name (an early build).
    var library: Int?
    s = Scanner(text)
    if s.literal("FFmpe"), s.skip(until: UInt8(ascii: "b")), let build = s.integer() { library = build }
    s = Scanner(text)
    if library == nil, s.literal("FFmpeg v"), s.integer() != nil, s.literal("."), s.integer() != nil, s.literal("."),
       s.integer() != nil, s.literal(" / libavcodec build: "), let build = s.integer() {
      library = build
    }
    s = Scanner(text)
    if library == nil, s.literal("Lavc"), let a = s.integer(), s.literal("."), let b = s.integer(), s.literal("."),
       let c = s.integer() {
      library = (a & 0xFF) << 16 | (b & 0xFF) << 8 | (c & 0xFF)
    }
    if library == nil, text == Array("ffmpeg".utf8) { library = 4600 }
    if let library { libraryBuild = library }
    s = Scanner(text)
    if s.literal("XviD"), let build = s.integer() { openBuild = build }
  }

  /// Fills in what the FourCC says when the user data named nobody.
  mutating func apply(fourCC: String?, vol: M4vVol) {
    if openBuild < 0, commercialVersion < 0, libraryBuild < 0 {
      if let tag = fourCC, ["XVID", "XVIX", "RMP4", "ZMP4", "SIPP"].contains(tag) {
        openBuild = 0
      } else if fourCC == "DIVX", vol.objectType == 0, !vol.controlParameters {
        commercialVersion = 400
      }
    }
    if openBuild >= 0, commercialVersion >= 0 {
      commercialVersion = -1
      commercialBuild = -1
    }
  }

  /// A minimal scanf-like reader over the user data bytes.
  private struct Scanner {
    let b: [UInt8]
    var i = 0
    init(_ b: [UInt8]) { self.b = b }
    mutating func literal(_ text: String) -> Bool {
      let t = Array(text.utf8)
      guard i + t.count <= b.count, Array(b[i..<(i + t.count)]) == t else { return false }
      i += t.count
      return true
    }
    /// An optionally signed decimal integer after optional spaces.
    mutating func integer() -> Int? {
      var j = i
      while j < b.count, b[j] == 0x20 { j += 1 }
      var negative = false
      if j < b.count, b[j] == UInt8(ascii: "-") || b[j] == UInt8(ascii: "+") {
        negative = b[j] == UInt8(ascii: "-")
        j += 1
      }
      var v = 0, digits = 0
      while j < b.count, b[j] >= 0x30, b[j] <= 0x39, digits < 10 {
        v = v * 10 + Int(b[j] - 0x30)
        j += 1
        digits += 1
      }
      guard digits > 0 else { return nil }
      i = j
      return negative ? -v : v
    }
    /// Skips at least one byte up to [byte], then past it.
    mutating func skip(until byte: UInt8) -> Bool {
      var j = i
      while j < b.count, b[j] != byte { j += 1 }
      guard j > i, j < b.count else { return false }
      i = j + 1
      return true
    }
    mutating func next() -> UInt8? {
      guard i < b.count else { return nil }
      defer { i += 1 }
      return b[i]
    }
  }
}

/// Decoding choices that follow the encoder (each one what that encoder's own decoder did, so
/// its pictures come out as it meant them; the reference decoder makes the same choices).
struct M4vQuirks {
  /// Direct mode over a one-vector colocated macroblock predicts 16×16 even with quarter samples.
  var directBlocksize16 = false
  /// Half-sample field vectors take chroma's vertical position without rounding up.
  var fieldChromaFloor = false
  /// Quarter-sample 16×16 chroma rounds the halved vector up (1) or by a table (2); 0 truncates.
  var qpelChroma = 0
  /// References repeat their edges from the display size instead of the macroblock grid.
  var displayEdges = false
  /// Intra DC values above 2047 are kept instead of clipped.
  var dcNoClip = false
  /// The encoder's own integer IDCT (its streams drift under any other).
  var encoderIdct = false

  init() {}

  init(_ e: M4vEncoder) {
    // Unknown versions are -1 and never match the "below" tests (the reference compares unsigned).
    func below(_ v: Int, _ limit: Int) -> Bool { v >= 0 && v < limit }
    if e.commercialVersion >= 500, e.commercialBuild < 1814 { qpelChroma = 1 }
    if e.commercialVersion > 502, e.commercialBuild < 1814 { qpelChroma = 2 }
    if below(e.openBuild, 2) { qpelChroma = max(qpelChroma, 1) }
    displayEdges = below(e.openBuild, 13) || below(e.libraryBuild, 4670) || below(e.commercialVersion, 500)
    dcNoClip = below(e.openBuild, 33) || below(e.libraryBuild, 4713)
    directBlocksize16 = below(e.libraryBuild, 4655) || e.commercialVersion >= 0
    fieldChromaFloor = e.commercialVersion >= 0
    encoderIdct = e.openBuild >= 0
  }
}
