// OWNER: NAT-06
//
// The Video for Windows stream header (BITMAPINFOHEADER) that Matroska carries in the CodecPrivate
// of "V_MS/VFW/FOURCC" tracks and that ASF/AVI readers map their video streams to. Software
// decoders read their FourCC and codec extra data from it.

import Foundation

/// A parsed BITMAPINFOHEADER (40 bytes, little endian) and the codec data after it.
struct VfwBitmapHeader {
  /// The Matroska codec id of tracks that carry this header.
  static let codecId = "V_MS/VFW/FOURCC"
  static let size = 40

  let width: Int
  /// The height; negative for top-down bitmaps (the magnitude is what decoders want).
  let height: Int
  let bitCount: Int
  /// The four-character compression code, upper-cased ("WMV3", "WVC1"…).
  let fourCC: String
  /// The raw compression field.
  let compression: UInt32
  let imageSize: Int
  /// Codec-specific data following the header (sequence headers, decoder configuration).
  let extraData: Data

  /// Parses [data]; nil when it is too short to be a header.
  static func parse(_ data: Data) -> VfwBitmapHeader? {
    guard data.count >= size else { return nil }
    return data.withUnsafeBytes { raw -> VfwBitmapHeader? in
      func u16(_ o: Int) -> UInt16 { UInt16(raw[o]) | UInt16(raw[o + 1]) << 8 }
      func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
      let declared = Int(u32(0))
      // The extra data follows the 40-byte header. Many writers count it in biSize (biSize = 40 +
      // its length, so a biSize covering the whole buffer still starts it at 40); only the larger
      // bitmap headers (V4: 108, V5: 124 bytes) come before it in full.
      let headerSize = (declared == 108 || declared == 124) && declared <= data.count ? declared : size
      let compression = u32(16)
      let start = data.startIndex
      return VfwBitmapHeader(
        width: Int(Int32(bitPattern: u32(4))),
        height: Int(Int32(bitPattern: u32(8))),
        bitCount: Int(u16(14)),
        fourCC: fourCCString(compression),
        compression: compression,
        imageSize: Int(u32(20)),
        extraData: Data(data[(start + headerSize)..<data.endIndex]))
    }
  }

  /// The header of [track] when it is a VFW-mode track.
  static func of(_ track: MediaTrack) -> VfwBitmapHeader? {
    guard track.codecId == codecId, let data = track.codecPrivate else { return nil }
    return parse(data)
  }

  /// The FourCC of a compression code (the first character is the low byte), upper-cased, with
  /// unprintable characters replaced so the result is always four characters.
  static func fourCCString(_ code: UInt32) -> String {
    var chars = [Character]()
    for shift in stride(from: 0, to: 32, by: 8) {
      let byte = UInt8(truncatingIfNeeded: code >> UInt32(shift))
      chars.append((0x20..<0x7F).contains(byte) ? Character(UnicodeScalar(byte)) : "?")
    }
    return String(chars).uppercased()
  }
}

/// The software decoders of VFW-mode tracks, by FourCC. `NativeVideoDecoders` routes the
/// "V_MS/VFW/FOURCC" codec id here; decoders of other FourCCs add one entry each. FourCCs without
/// an entry go to `VfwFamilyDecoders`, which picks the MPEG-4 Part 2, H.263 or Motion JPEG decoder
/// from the header's tag or extra data.
enum VfwVideoDecoders {
  typealias Factory = (VfwBitmapHeader, MediaTrack) -> NativeVideoDecoder?

  static let factories: [String: Factory] = {
    let rust: Factory = { _, track in CoreVideoDecoder(track: track) }
    var all: [String: Factory] = [
      "WMV3": rust,
      "WMVP": rust,
      "WVC1": rust,
      "WMVA": rust,
      "WVP2": rust,
      "VP31": rust,
      "I263": rust,
    ]
    // H.263 (versions 1 and 2) under the FourCCs capture and conferencing codecs gave it.
    for tag in ["H263", "X263", "T263", "L263", "M263", "U263", "S263", "VX1K"] {
      all[tag] = rust
    }
    // Windows Media Video 7 / 8 and MS-MPEG-4 v1-v3 under all their FourCCs.
    for tag in ["MPG4", "MP41", "MP42", "DIV2", "MP43", "DIV3", "MPG3", "DIV4", "DIV5", "DIV6",
                "DVX3", "AP41", "COL0", "COL1", "WMV1", "WMV2", "GXVE"] {
      all[tag] = rust
    }
    // Classic, archival lossless, and broadcast/pro codecs (Cinepak, Indeo 3, MS Video 1,
    // MS RLE, Apple QTRLE/SMC/RPZA, SVQ1, DV, VC-3/DNxHD, FFV1, HuffYUV, Ut Video, MagicYUV).
    for tag in NativeVideoDecoders.classicQuickTimeTags {
      all[tag] = rust
    }
    return all
  }()

  /// The largest picture side a VFW header may give (a damaged one asks for gigabytes).
  static let maxSide = 16384

  static func make(for track: MediaTrack) -> NativeVideoDecoder? {
    guard let header = VfwBitmapHeader.of(track), abs(header.width) <= maxSide, abs(header.height) <= maxSide,
          abs(track.width) <= maxSide, abs(track.height) <= maxSide else { return nil }
    if let factory = factories[header.fourCC] { return factory(header, track) }
    if header.compression == 1 || header.compression == 2 { return CoreVideoDecoder(track: track) }
    return VfwFamilyDecoders.make(track)
  }

  static func handles(_ track: MediaTrack) -> Bool {
    guard let header = VfwBitmapHeader.of(track) else { return false }
    return factories[header.fourCC] != nil || header.compression == 1 || header.compression == 2 || VfwFamilyDecoders.handles(track)
  }
}
