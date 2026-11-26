// OWNER: NAT-07
//
// HDR signalling carried inside H.264 / HEVC bitstreams, for containers that have no place for it
// (MPEG-TS, AVI, ASF, FLV, MP4 without `mdcv` / `clli`):
//
// - SEI messages (ITU-T H.264 §D.1, ITU-T H.265 §D.2): mastering display colour volume (payload
//   137, SMPTE ST 2086) and content light level information (payload 144, CTA-861.3).
// - Dolby Vision: an RPU in NAL unit type 62 marks a single-layer Dolby Vision stream; type 63 is an
//   enhancement layer (profile 7), which Apple's decoders don't take, so its base layer plays.
//
// What is found fills the track's colour and Dolby Vision record, which NativeFormats turns into
// format description extensions exactly as it does for Matroska's Colour and BlockAdditionMapping.

import Foundation

struct VideoStreamSignals {
  /// Primaries R, G, B and the white point as CIE xy, then max and min luminance (cd/m², as
  /// MediaColour keeps them).
  var mastering: [Double]?
  var maxCll: Int?
  var maxFall: Int?
  var dolbyVisionRpu = false
  var dolbyVisionEnhancement = false

  /// Whether a keyframe was scanned: the SEI HDR messages ride on IRAP access units.
  private(set) var sawKeyframe = false

  /// Reads the SEI and Dolby Vision units among [units] of [bytes].
  mutating func scan(_ bytes: UnsafeRawBufferPointer, _ units: [Range<Int>], codec: NalCodec, keyframe: Bool = false) {
    if keyframe { sawKeyframe = true }
    for u in units where u.count > 2 {
      let type = codec.type(bytes[u.lowerBound])
      switch (codec, type) {
      case (.h264, 6): sei(AnnexB.rbsp(bytes[(u.lowerBound + 1)..<u.upperBound]))
      case (.hevc, 39): sei(AnnexB.rbsp(bytes[(u.lowerBound + 2)..<u.upperBound]))
      case (.hevc, 62): if bytes[u.lowerBound + 2] == 0x19 { dolbyVisionRpu = true }
      case (.hevc, 63): dolbyVisionEnhancement = true
      default: break
      }
    }
  }

  /// Reads a length-prefixed frame ([lengthSize] bytes per NAL length).
  mutating func scan(frame: Data, lengthSize: Int, codec: NalCodec, keyframe: Bool = false) {
    frame.withUnsafeBytes { scan($0, AnnexB.lengthPrefixedUnits($0, lengthSize: lengthSize), codec: codec, keyframe: keyframe) }
  }

  private mutating func sei(_ p: [UInt8]) {
    var i = 0
    while i + 2 <= p.count {
      var type = 0, size = 0
      while i < p.count, p[i] == 0xFF {
        type += 255
        i += 1
      }
      guard i < p.count else { return }
      type += Int(p[i])
      i += 1
      while i < p.count, p[i] == 0xFF {
        size += 255
        i += 1
      }
      guard i < p.count else { return }
      size += Int(p[i])
      i += 1
      guard i + size <= p.count else { return }
      let body = p[i..<(i + size)]
      switch type {
      case 137 where size >= 24: mastering = Self.mastering(Array(body)) ?? mastering
      case 144 where size >= 4:
        let b = Array(body)
        maxCll = Int(b[0]) << 8 | Int(b[1])
        maxFall = Int(b[2]) << 8 | Int(b[3])
      default: break
      }
      i += size
      // rbsp_trailing_bits: a lone 0x80 ends the message list.
      if i < p.count, p[i] == 0x80, i + 1 >= p.count { return }
    }
  }

  /// A SMPTE ST 2086 mastering display colour volume as SEI payload 137 and the MP4 `mdcv` box
  /// carry it (24 bytes, big-endian), in MediaColour's order and units.
  static func mastering(_ b: [UInt8]) -> [Double]? {
    guard b.count >= 24 else { return nil }
    func u16(_ i: Int) -> Double { Double(Int(b[i]) << 8 | Int(b[i + 1])) }
    func u32(_ i: Int) -> Double { Double(Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])) }
    // Three primaries in the stream's order (G, B, R by convention): told apart by colour, red has
    // the largest x and green the largest y, so a muxer's other order still reads right.
    var primaries = (0..<3).map { (x: u16($0 * 4) * 0.00002, y: u16($0 * 4 + 2) * 0.00002) }
    guard primaries.allSatisfy({ $0.x > 0 && $0.y > 0 }) else { return nil }
    let red = primaries.indices.max { primaries[$0].x < primaries[$1].x }!
    let r = primaries.remove(at: red)
    let green = primaries.indices.max { primaries[$0].y < primaries[$1].y }!
    let g = primaries.remove(at: green)
    let blue = primaries[0]
    return [r.x, r.y, g.x, g.y, blue.x, blue.y, u16(12) * 0.00002, u16(14) * 0.00002, u32(16) * 0.0001, u32(20) * 0.0001]
  }

  /// Fills what the container left out of [track]: mastering display, light levels and, for an
  /// HEVC stream with an RPU and no Dolby Vision record, a record made from what the stream shows.
  func apply(to track: inout MediaTrack) {
    if track.colour.mastering == nil, let mastering { track.colour.mastering = mastering }
    if track.colour.maxCll == nil, track.colour.maxFall == nil, let maxCll, let maxFall {
      track.colour.maxCll = maxCll
      track.colour.maxFall = maxFall
    }
    if track.dolbyVision == nil, dolbyVisionRpu, !dolbyVisionEnhancement, track.codecId == NalCodec.hevc.codecId {
      track.dolbyVision = DolbyVisionRecords.make(for: track)
    }
  }
}

/// Dolby Vision decoder configuration records (`dvcC` / `dvvC`, Dolby Vision streams within the ISO
/// base media file format).
enum DolbyVisionRecords {
  /// The record for a single-layer HEVC stream with RPUs: profile 8 when the base layer signals
  /// HDR10 (compatibility 1), HLG (4) or SDR (2) in its VUI, else profile 5 (no compatible base layer);
  /// the level from the picture size and frame rate.
  static func make(for t: MediaTrack) -> (type: String, record: Data) {
    let profile: Int, compatibility: Int
    switch (t.colour.transfer, t.colour.primaries) {
    case (16?, 9?): (profile, compatibility) = (8, 1)
    case (18?, _): (profile, compatibility) = (8, 4)
    case (1?, 1?), (6?, 1?), (14?, 1?): (profile, compatibility) = (8, 2)
    default: (profile, compatibility) = (5, 0)
    }
    let fps = t.defaultDurationNs.map { 1_000_000_000 / Double(max($0, 1)) } ?? 24
    return (profile > 7 ? "dvvC" : "dvcC",
            record(profile: profile, level: level(width: t.width, height: t.height, fps: fps), compatibility: compatibility))
  }

  /// A 24-byte record: version 1.0, profile, level, RPU and base layer present.
  static func record(profile: Int, level: Int, compatibility: Int, enhancementLayer: Bool = false) -> Data {
    var out = Data(count: 24)
    out[0] = 1
    out[1] = 0
    let bits = (profile & 0x7F) << 9 | (level & 0x3F) << 3 | 1 << 2 | (enhancementLayer ? 1 << 1 : 0) | 1
    out[2] = UInt8(bits >> 8)
    out[3] = UInt8(bits & 0xFF)
    out[4] = UInt8((compatibility & 0x0F) << 4)
    return out
  }

  /// The lowest level whose width and pixel rate cover the stream.
  static func level(width: Int, height: Int, fps: Double) -> Int {
    let levels: [(width: Int, rate: Double)] = [
      (1280, 22_118_400), (1280, 27_648_000), (1920, 49_766_400), (1920, 62_208_000), (1920, 124_416_000),
      (3840, 199_065_600), (3840, 248_832_000), (3840, 398_131_200), (3840, 497_664_000), (3840, 995_328_000),
      (7680, 995_328_000), (7680, 1_990_656_000), (7680, 3_981_312_000),
    ]
    let rate = Double(width * height) * fps
    for (i, l) in levels.enumerated() where width <= l.width && rate <= l.rate * 1.001 { return i + 1 }
    return levels.count
  }
}
