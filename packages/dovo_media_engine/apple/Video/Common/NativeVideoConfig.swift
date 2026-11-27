// OWNER: NAT-07
//
// H.264 and HEVC bitstream helpers for the container readers (docs/v1.2/player/NATIVE_ENGINE.md,
// step 5a): Annex B start-code streams (MPEG-TS, AVI, ASF) become the length-prefixed frames Apple's
// decoders take, and the avcC / hvcC configuration records are built from the stream's parameter
// sets (ISO/IEC 14496-15). The sequence parameter sets give the picture size, sample aspect, frame
// rate and colour (ITU-T H.264 §7.3.2.1 and Annex E; ITU-T H.265 §7.3.2.2 and Annex E). Picture
// order counts live in VideoPresentationOrder.swift, in-stream HDR signalling in
// VideoStreamSignals.swift.

import Foundation

extension BitReader {
  /// An unsigned Exp-Golomb code.
  mutating func ue() -> Int? {
    var zeros = 0
    while true {
      guard let bit = read(1) else { return nil }
      if bit == 1 { break }
      zeros += 1
      if zeros > 31 { return nil }
    }
    guard zeros > 0 else { return 0 }
    guard let rest = read(zeros) else { return nil }
    return (1 << zeros) - 1 + rest
  }

  /// A signed Exp-Golomb code.
  mutating func se() -> Int? {
    guard let k = ue() else { return nil }
    return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
  }

  mutating func skip(_ n: Int) { _ = read(n) }

  mutating func flag() -> Bool { read(1) == 1 }
}

/// The video codecs whose bitstreams the readers rewrite.
enum NalCodec {
  case h264, hevc

  var codecId: String { self == .h264 ? "V_MPEG4/ISO/AVC" : "V_MPEGH/ISO/HEVC" }

  func type(_ header: UInt8) -> Int { self == .h264 ? Int(header & 0x1F) : Int((header >> 1) & 0x3F) }

  /// Whether the NAL unit [u] of [bytes] belongs to the base layer (HEVC's other layers: multiview,
  /// frame packing as two layers, scalable; they share the base's access units and sets ids).
  func isBaseLayer(_ bytes: UnsafeRawBufferPointer, _ u: Range<Int>) -> Bool {
    self == .h264 || u.count < 2 || (bytes[u.lowerBound] & 1) << 5 | bytes[u.lowerBound + 1] >> 3 == 0
  }

  /// Access unit delimiters and filler data: dropped from rewritten frames.
  func isDroppable(_ type: Int) -> Bool { self == .h264 ? (type == 9 || type == 12) : (type == 35 || type == 38) }
}

enum AnnexB {
  /// The NAL units of a start-code stream, as ranges of [bytes] (start codes and trailing zero
  /// bytes excluded).
  static func units(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
    var out: [Range<Int>] = []
    let n = bytes.count
    var i = 0
    var start = -1
    while i + 2 < n {
      if bytes[i + 2] > 1 {
        i += 3
        continue
      }
      if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
        if start >= 0 { out.append(start..<trimmed(bytes, start, i)) }
        start = i + 3
        i += 3
      } else {
        i += 1
      }
    }
    if start >= 0, start < n { out.append(start..<trimmed(bytes, start, n)) }
    return out.filter { !$0.isEmpty }
  }

  private static func trimmed(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Int {
    var e = end
    while e > start, bytes[e - 1] == 0 { e -= 1 }
    return e
  }

  /// [units] split into access units: a PES may carry more than one picture (the last PES of a
  /// file often does), and a decoder takes one per sample. An access unit starts at a delimiter, at
  /// a parameter set, SEI or other leading unit that follows a picture's slices, or at the first
  /// slice of a new picture (first_mb_in_slice 0, first_slice_segment_in_pic_flag 1) after slices.
  /// Units of other layers (nuh_layer_id > 0) stay with their picture.
  static func accessUnits(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec) -> [ArraySlice<Range<Int>>] {
    var groups: [ArraySlice<Range<Int>>] = []
    var start = 0
    var slices = false
    for (i, r) in units.enumerated() where r.count >= (codec == .h264 ? 2 : 3) {
      let first = bytes[r.lowerBound]
      let type = codec.type(first)
      var begins = false
      switch codec {
      case .h264:
        switch type {
        case 9: begins = i > start
        case 6, 7, 8, 14...18: begins = slices
        case 1, 5: begins = slices && bytes[r.lowerBound + 1] & 0x80 != 0
        default: break
        }
      case .hevc:
        let layer = Int(first & 1) << 5 | Int(bytes[r.lowerBound + 1] >> 3)
        guard layer == 0 else { continue }
        switch type {
        case 35: begins = i > start
        case 32, 33, 34, 39, 41...44, 48...55: begins = slices
        case 0...31: begins = slices && bytes[r.lowerBound + 2] & 0x80 != 0
        default: break
        }
      }
      if begins, i > start {
        groups.append(units[start..<i])
        start = i
        slices = false
      }
      let isSlice = codec == .h264 ? (type == 1 || type == 5) : type <= 31
      if isSlice { slices = true }
    }
    if start < units.count { groups.append(units[start...]) }
    return groups
  }

  /// Whether [bytes] starts with a start code (Annex B) rather than a NAL length.
  static func hasStartCode(_ bytes: UnsafeRawBufferPointer) -> Bool {
    guard bytes.count >= 4 else { return false }
    return bytes[0] == 0 && bytes[1] == 0 && (bytes[2] == 1 || (bytes[2] == 0 && bytes[3] == 1))
  }

  /// [units] of [bytes] as 4-byte length-prefixed NAL units, without delimiters and filler.
  static func lengthPrefixed(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec) -> Data {
    var total = 0
    for u in units where !codec.isDroppable(codec.type(bytes[u.lowerBound])) { total += 4 + u.count }
    var out = Data(count: total)
    out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
      var at = 0
      for u in units where !codec.isDroppable(codec.type(bytes[u.lowerBound])) {
        let n = u.count
        dst[at] = UInt8(truncatingIfNeeded: n >> 24)
        dst[at + 1] = UInt8(truncatingIfNeeded: n >> 16)
        dst[at + 2] = UInt8(truncatingIfNeeded: n >> 8)
        dst[at + 3] = UInt8(truncatingIfNeeded: n)
        dst.baseAddress!.advanced(by: at + 4).copyMemory(from: bytes.baseAddress!.advanced(by: u.lowerBound), byteCount: n)
        at += 4 + n
      }
    }
    return out
  }

  /// The NAL units of a length-prefixed frame ([lengthSize] bytes per length); a unit cut short by
  /// the end of [bytes] (a frame's first bytes only) ends there.
  static func lengthPrefixedUnits(_ bytes: UnsafeRawBufferPointer, lengthSize: Int) -> [Range<Int>] {
    var out: [Range<Int>] = []
    var i = 0
    while i + lengthSize < bytes.count {
      var n = 0
      for k in 0..<lengthSize { n = n << 8 | Int(bytes[i + k]) }
      i += lengthSize
      guard n > 0 else { break }
      out.append(i..<min(i + n, bytes.count))
      i += n
    }
    return out
  }

  /// [bytes] without emulation prevention bytes (00 00 03 → 00 00).
  static func rbsp<C: Collection>(_ bytes: C) -> [UInt8] where C.Element == UInt8 {
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var zeros = 0
    for b in bytes {
      if zeros >= 2 && b == 3 {
        zeros = 0
        continue
      }
      out.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    return out
  }
}

/// What a sequence parameter set says about the picture.
struct VideoSequenceInfo {
  /// seq_parameter_set_id.
  var id = 0
  var width = 0
  var height = 0
  var sarWidth = 1
  var sarHeight = 1
  /// Frames per second from the timing information, when present.
  var frameRate: Double?
  var colour = MediaColour()
  var chromaFormat = 1
  var bitDepthLuma = 8
  var bitDepthChroma = 8
  // H.264 picture order count fields.
  var profile = 0
  var frameMbsOnly = true
  var separateColourPlane = false
  var log2MaxFrameNum = 4
  var pocType = 0
  var log2MaxPocLsb = 4
  // HEVC configuration fields.
  var maxSubLayers = 1
  var temporalIdNesting = false
  /// profile_space … general_level_idc: 12 bytes, as hvcC stores them.
  var hevcProfileTierLevel: [UInt8] = []

  /// Applies the sample aspect to [track] (display size) and the frame rate to its frame length.
  func apply(to track: inout MediaTrack) {
    track.width = width
    track.height = height
    if sarWidth > 0, sarHeight > 0, sarWidth != sarHeight {
      track.displayWidth = Int((Double(width) * Double(sarWidth) / Double(sarHeight)).rounded())
      track.displayHeight = height
    }
    if let frameRate, frameRate > 1, frameRate < 300, track.defaultDurationNs == nil {
      track.defaultDurationNs = Int64(1_000_000_000 / frameRate)
    }
    if colour.primaries != nil || colour.transfer != nil || colour.matrix != nil || colour.fullRange {
      track.colour.primaries = colour.primaries
      track.colour.transfer = colour.transfer
      track.colour.matrix = colour.matrix
      track.colour.fullRange = colour.fullRange
    }
  }

  private static let sarTable: [(Int, Int)] = [
    (0, 0), (1, 1), (12, 11), (10, 11), (16, 11), (40, 33), (24, 11), (20, 11), (32, 11), (80, 33), (18, 11),
    (15, 11), (64, 33), (160, 99), (4, 3), (3, 2), (2, 1),
  ]

  // MARK: H.264

  /// An H.264 SPS NAL unit (header byte included).
  static func h264(_ nal: [UInt8]) -> VideoSequenceInfo? {
    guard nal.count > 4 else { return nil }
    var b = BitReader(AnnexB.rbsp(nal.dropFirst()))
    var s = VideoSequenceInfo()
    guard let profile = b.read(8) else { return nil }
    s.profile = profile
    b.skip(16) // constraint flags, level
    guard let id = b.ue() else { return nil }
    s.id = id
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
      guard let chroma = b.ue() else { return nil }
      s.chromaFormat = chroma
      if chroma == 3 { s.separateColourPlane = b.flag() }
      s.bitDepthLuma = (b.ue() ?? 0) + 8
      s.bitDepthChroma = (b.ue() ?? 0) + 8
      b.skip(1) // qpprime_y_zero_transform_bypass
      if b.flag() {
        for i in 0..<(chroma != 3 ? 8 : 12) where b.flag() {
          var last = 8, next = 8
          for _ in 0..<(i < 6 ? 16 : 64) {
            if next != 0 {
              guard let delta = b.se() else { return nil }
              next = (last + delta + 256) % 256
            }
            last = next == 0 ? last : next
          }
        }
      }
    }
    guard let maxFrameNum = b.ue(), let pocType = b.ue() else { return nil }
    s.log2MaxFrameNum = maxFrameNum + 4
    s.pocType = pocType
    if pocType == 0 {
      s.log2MaxPocLsb = (b.ue() ?? 0) + 4
    } else if pocType == 1 {
      b.skip(1)
      _ = b.se()
      _ = b.se()
      for _ in 0..<min(b.ue() ?? 0, 255) { _ = b.se() }
    }
    _ = b.ue() // max_num_ref_frames
    b.skip(1)
    guard let wMbs = b.ue(), let hMaps = b.ue() else { return nil }
    s.frameMbsOnly = b.flag()
    if !s.frameMbsOnly { b.skip(1) }
    b.skip(1) // direct_8x8_inference
    var crop = (0, 0, 0, 0)
    if b.flag() { crop = (b.ue() ?? 0, b.ue() ?? 0, b.ue() ?? 0, b.ue() ?? 0) }
    let arrayType = s.separateColourPlane ? 0 : s.chromaFormat
    let cropX = arrayType == 0 ? 1 : (arrayType == 3 ? 1 : 2)
    let cropY = (arrayType == 0 ? 1 : (arrayType == 1 ? 2 : 1)) * (s.frameMbsOnly ? 1 : 2)
    s.width = (wMbs + 1) * 16 - cropX * (crop.0 + crop.1)
    s.height = (s.frameMbsOnly ? 1 : 2) * (hMaps + 1) * 16 - cropY * (crop.2 + crop.3)
    if b.flag() { s.vui(&b, hevc: false) }
    return s.width > 0 && s.height > 0 ? s : nil
  }

  /// The VUI fields both codecs share up to the timing information (Annex E).
  private mutating func vui(_ b: inout BitReader, hevc: Bool) {
    if b.flag(), let idc = b.read(8) {
      if idc == 255 {
        sarWidth = b.read(16) ?? 1
        sarHeight = b.read(16) ?? 1
      } else if idc < Self.sarTable.count, idc > 0 {
        (sarWidth, sarHeight) = Self.sarTable[idc]
      }
    }
    if b.flag() { b.skip(1) } // overscan
    if b.flag() {
      b.skip(3)
      colour.fullRange = b.flag()
      if b.flag() {
        colour.primaries = b.read(8)
        colour.transfer = b.read(8)
        colour.matrix = b.read(8)
      }
    }
    if b.flag() {
      _ = b.ue()
      _ = b.ue()
    }
    if hevc {
      b.skip(3) // neutral_chroma, field_seq, frame_field_info
      if b.flag() { for _ in 0..<4 { _ = b.ue() } } // default display window
    }
    guard b.flag(), let units = b.read(32), let scale = b.read(32), units > 0 else { return }
    frameRate = Double(scale) / Double(units) / (hevc ? 1 : 2)
  }

  /// What the first SPS in an `avcC` or `hvcC` configuration record says, nil for other codecs
  /// or a record without one.
  static func fromRecord(codecId: String, _ record: Data?) -> VideoSequenceInfo? {
    guard let record else { return nil }
    switch codecId {
    case NalCodec.h264.codecId:
      return ConfigRecords.parameterSets(record, codec: .h264).first { $0.first.map { $0 & 0x1F } == 7 }.flatMap(h264)
    case NalCodec.hevc.codecId:
      return ConfigRecords.parameterSets(record, codec: .hevc).first { $0.first.map { ($0 >> 1) & 0x3F } == 33 }.flatMap(hevc)
    default:
      return nil
    }
  }

  /// The SPS of an avcC / hvcC record.
  static func firstSps(inRecord record: Data, codec: NalCodec) -> VideoSequenceInfo? {
    let r = [UInt8](record)
    switch codec {
    case .h264:
      guard r.count > 8, r[5] & 0x1F > 0 else { return nil }
      let length = Int(r[6]) << 8 | Int(r[7])
      guard 8 + length <= r.count else { return nil }
      return h264(Array(r[8..<(8 + length)]))
    case .hevc:
      guard r.count > 23 else { return nil }
      var i = 23
      for _ in 0..<Int(r[22]) {
        guard i + 3 <= r.count else { return nil }
        let type = Int(r[i] & 0x3F)
        let count = Int(r[i + 1]) << 8 | Int(r[i + 2])
        i += 3
        for _ in 0..<count {
          guard i + 2 <= r.count else { return nil }
          let length = Int(r[i]) << 8 | Int(r[i + 1])
          i += 2
          guard i + length <= r.count else { return nil }
          if type == 33 { return hevc(Array(r[i..<(i + length)])) }
          i += length
        }
      }
      return nil
    }
  }

  // MARK: HEVC

  /// An HEVC SPS NAL unit (2-byte header included).
  static func hevc(_ nal: [UInt8]) -> VideoSequenceInfo? {
    guard nal.count > 15 else { return nil }
    let rbsp = AnnexB.rbsp(nal.dropFirst(2))
    guard rbsp.count > 13 else { return nil }
    var b = BitReader(rbsp)
    var s = VideoSequenceInfo()
    b.skip(4)
    s.maxSubLayers = (b.read(3) ?? 0) + 1
    s.temporalIdNesting = b.flag()
    s.hevcProfileTierLevel = Array(rbsp[1..<13])
    b.skip(96)
    let sub = s.maxSubLayers - 1
    var profilePresent = [Bool](), levelPresent = [Bool]()
    for _ in 0..<sub {
      profilePresent.append(b.flag())
      levelPresent.append(b.flag())
    }
    if sub > 0 { b.skip(2 * (8 - sub)) }
    for i in 0..<sub {
      if profilePresent[i] { b.skip(88) }
      if levelPresent[i] { b.skip(8) }
    }
    guard let id = b.ue(), let chroma = b.ue() else { return nil }
    s.id = id
    s.chromaFormat = chroma
    if chroma == 3 { s.separateColourPlane = b.flag() }
    guard let w = b.ue(), let h = b.ue() else { return nil }
    var crop = (0, 0, 0, 0)
    if b.flag() { crop = (b.ue() ?? 0, b.ue() ?? 0, b.ue() ?? 0, b.ue() ?? 0) }
    let arrayType = s.separateColourPlane ? 0 : chroma
    let subW = arrayType == 1 || arrayType == 2 ? 2 : 1
    let subH = arrayType == 1 ? 2 : 1
    s.width = w - subW * (crop.0 + crop.1)
    s.height = h - subH * (crop.2 + crop.3)
    s.bitDepthLuma = (b.ue() ?? 0) + 8
    s.bitDepthChroma = (b.ue() ?? 0) + 8
    guard s.width > 0, s.height > 0 else { return nil }
    // The rest only matters for the VUI (sample aspect, colour, frame rate): a parse that runs
    // out of bits keeps what was read.
    s.log2MaxPocLsb = (b.ue() ?? 0) + 4
    let ordering = b.flag()
    for _ in (ordering ? 0 : sub)...sub {
      _ = b.ue()
      _ = b.ue()
      _ = b.ue()
    }
    for _ in 0..<6 { _ = b.ue() }
    if b.flag(), b.flag() { skipScalingLists(&b) }
    b.skip(2) // amp, sao
    if b.flag() {
      b.skip(8)
      _ = b.ue()
      _ = b.ue()
      b.skip(1)
    }
    guard let sets = b.ue(), sets <= 64 else { return s }
    var deltaPocs = [Int](repeating: 0, count: sets)
    for i in 0..<sets {
      guard let count = shortTermRefPicSet(&b, index: i, counts: deltaPocs) else { return s }
      deltaPocs[i] = count
    }
    if b.flag() {
      for _ in 0..<min(b.ue() ?? 0, 32) { b.skip(s.log2MaxPocLsb + 1) }
    }
    b.skip(2) // temporal mvp, strong intra smoothing
    if b.flag() { s.vui(&b, hevc: true) }
    return s
  }

  private static func skipScalingLists(_ b: inout BitReader) {
    for size in 0..<4 {
      for _ in stride(from: 0, to: 6, by: size == 3 ? 3 : 1) {
        if !b.flag() {
          _ = b.ue()
        } else {
          let coefficients = min(64, 1 << (4 + (size << 1)))
          if size > 1 { _ = b.se() }
          for _ in 0..<coefficients { _ = b.se() }
        }
      }
    }
  }

  /// One st_ref_pic_set of an SPS; its NumDeltaPocs.
  private static func shortTermRefPicSet(_ b: inout BitReader, index: Int, counts: [Int]) -> Int? {
    if index > 0, b.flag() {
      b.skip(1)
      guard b.ue() != nil else { return nil }
      var count = 0
      for _ in 0...counts[index - 1] {
        let used = b.flag()
        if used || b.flag() { count += 1 }
      }
      return count
    }
    guard let negative = b.ue(), let positive = b.ue(), negative + positive <= 32 else { return nil }
    for _ in 0..<(negative + positive) {
      _ = b.ue()
      b.skip(1)
    }
    return negative + positive
  }
}

/// Collects a stream's parameter sets and builds its configuration record.
struct VideoParameterSets {
  let codec: NalCodec
  private(set) var vps: [[UInt8]] = []
  private(set) var sps: [[UInt8]] = []
  private(set) var pps: [[UInt8]] = []

  init(codec: NalCodec) { self.codec = codec }

  var isComplete: Bool { !sps.isEmpty && !pps.isEmpty && (codec == .h264 || !vps.isEmpty) }

  /// Takes the parameter sets among [units] of [bytes]; true when something new arrived.
  @discardableResult
  mutating func collect(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>]) -> Bool {
    var changed = false
    for u in units where codec.isBaseLayer(bytes, u) {
      let type = codec.type(bytes[u.lowerBound])
      let nal = [UInt8](bytes[u])
      switch (codec, type) {
      case (.h264, 7), (.hevc, 33): changed = Self.add(nal, to: &sps) || changed
      case (.h264, 8), (.hevc, 34): changed = Self.add(nal, to: &pps) || changed
      case (.hevc, 32): changed = Self.add(nal, to: &vps) || changed
      default: break
      }
    }
    return changed
  }

  private static func add(_ nal: [UInt8], to list: inout [[UInt8]]) -> Bool {
    guard nal.count < 65536, !list.contains(nal), list.count < 16 else { return false }
    list.append(nal)
    return true
  }

  /// What the first SPS says.
  var info: VideoSequenceInfo? {
    guard let first = sps.first else { return nil }
    return codec == .h264 ? VideoSequenceInfo.h264(first) : VideoSequenceInfo.hevc(first)
  }

  /// A new configuration when the access unit made of [units] carries a sequence parameter set
  /// that [current] (the track's avcC / hvcC) doesn't hold, with its own complete parameter sets:
  /// the record and what its SPS says (a mid-stream resolution or format change). Repeated sets
  /// cost one comparison.
  static func change(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec,
                     current: Data?) -> (record: Data, info: VideoSequenceInfo)? {
    let spsType = codec == .h264 ? 7 : 33
    guard let sps = units.first(where: { codec.type(bytes[$0.lowerBound]) == spsType && codec.isBaseLayer(bytes, $0) })
    else { return nil }
    let known = current.map { ConfigRecords.parameterSets($0, codec: codec) } ?? []
    let nal = [UInt8](bytes[sps])
    guard !known.contains(nal) else { return nil }
    var fresh = VideoParameterSets(codec: codec)
    fresh.collect(bytes, units)
    guard let record = fresh.record(), let info = fresh.info else { return nil }
    return (record, info)
  }

  /// The avcC or hvcC record for the collected sets.
  func record() -> Data? {
    guard isComplete, let info else { return nil }
    return codec == .h264 ? avcC(info) : hvcC(info)
  }

  private func avcC(_ info: VideoSequenceInfo) -> Data {
    let first = sps[0]
    var out: [UInt8] = [1, first[1], first[2], first[3], 0xFF, 0xE0 | UInt8(sps.count)]
    for s in sps { out += [UInt8(s.count >> 8), UInt8(s.count & 0xFF)] + s }
    out.append(UInt8(pps.count))
    for p in pps { out += [UInt8(p.count >> 8), UInt8(p.count & 0xFF)] + p }
    if [100, 110, 122, 144].contains(info.profile) {
      out += [0xFC | UInt8(info.chromaFormat & 3), 0xF8 | UInt8((info.bitDepthLuma - 8) & 7),
              0xF8 | UInt8((info.bitDepthChroma - 8) & 7), 0]
    }
    return Data(out)
  }

  private func hvcC(_ info: VideoSequenceInfo) -> Data? {
    guard info.hevcProfileTierLevel.count == 12 else { return nil }
    var out: [UInt8] = [1]
    out += info.hevcProfileTierLevel
    out += [0xF0, 0x00, 0xFC, 0xFC | UInt8(info.chromaFormat & 3), 0xF8 | UInt8((info.bitDepthLuma - 8) & 7),
            0xF8 | UInt8((info.bitDepthChroma - 8) & 7), 0, 0]
    out.append(UInt8((info.maxSubLayers & 7) << 3) | (info.temporalIdNesting ? 0x04 : 0) | 0x03)
    out.append(3)
    for (type, list) in [(32, vps), (33, sps), (34, pps)] {
      out.append(0x80 | UInt8(type))
      out += [UInt8(list.count >> 8), UInt8(list.count & 0xFF)]
      for nal in list { out += [UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)] + nal }
    }
    return Data(out)
  }
}

/// Field pictures of H.264 (PAFF): a slice header's field_pic_flag, bottom_field_flag and
/// frame_num, read with the sequence parameter set. Two fields with one frame number and opposite
/// parities make one frame, which containers store as one sample.
struct H264Fields {
  struct Field {
    let frameNum: Int
    let bottom: Bool

    /// Whether this field completes the frame [first] began.
    func pairs(with first: Field) -> Bool { frameNum == first.frameNum && bottom != first.bottom }
  }

  private var log2MaxFrameNum = 0
  private var frameMbsOnly = true
  private var separateColourPlane = false
  private var known = false

  init(record: Data?) {
    guard let record else { return }
    for nal in ConfigRecords.parameterSets(record, codec: .h264) where nal.first.map({ Int($0 & 0x1F) }) == 7 { addSps(nal) }
  }

  /// Takes a sequence parameter set (NAL header byte first).
  mutating func addSps(_ nal: [UInt8]) {
    guard let info = VideoSequenceInfo.h264(nal) else { return }
    log2MaxFrameNum = info.log2MaxFrameNum
    frameMbsOnly = info.frameMbsOnly
    separateColourPlane = info.separateColourPlane
    known = true
  }

  /// The field a slice (NAL header byte first) belongs to; nil for a frame picture or before a
  /// sequence parameter set.
  func field(_ slice: ArraySlice<UInt8>) -> Field? {
    guard known, !frameMbsOnly, slice.count > 1 else { return nil }
    var b = BitReader(AnnexB.rbsp(slice.dropFirst().prefix(32)))
    guard b.ue() != nil, b.ue() != nil, b.ue() != nil else { return nil }
    if separateColourPlane { b.skip(2) }
    guard let frameNum = b.read(log2MaxFrameNum), b.read(1) == 1, let bottom = b.read(1) else { return nil }
    return Field(frameNum: frameNum, bottom: bottom == 1)
  }
}

enum VideoFrames {
  /// Whether a frame with these NAL units decodes on its own: an IDR / IRAP picture, or an H.264
  /// picture whose first slice is intra-coded (broadcast and disc streams with open GOPs).
  static func isKeyframe(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec) -> Bool {
    for u in units where codec.isBaseLayer(bytes, u) {
      let type = codec.type(bytes[u.lowerBound])
      switch codec {
      case .h264:
        if type == 5 { return true }
        if type == 1 || type == 2, u.count > 1 {
          var b = BitReader(AnnexB.rbsp(bytes[(u.lowerBound + 1)..<min(u.upperBound, u.lowerBound + 16)]))
          _ = b.ue()
          if let sliceType = b.ue() { return sliceType % 5 == 2 || sliceType % 5 == 4 }
          return false
        }
      case .hevc:
        if (16...23).contains(type) { return true }
        if type < 16 { return false }
      }
    }
    return false
  }

  /// The length-size of an avcC / hvcC record (1, 2 or 4).
  static func lengthSize(_ record: Data, codec: NalCodec) -> Int {
    let index = codec == .h264 ? 4 : 21
    guard record.count > index else { return 4 }
    return Int(record[record.startIndex + index] & 3) + 1
  }
}

extension MediaTrack {
  /// This video track with a new avcC / hvcC configuration and the picture its SPS describes.
  func reconfigured(record: Data, info: VideoSequenceInfo) -> MediaTrack {
    var t = self
    t.codecPrivate = record
    t.displayWidth = nil
    t.displayHeight = nil
    info.apply(to: &t)
    return t
  }
}
