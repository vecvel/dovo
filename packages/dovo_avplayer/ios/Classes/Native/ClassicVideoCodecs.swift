// OWNER: NAT-09
//
// Routing for the classic, archival and game video decoders (docs/v1.2/player/NATIVE_ENGINE.md,
// "Classic, pro and game video"). Every container names these codecs its own way: AVI and Matroska's
// VFW mode by the BITMAPINFOHEADER compression code, QuickTime by the sample entry type (Matroska's
// V_QUICKTIME carries the same image description), and Dovo's raw DV, Bink and Smacker readers by
// their own ids. This file turns all of them into one `ClassicVideoConfig` and picks the decoder.

import CoreGraphics
import Foundation

enum ClassicVideoCodec {
  case cinepak, indeo3, indeo4, indeo5, msVideo1, msRle, qtRle, smc, rpza, svq1, svq3
  case dv, dnxhd, ffv1, huffyuv, ffvhuff, utVideo, magicYuv
  case bink, smacker
}

/// Everything a decoder of these formats reads from the container.
struct ClassicVideoConfig {
  let codec: ClassicVideoCodec
  /// The tag as stored (FourCC or sample entry type).
  let tag: String
  let width: Int
  let height: Int
  /// Bits per pixel the container declares (palette codecs: 1, 2, 4 or 8; 0 unknown).
  let bitCount: Int
  /// Codec data: the bytes after the BITMAPINFOHEADER, the child atoms of a QuickTime sample entry,
  /// or the private data of Dovo's own readers.
  let extra: Data
  /// The container's palette (VFW colour table or QuickTime colour table / default), 0xAARRGGBB.
  let palette: [UInt32]?
  let track: MediaTrack
}

enum ClassicVideoCodecs {
  /// Ids of Dovo's own game readers.
  static let binkId = "V_BINK"
  static let smackerId = "V_SMACKER"
  /// Raw DV files (Dovo's DV reader).
  static let dvId = "V_DV"

  /// The codec of a FourCC or sample entry type (any case).
  static func codec(tag: String) -> ClassicVideoCodec? {
    switch tag.uppercased() {
    case "CVID": return .cinepak
    case "IV31", "IV32": return .indeo3
    case "IV41": return .indeo4
    case "IV50": return .indeo5
    case "MSVC", "CRAM", "WHAM": return .msVideo1
    case "MRLE", "WRLE": return .msRle
    case "RLE ": return .qtRle
    case "SMC ": return .smc
    case "RPZA", "AZPR": return .rpza
    case "SVQ1", "SVQI": return .svq1
    case "SVQ3": return .svq3
    case "DVSD", "DVHD", "DVSL", "DV25", "DV50", "DVH1", "CDVC", "CDVH", "CDV5", "DVC ", "DVCS", "DVIS", "PDVC",
         "SL25", "SLDV", "DVCP", "DVPP", "DV5N", "DV5P", "DVH2", "DVH3", "DVH4", "DVH5", "DVH6", "DVHQ", "DVHP",
         "DV1N", "DV1P", "AVDV", "AVD1":
      return .dv
    case "AVDN", "AVDH": return .dnxhd
    case "FFV1": return .ffv1
    case "HFYU": return .huffyuv
    case "FFVH": return .ffvhuff
    case "ULRA", "ULRG", "ULY0", "ULY2", "ULY4", "ULH0", "ULH2", "ULH4", "UQY0", "UQY2", "UQY4", "UQRG", "UQRA",
         "UMY2", "UMH2", "UMY4", "UMH4", "UMRG", "UMRA":
      return .utVideo
    case "MAGY", "M8RG", "M8RA", "M8G0", "M8Y0", "M8Y2", "M8Y4", "M8YA", "M0RG", "M0RA", "M0G0", "M0Y0", "M0Y2",
         "M0Y4", "M2RG", "M2RA":
      return .magicYuv
    default: return nil
    }
  }

  /// Whether a BITMAPINFOHEADER compression code belongs here (readers keep the whole header for these).
  static func handlesCompression(_ compression: UInt32) -> Bool {
    compression == 1 || compression == 2 || codec(tag: Bytes.fourCC(compression)) != nil
  }

  /// The configuration of [track], or nil when none of these decoders takes it.
  static func config(_ track: MediaTrack) -> ClassicVideoConfig? {
    guard track.kind == .video || track.kind == .other else { return nil }
    let id = track.codecId
    if id == "V_FFV1" {
      // Matroska's native id: the codec data is the private data itself.
      return ClassicVideoConfig(codec: .ffv1, tag: "FFV1", width: track.width, height: track.height, bitCount: 0,
                                extra: track.codecPrivate ?? Data(), palette: nil, track: track)
    }
    if id == dvId {
      return ClassicVideoConfig(codec: .dv, tag: "DVSD", width: track.width, height: track.height, bitCount: 0, extra: Data(),
                                palette: nil, track: track)
    }
    if id == binkId || id == smackerId {
      return ClassicVideoConfig(codec: id == binkId ? .bink : .smacker, tag: id, width: track.width, height: track.height,
                                bitCount: 0, extra: track.codecPrivate ?? Data(), palette: nil, track: track)
    }
    if id == VfwBitmapHeader.codecId, let header = VfwBitmapHeader.of(track) {
      let tag = Bytes.fourCC(header.compression)
      let codec: ClassicVideoCodec? = header.compression == 1 || header.compression == 2 ? .msRle : codec(tag: tag)
      guard let codec, let raw = track.codecPrivate else { return nil }
      // Everything after the 40-byte header is codec data (writers disagree on whether biSize
      // counts it).
      let extra = raw.count > VfwBitmapHeader.size ? raw.subdata(in: (raw.startIndex + VfwBitmapHeader.size)..<raw.endIndex) : Data()
      return ClassicVideoConfig(codec: codec, tag: tag, width: header.width, height: abs(header.height), bitCount: header.bitCount,
                                extra: extra, palette: vfwPalette(extra, bitCount: header.bitCount), track: track)
    }
    var entry: Data?
    var tag = ""
    if id.hasPrefix("V_QUICKTIME/") {
      tag = String(id.dropFirst("V_QUICKTIME/".count))
      entry = track.codecPrivate
    } else if id == "V_QUICKTIME", let p = track.codecPrivate, p.count >= 8 {
      // Matroska: the image description, its own size and type first.
      tag = Bytes.fourCC(UInt32(Bytes.be(p, 4, 4)).byteSwapped)
      entry = p.subdata(in: (p.startIndex + 8)..<p.endIndex)
    }
    guard let codec = codec(tag: tag) else { return nil }
    let qt = entry.map(QuickTimeImageDescription.init) ?? nil
    return ClassicVideoConfig(codec: codec, tag: tag, width: qt?.width ?? track.width, height: qt?.height ?? track.height,
                              bitCount: qt?.depth ?? 0, extra: qt?.atoms ?? Data(), palette: qt?.palette, track: track)
  }

  static func handles(_ track: MediaTrack) -> Bool {
    guard let config = config(track) else { return false }
    return factory(config.codec) != nil
  }

  /// The frame codec for a configuration (the Mac harness uses it directly).
  static func makeCodec(_ track: MediaTrack) -> FrameCodec? {
    guard let config = config(track) else { return nil }
    return factory(config.codec)?(config)
  }

  typealias Factory = (ClassicVideoConfig) -> FrameCodec?

  /// Each decoder adds its line here.
  static func factory(_ codec: ClassicVideoCodec) -> Factory? {
    switch codec {
    case .msRle: return { WindowsRleCodec($0) }
    case .msVideo1: return { VideoOneCodec($0) }
    case .qtRle: return { AnimationRleCodec($0) }
    case .smc: return { GraphicsSmcCodec($0) }
    case .rpza: return { RoadPizzaCodec($0) }
    case .cinepak: return { CinepakCodec($0) }
    case .svq1: return { Svq1Codec($0) }
    case .indeo3: return { Indeo3Codec($0) }
    case .huffyuv, .ffvhuff: return { HuffYuvCodec($0) }
    case .utVideo: return { UtVideoCodec($0) }
    case .magicYuv: return { MagicYuvCodec($0) }
    case .ffv1: return { Ffv1Codec($0) }
    case .dv: return { DvCodec($0) }
    case .dnxhd: return { Vc3Codec($0) }
    case .smacker: return { SmackerCodec($0) }
    case .bink: return { BinkVideoCodec($0) }
    default: return nil
    }
  }

  // MARK: - Palettes

  /// The colour table after a BITMAPINFOHEADER (B, G, R, reserved per entry), for 1–8 bit formats.
  static func vfwPalette(_ d: Data, bitCount: Int) -> [UInt32]? {
    guard bitCount > 0, bitCount <= 8 else { return nil }
    let count = min(d.count / 4, 1 << bitCount)
    guard count > 0 else { return nil }
    return (0..<count).map { i in
      let o = d.startIndex + i * 4
      return 0xFF00_0000 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 1]) << 8 | UInt32(d[o])
    }
  }
}

/// A QuickTime video sample description (after the box size and type): the size, depth, colour
/// table and the child atoms.
struct QuickTimeImageDescription {
  let width: Int
  let height: Int
  let depth: Int
  let palette: [UInt32]?
  let atoms: Data

  init?(_ d: Data) {
    guard d.count >= 78 else { return nil }
    let b = [UInt8](d)
    width = Bytes.u16be(b, 24)
    height = Bytes.u16be(b, 26)
    let rawDepth = Bytes.u16be(b, 74)
    let tableId = Int(Int16(bitPattern: UInt16(Bytes.u16be(b, 76))))
    var at = 78
    // Depths 33–40 are gray at depth − 32.
    let bits = rawDepth > 32 ? rawDepth - 32 : rawDepth
    depth = rawDepth
    var table: [UInt32]?
    if bits <= 8, bits > 0 {
      if rawDepth > 32 {
        table = QuickTimeImageDescription.grayRamp(bits)
      } else if tableId == 0, at + 8 <= b.count {
        // An inline colour table: seed, flags, last index, then index, R, G, B (16-bit each).
        let flags = Bytes.u16be(b, at + 4), last = Bytes.u16be(b, at + 6)
        at += 8
        var colours = [UInt32](repeating: 0xFF00_0000, count: 1 << bits)
        if last < 256 {
          // Flag 0x8000: the entries are in order and their index fields mean nothing.
          for k in 0...last where at + 8 <= b.count {
            let index = flags & 0x8000 != 0 ? k : Bytes.u16be(b, at)
            if index < colours.count {
              colours[index] = 0xFF00_0000 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 4]) << 8 | UInt32(b[at + 6])
            }
            at += 8
          }
        }
        table = colours
      } else {
        table = QuickTimeImageDescription.defaultPalette(bits)
      }
    }
    palette = table
    atoms = at < b.count ? Data(b[at...]) : Data()
  }

  /// A ramp from white (index 0) to black.
  static func grayRamp(_ bits: Int) -> [UInt32] {
    let n = 1 << bits
    return (0..<n).map { i in
      let v = UInt32(255 - i * 255 / (n - 1))
      return 0xFF00_0000 | v << 16 | v << 8 | v
    }
  }

  /// The system colour tables of the classic Macintosh for 1, 2, 4 and 8 bits.
  static func defaultPalette(_ bits: Int) -> [UInt32] {
    func rgb(_ r: UInt32, _ g: UInt32, _ b: UInt32) -> UInt32 { 0xFF00_0000 | r << 16 | g << 8 | b }
    switch bits {
    case 1: return [rgb(255, 255, 255), rgb(0, 0, 0)]
    case 2: return [rgb(255, 255, 255), rgb(172, 172, 172), rgb(85, 85, 85), rgb(0, 0, 0)]
    case 4:
      return [rgb(255, 255, 255), rgb(252, 243, 5), rgb(255, 100, 2), rgb(221, 8, 6), rgb(242, 8, 132), rgb(70, 0, 165),
              rgb(0, 0, 212), rgb(2, 171, 234), rgb(31, 183, 20), rgb(0, 100, 17), rgb(86, 44, 5), rgb(144, 113, 58),
              rgb(192, 192, 192), rgb(128, 128, 128), rgb(64, 64, 64), rgb(0, 0, 0)]
    default:
      // The 6 × 6 × 6 cube from white down (without black), then ramps of red, green, blue and
      // gray over the levels the cube skips, then black.
      var out: [UInt32] = []
      let steps: [UInt32] = [255, 204, 153, 102, 51, 0]
      for r in steps { for g in steps { for b in steps where !(r == 0 && g == 0 && b == 0) { out.append(rgb(r, g, b)) } } }
      let ramp: [UInt32] = [238, 221, 187, 170, 136, 119, 85, 68, 34, 17]
      for v in ramp { out.append(rgb(v, 0, 0)) }
      for v in ramp { out.append(rgb(0, v, 0)) }
      for v in ramp { out.append(rgb(0, 0, v)) }
      for v in ramp { out.append(rgb(v, v, v)) }
      out.append(rgb(0, 0, 0))
      return out
    }
  }
}
