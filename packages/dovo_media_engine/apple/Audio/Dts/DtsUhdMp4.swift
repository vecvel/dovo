// OWNER: NAT-05
//
// DTS-UHD in MP4 (ETSI TS 103 491 V1.2.1 Annex B): a `dtsx` (decoder profile 2) or `dtsy`
// (profile 3) sample entry carries a DTSUHDSpecificBox (`udts`), and each sample is one DTS-UHD
// frame with its sync word. An MP4 reader hands the box to DtsUhdConfig (or straight to
// DtsUhdDecoder(config:)) and the samples to DtsUhdDecoder.decode.

import Foundation

/// The DTSUHDSpecificBox (`udts`, Table B-2).
struct DtsUhdConfig {
  /// The sample entry four-character codes of DTS-UHD tracks.
  static let codingNames: Set<String> = ["dtsx", "dtsy"]

  /// DecoderProfile (DecoderProfileCode + 2).
  let decoderProfile: Int
  /// Frame duration in samples at the base sampling frequency.
  let frameDuration: Int
  /// The largest audio payload in bytes (nil: reserved code).
  let maxPayload: Int?
  let presentationCount: Int
  /// The default presentation's channel layout, in the ETSI TS 103 584 Table 3 bits (Table B-5).
  let channelMask: UInt32
  let baseSampleRate: Int
  /// The audio samples' rate (base × 1, 2, 4 or 8).
  let sampleRate: Int
  /// Table B-8: 0–3 channel based (3 binaural), 4 ambisonic, 5 audio tracks, 6 objects, 7 mixed.
  let representation: Int
  let streamIndex: Int
  /// Per presentation: its 16-byte ID tag, when present.
  let presentationTags: [Data?]

  /// The box's payload, or the whole box (size and `udts` type first).
  init?(_ data: Data) {
    var bytes = [UInt8](data)
    if bytes.count >= 8, bytes[4] == 0x75, bytes[5] == 0x64, bytes[6] == 0x74, bytes[7] == 0x73 { // "udts"
      bytes.removeFirst(8)
    }
    guard bytes.count >= 8 else { return nil }
    var b = NativeBits(bytes)
    decoderProfile = Int(b.read(6)) + 2
    frameDuration = 512 << Int(b.read(2))
    let payloadCode = Int(b.read(3))
    maxPayload = payloadCode < 7 ? 2048 << payloadCode : nil
    presentationCount = Int(b.read(5)) + 1
    channelMask = b.read(32)
    baseSampleRate = b.bit() ? 48000 : 44100
    sampleRate = baseSampleRate << Int(b.read(2))
    representation = Int(b.read(3))
    streamIndex = Int(b.read(3))
    b.skip(1) // ExpansionBoxPresent: private DTSExpansionBoxes are ignored, as the standard allows
    let tagged = (0..<presentationCount).map { _ in b.bit() }
    b.align()
    var tags: [Data?] = []
    for present in tagged {
      guard present else { tags.append(nil); continue }
      let start = b.position / 8
      guard start + 16 <= bytes.count else { return nil }
      tags.append(Data(bytes[start..<(start + 16)]))
      b.skip(128)
    }
    presentationTags = tags
  }

  /// The default presentation's layout as an output layout: the Table B-5 speakers mapped to the
  /// DTS-UHD channel mask bits (Table 7-28) of the same positions.
  var layout: DtsUhdLayout {
    // Table B-5 bit → Table 7-28 mask bit.
    let map: [UInt32] = [0x1, 0x2, 0x2, 0x4, 0x4, 0x8, 0x10, 0x40, 0x40, 0x800, 0x800, 0x200, 0x200, 0x20, 0x80,
                         0x20, 0x1000, 0x400, 0x400, 0x100, 0x2000, 0x2000, 0x4000, 0x8000, 0x8000, 0x10000,
                         0x20000, 0x20000, 0x40000, 0x40000, 0x80000, 0x80000]
    var mask: UInt32 = 0
    for bit in 0..<32 where channelMask >> UInt32(bit) & 1 == 1 { mask |= map[bit] }
    if mask == 0 { return .surround714 }
    return mask & ~0xFFFF == 0 ? .mask(mask) : .surround714
  }
}
