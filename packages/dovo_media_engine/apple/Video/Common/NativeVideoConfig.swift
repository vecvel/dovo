// OWNER: NAT-07
//
// H.264 and HEVC bitstream helpers of the Swift layer (the readers are in the engine core): the NAL
// units of length-prefixed frames, the parameter sets of avcC / hvcC configuration records
// (ISO/IEC 14496-15), and what their sequence parameter set says about the picture (ITU-T H.264
// §7.3.2.1 and Annex E; ITU-T H.265 §7.3.2.2 and Annex E).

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
}

enum AnnexB {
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

/// The parameter set NAL units of an avcC / hvcC record (ISO/IEC 14496-15).
enum ConfigRecords {
  static func parameterSets(_ record: Data, codec: NalCodec) -> [[UInt8]] {
    let r = [UInt8](record)
    var out: [[UInt8]] = []
    func take(_ i: inout Int) -> Bool {
      guard i + 2 <= r.count else { return false }
      let length = Int(r[i]) << 8 | Int(r[i + 1])
      i += 2
      guard length > 0, i + length <= r.count else { return false }
      out.append(Array(r[i..<(i + length)]))
      i += length
      return true
    }
    switch codec {
    case .h264:
      guard r.count > 6, r[0] == 1 else { return [] }
      var i = 6
      for _ in 0..<Int(r[5] & 0x1F) where !take(&i) { return out }
      guard i < r.count else { return out }
      let pps = Int(r[i])
      i += 1
      for _ in 0..<pps where !take(&i) { return out }
    case .hevc:
      guard r.count > 23, r[0] == 1 else { return [] }
      var i = 23
      for _ in 0..<Int(r[22]) {
        guard i + 3 <= r.count else { return out }
        let count = Int(r[i + 1]) << 8 | Int(r[i + 2])
        i += 3
        for _ in 0..<count where !take(&i) { return out }
      }
    }
    return out
  }
}

enum VideoFrames {
  /// The length-size of an avcC / hvcC record (1, 2 or 4).
  static func lengthSize(_ record: Data, codec: NalCodec) -> Int {
    let index = codec == .h264 ? 4 : 21
    guard record.count > index else { return 4 }
    return Int(record[record.startIndex + index] & 3) + 1
  }
}
