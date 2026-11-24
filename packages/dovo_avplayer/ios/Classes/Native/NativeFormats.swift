// OWNER: NAT-01
//
// What the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md, phase 1) and the Core Media
// format descriptions it hands Apple's renderers:
//
// - Video: H.264 (`V_MPEG4/ISO/AVC`, avcC) and HEVC (`V_MPEGH/ISO/HEVC`, hvcC), only where the
//   device decodes them in hardware. AVSampleBufferDisplayLayer decodes the compressed frames on
//   the media engine, so no frame is copied or converted on the CPU.
// - Audio: AAC (with an esds cookie built from the AudioSpecificConfig), AC3, E-AC3 and MP3,
//   decoded by AudioToolbox inside AVSampleBufferAudioRenderer.
// - Subtitles: SRT (`S_TEXT/UTF8`) and the text of SSA/ASS lines, drawn as plain text.
//
// A file plays natively only if its video and every audio track are listed here; anything else
// stays with libmpv, so no track is ever lost.

import AudioToolbox
import CoreMedia
import Foundation
import VideoToolbox

enum NativeFormats {
  static let videoCodecs: [String: (CMVideoCodecType, String)] = [
    "V_MPEG4/ISO/AVC": (kCMVideoCodecType_H264, "avcC"),
    "V_MPEGH/ISO/HEVC": (kCMVideoCodecType_HEVC, "hvcC"),
  ]

  static func isSubtitle(_ t: MkvTrack) -> Bool {
    t.kind == .subtitle && ["S_TEXT/UTF8", "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA"].contains(t.codecId)
      && !t.unsupportedEncoding
  }

  static func isAss(_ t: MkvTrack) -> Bool { t.codecId != "S_TEXT/UTF8" }

  /// Whether the device decodes [codec] in hardware (the simulator decodes in software, which is
  /// fine for testing there).
  static func hardwareDecodes(_ codec: CMVideoCodecType) -> Bool {
    #if targetEnvironment(simulator)
    return true
    #else
    return VTIsHardwareDecodeSupported(codec)
    #endif
  }

  // MARK: - Video

  static func video(_ t: MkvTrack) -> CMVideoFormatDescription? {
    guard t.kind == .video, !t.unsupportedEncoding, let (codec, atom) = videoCodecs[t.codecId],
          let config = t.codecPrivate, config.count > 6, t.width > 0, t.height > 0,
          hardwareDecodes(codec) else { return nil }
    var extensions: [CFString: Any] = [
      kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: config],
    ]
    if let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0, dw * t.height != dh * t.width {
      // Anamorphic: the pixel aspect ratio that stretches the coded size to the display size.
      let h = dw * t.height
      let v = dh * t.width
      let g = gcd(h, v)
      extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
        kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: h / g,
        kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: v / g,
      ]
    }
    var description: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreate(
      allocator: kCFAllocatorDefault,
      codecType: codec,
      width: Int32(t.width),
      height: Int32(t.height),
      extensions: extensions as CFDictionary,
      formatDescriptionOut: &description
    )
    return status == noErr ? description : nil
  }

  /// The picture size the viewer sees (display size for anamorphic files).
  static func displaySize(_ t: MkvTrack) -> CGSize {
    if let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0 {
      // DisplayWidth/Height give the aspect; keep the coded height.
      let ratio = Double(dw) / Double(dh)
      return CGSize(width: (Double(t.height) * ratio).rounded(), height: Double(t.height))
    }
    return CGSize(width: t.width, height: t.height)
  }

  private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }

  // MARK: - Audio

  struct Audio {
    let description: CMAudioFormatDescription
    let sampleRate: Double
    let framesPerPacket: Int
  }

  static func isAac(_ id: String) -> Bool { id == "A_AAC" || id.hasPrefix("A_AAC/") }

  static func audio(_ t: MkvTrack) -> Audio? {
    guard t.kind == .audio, !t.unsupportedEncoding else { return nil }
    var asbd = AudioStreamBasicDescription()
    var cookie: Data?
    var frames = 0
    var rate = t.sampleRate
    var channels = t.channels
    switch t.codecId {
    case let id where isAac(id):
      guard let asc = t.codecPrivate ?? synthesizedAsc(t), let info = parseAsc(asc) else { return nil }
      rate = info.sampleRate
      if info.channels > 0 { channels = info.channels }
      frames = 1024
      asbd.mFormatID = kAudioFormatMPEG4AAC
      cookie = esds(asc)
    case "A_AC3":
      frames = 1536
      asbd.mFormatID = kAudioFormatAC3
    case "A_EAC3":
      frames = 1536
      asbd.mFormatID = kAudioFormatEnhancedAC3
    case "A_MPEG/L3":
      frames = rate < 32000 ? 576 : 1152
      asbd.mFormatID = kAudioFormatMPEGLayer3
    default:
      return nil
    }
    guard rate > 0, channels > 0 else { return nil }
    asbd.mSampleRate = rate
    asbd.mChannelsPerFrame = UInt32(channels)
    asbd.mFramesPerPacket = UInt32(frames)
    var description: CMAudioFormatDescription?
    let status: OSStatus
    if let cookie {
      status = cookie.withUnsafeBytes { raw in
        CMAudioFormatDescriptionCreate(
          allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
          magicCookieSize: cookie.count, magicCookie: raw.baseAddress, extensions: nil,
          formatDescriptionOut: &description)
      }
    } else {
      status = CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
    }
    guard status == noErr, let description else { return nil }
    return Audio(description: description, sampleRate: rate, framesPerPacket: frames)
  }

  /// A frame's length when the track gives none (laced audio, packets without a duration).
  static func frameDurationNs(_ t: MkvTrack) -> Int64? {
    guard t.kind == .audio, t.sampleRate > 0 else { return nil }
    let frames: Double
    switch t.codecId {
    case let id where isAac(id): frames = 1024
    case "A_AC3", "A_EAC3": frames = 1536
    case "A_MPEG/L3": frames = t.sampleRate < 32000 ? 576 : 1152
    default: return nil
    }
    return Int64(frames / t.sampleRate * 1_000_000_000)
  }

  private struct AscInfo {
    let sampleRate: Double
    let channels: Int
  }

  private static let aacRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                                           16000, 12000, 11025, 8000, 7350]

  /// The core sample rate and channel count of an AudioSpecificConfig.
  private static func parseAsc(_ asc: Data) -> AscInfo? {
    let bytes = [UInt8](asc)
    guard bytes.count >= 2 else { return nil }
    var bit = 0
    func read(_ n: Int) -> Int? {
      var value = 0
      for _ in 0..<n {
        let byte = bit / 8
        guard byte < bytes.count else { return nil }
        value = value << 1 | Int((bytes[byte] >> (7 - UInt8(bit % 8))) & 1)
        bit += 1
      }
      return value
    }
    guard var objectType = read(5) else { return nil }
    if objectType == 31 { objectType = 32 + (read(6) ?? 0) }
    guard let index = read(4) else { return nil }
    let rate: Double
    if index == 15 {
      guard let explicit = read(24) else { return nil }
      rate = Double(explicit)
    } else {
      guard index < aacRates.count else { return nil }
      rate = aacRates[index]
    }
    let channels = read(4) ?? 0
    return AscInfo(sampleRate: rate, channels: channels == 7 ? 8 : channels)
  }

  /// An AAC-LC AudioSpecificConfig for old-style codec ids that carry no CodecPrivate.
  private static func synthesizedAsc(_ t: MkvTrack) -> Data? {
    guard let index = aacRates.firstIndex(of: t.sampleRate), t.channels > 0, t.channels < 8 else { return nil }
    let objectType = t.codecId.contains("SBR") ? 5 : 2
    let bits = objectType << 11 | index << 7 | t.channels << 3
    return Data([UInt8(bits >> 8), UInt8(bits & 0xFF)])
  }

  /// The MPEG-4 elementary stream descriptor AudioToolbox takes as an AAC magic cookie.
  private static func esds(_ asc: Data) -> Data {
    var out = Data()
    func descriptor(_ tag: UInt8, _ size: Int) {
      out.append(tag)
      for shift in stride(from: 21, through: 7, by: -7) { out.append(UInt8((size >> shift) & 0x7F) | 0x80) }
      out.append(UInt8(size & 0x7F))
    }
    descriptor(0x03, 3 + 5 + 13 + 5 + asc.count)
    out.append(contentsOf: [0, 0, 0]) // ES_ID, flags
    descriptor(0x04, 13 + 5 + asc.count)
    out.append(0x40) // MPEG-4 audio
    out.append(0x15) // audio stream
    out.append(contentsOf: [0, 0, 0]) // buffer size
    out.append(contentsOf: [0, 0, 0, 0]) // max bitrate
    out.append(contentsOf: [0, 0, 0, 0]) // average bitrate
    descriptor(0x05, asc.count)
    out.append(asc)
    return out
  }

  // MARK: - Subtitles

  /// The text of one subtitle frame: SRT as is, SSA/ASS without its fields and override tags.
  static func subtitleText(_ data: Data, ass: Bool) -> String {
    var text = String(decoding: data, as: UTF8.self)
    if ass {
      // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text.
      var commas = 0
      var start = text.startIndex
      for i in text.indices where text[i] == "," {
        commas += 1
        if commas == 8 {
          start = text.index(after: i)
          break
        }
      }
      text = commas >= 8 ? String(text[start...]) : text
      text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
      text = text.replacingOccurrences(of: "\\N", with: "\n")
        .replacingOccurrences(of: "\\n", with: "\n")
        .replacingOccurrences(of: "\\h", with: " ")
    } else {
      text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
