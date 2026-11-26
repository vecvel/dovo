// OWNER: NAT-01
// EXTENDED: NAT-09
//
// What the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md) and the Core Media formats it
// hands Apple's renderers:
//
// - Video: H.264 (avcC) and HEVC (hvcC), only where the device decodes them in hardware, with the
//   track's colour (HDR10, HLG, mastering display and content light levels) and Dolby Vision
//   (`dvh1` with its dvcC/dvvC record where the device decodes it, else the HEVC base layer).
//   MPEG-1 / MPEG-2 go to VideoToolbox where the device decodes them in hardware. Every other
//   video codec with a software decoder (NativeVideoDecoders) has no format here: the player
//   decodes it itself.
// - Audio: AAC, AC3, E-AC3 and MP3 go to the audio renderer compressed; FLAC, Opus and ALAC are
//   decoded to PCM first (NativeAudioDecoder); DTS, TrueHD, Vorbis, WMA, multichannel Opus and
//   linear PCM (AVI, ASF, Blu-ray LPCM) by Dovo's own decoders. Every codec also has a decoder
//   input, so the MP4 writer can re-encode any of them to AAC.
// - Every container reader (MediaReader.swift) names its codecs with these Matroska codec ids.
// - Subtitles: SRT, SSA/ASS (rendered by NativeAssRenderer) and PGS pictures (NativePgsDecoder).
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

  /// MPEG-1 / MPEG-2 video: the hardware path where VideoToolbox decodes it in hardware (the
  /// sequence header travels in-band, see `mpegSequenceHeader`), else Dovo's own decoder.
  static let mpegVideoCodecs: [String: CMVideoCodecType] = [
    "V_MPEG2": kCMVideoCodecType_MPEG2Video,
    "V_MPEG1": kCMVideoCodecType_MPEG1Video,
  ]

  /// Teletext is text the TS reader decoded (each packet shows until the next); DVB subtitles are
  /// pictures like PGS (NativeDvbSubtitleDecoder).
  enum SubtitleKind { case srt, ass, pgs, vobsub, dvb, teletext }

  static func subtitleKind(_ t: MediaTrack) -> SubtitleKind? {
    guard t.kind == .subtitle, !t.unsupportedEncoding else { return nil }
    switch t.codecId {
    // WebVTT cues arrive as SRT-style text with ASS tags for their settings (MkvDemuxer, Mp4Demuxer).
    case "S_TEXT/UTF8", "S_TEXT/WEBVTT", "D_WEBVTT/SUBTITLES", "D_WEBVTT/CAPTIONS": return .srt
    case "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA": return .ass
    case "S_HDMV/PGS": return .pgs
    case "S_VOBSUB": return .vobsub
    case "S_DVBSUB": return .dvb
    case TeletextSubtitleDecoder.codecId: return .teletext
    default: return nil
    }
  }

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

  /// The format description of video track [t]; [baseLayer]: a Dolby Vision stream as its plain
  /// HEVC base layer (the pictures as coded, without the Dolby Vision processing).
  static func video(_ t: MediaTrack, baseLayer: Bool = false) -> CMVideoFormatDescription? {
    if let codec = mpegVideoCodecs[t.codecId] { return mpegVideo(t, codec) }
    if t.codecId == "V_VP9" { return vp9(t) }
    if t.codecId == "V_AV1" { return av1(t) }
    guard t.kind == .video, !t.unsupportedEncoding, let (codec, atom) = videoCodecs[t.codecId],
          let config = t.codecPrivate, config.count > 6, t.width > 0, t.height > 0,
          hardwareDecodes(codec) else { return nil }
    var extensions = colourExtensions(t)
    addPixelAspect(t, to: &extensions)
    // Dolby Vision on HEVC: the full picture where the device decodes it, else the base layer.
    if !baseLayer, codec == kCMVideoCodecType_HEVC, let dv = t.dolbyVision, hardwareDecodes(kCMVideoCodecType_DolbyVisionHEVC) {
      var dvExtensions = extensions
      dvExtensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: config, dv.type: dv.record]
      if let description = make(kCMVideoCodecType_DolbyVisionHEVC, t, dvExtensions) { return description }
    }
    extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: config]
    return make(codec, t, extensions)
  }

  /// AV1 for VideoToolbox, only where the device decodes it in hardware (A17 Pro, M3 and later;
  /// never the simulator shortcut): elsewhere the dav1d decoder plays it. The track's av1C record
  /// (4 bytes plus optional config OBUs) is the sample description's extension atom.
  private static func av1(_ t: MediaTrack) -> CMVideoFormatDescription? {
    let codec: CMVideoCodecType = 0x6176_3031 // 'av01'
    guard t.kind == .video, !t.unsupportedEncoding, t.width > 0, t.height > 0, let config = t.codecPrivate,
          config.count >= 4, VTIsHardwareDecodeSupported(codec) else { return nil }
    var extensions = colourExtensions(t)
    addPixelAspect(t, to: &extensions)
    extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["av1C": config]
    return make(codec, t, extensions)
  }

  /// MPEG-1 / MPEG-2 for VideoToolbox, only where the device decodes it in hardware (never the
  /// simulator shortcut: there Dovo's own decoder plays it).
  private static func mpegVideo(_ t: MediaTrack, _ codec: CMVideoCodecType) -> CMVideoFormatDescription? {
    guard t.kind == .video, !t.unsupportedEncoding, t.width > 0, t.height > 0,
          VTIsHardwareDecodeSupported(codec) else { return nil }
    var extensions = colourExtensions(t)
    addPixelAspect(t, to: &extensions)
    return make(codec, t, extensions)
  }

  /// Anamorphic tracks: the pixel aspect ratio that stretches the coded size to the display size.
  private static func addPixelAspect(_ t: MediaTrack, to extensions: inout [CFString: Any]) {
    guard let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0, dw * t.height != dh * t.width else { return }
    let h = dw * t.height, v = dh * t.width, g = gcd(h, v)
    extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
      kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: h / g,
      kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: v / g,
    ]
  }

  /// The sequence header (with its extensions) of an MPEG-1 / MPEG-2 track's CodecPrivate, for
  /// keyframes that carry none: a hardware decoder can then start at any keyframe after a seek.
  static func mpegSequenceHeader(_ t: MediaTrack) -> Data? {
    guard mpegVideoCodecs[t.codecId] != nil, let config = t.codecPrivate else { return nil }
    let bytes = [UInt8](config)
    var start: Int?
    var i = 0
    while i + 3 < bytes.count {
      if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
        let code = bytes[i + 3]
        if start == nil, code == 0xB3 {
          start = i
        } else if let start, code == 0x00 || code == 0xB8 {
          return Data(bytes[start..<i])
        }
        i += 3
      } else {
        i += 1
      }
    }
    return start.map { Data(bytes[$0...]) }
  }

  /// [data] with [header] in front unless its first start code already is a sequence header.
  static func withMpegSequenceHeader(_ data: Data, header: Data) -> Data {
    let carries: Bool = data.withUnsafeBytes { raw in
      let b = raw.bindMemory(to: UInt8.self)
      var i = 0
      while i + 3 < min(b.count, 64) {
        if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { return b[i + 3] == 0xB3 }
        i += 1
      }
      return false
    }
    return carries ? data : header + data
  }

  private static func make(_ codec: CMVideoCodecType, _ t: MediaTrack, _ extensions: [CFString: Any]) -> CMVideoFormatDescription? {
    // A size no decoder takes (a damaged header) describes nothing.
    guard (0...65535).contains(t.width), (0...65535).contains(t.height) else { return nil }
    var description: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreate(
      allocator: kCFAllocatorDefault, codecType: codec, width: Int32(t.width), height: Int32(t.height),
      extensions: extensions as CFDictionary, formatDescriptionOut: &description)
    return status == noErr ? description : nil
  }

  /// VP9 for Apple's decoder where the device has one (after registering the supplemental
  /// decoder), with a `vpcC` built from the WebM CodecPrivate features (profile 1, level 2, bit
  /// depth 3, chroma subsampling 4) and the track's colour; nil sends VP9 to Dovo's own decoder.
  private static func vp9(_ t: MediaTrack) -> CMVideoFormatDescription? {
    guard t.kind == .video, !t.unsupportedEncoding, t.width > 0, t.height > 0 else { return nil }
    if #available(iOS 26.2, *) { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9) }
    guard VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) else { return nil }
    var profile = 0, level = 0, bitDepth = t.bitDepth ?? 8, chroma = 1
    if let cp = t.codecPrivate {
      let b = [UInt8](cp)
      var i = 0
      while i + 2 <= b.count {
        let id = b[i], length = Int(b[i + 1])
        guard i + 2 + length <= b.count else { break }
        if length >= 1 {
          let v = Int(b[i + 2])
          switch id {
          case 1: profile = v
          case 2: level = v
          case 3: bitDepth = v
          case 4: chroma = v
          default: break
          }
        }
        i += 2 + length
      }
    }
    if bitDepth > 8 && profile < 2 { profile = 2 }
    if level == 0 {
      // Level from the picture size (VP9 levels 2.0 to 6.0) when the container does not say.
      let samples = t.width * t.height
      let limits = [(36_864, 10), (73_728, 11), (122_880, 20), (245_760, 21), (552_960, 30), (983_040, 31),
                    (2_228_224, 40), (8_912_896, 50), (35_651_584, 60)]
      level = limits.first { samples <= $0.0 }?.1 ?? 62
    }
    let c = t.colour
    var vpcc = Data([1, 0, 0, 0])
    vpcc.append(UInt8(truncatingIfNeeded: profile))
    vpcc.append(UInt8(truncatingIfNeeded: level))
    vpcc.append(UInt8(truncatingIfNeeded: (bitDepth << 4) | ((chroma & 7) << 1) | (c.fullRange ? 1 : 0)))
    vpcc.append(UInt8(truncatingIfNeeded: c.primaries ?? 2))
    vpcc.append(UInt8(truncatingIfNeeded: c.transfer ?? 2))
    vpcc.append(UInt8(truncatingIfNeeded: c.matrix ?? 2))
    vpcc.append(contentsOf: [0, 0])
    var extensions = colourExtensions(t)
    addPixelAspect(t, to: &extensions)
    extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["vpcC": vpcc]
    return make(kCMVideoCodecType_VP9, t, extensions)
  }

  /// The colour extensions of the track's Colour element (ISO/IEC 23091-2 code points).
  private static func colourExtensions(_ t: MediaTrack) -> [CFString: Any] {
    let c = t.colour
    var out: [CFString: Any] = [:]
    switch c.primaries {
    case 1: out[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
    case 9: out[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
    case 12: out[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_P3_D65
    default: break
    }
    switch c.transfer {
    case 1, 6, 14, 15: out[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
    case 16: out[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
    case 18: out[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
    default: break
    }
    switch c.matrix {
    case 1: out[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
    case 9, 10: out[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
    case 5, 6: out[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
    default: break
    }
    if c.fullRange { out[kCMFormatDescriptionExtension_FullRangeVideo] = true }
    if let m = c.mastering, m.count == 10 {
      // SMPTE ST 2086 as carried by HEVC SEI: G, B, R primaries and the white point in 0.00002
      // units, then max and min luminance in 0.0001 cd/m², all big-endian.
      var data = Data()
      func u16(_ v: Double) { let x = UInt16(clamping: Int((v / 0.00002).rounded())); data.append(contentsOf: [UInt8(x >> 8), UInt8(x & 0xFF)]) }
      func u32(_ v: Double) { let x = UInt32(clamping: Int((v / 0.0001).rounded())); data.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: x >> (24 - 8 * $0)) }) }
      u16(m[2]); u16(m[3]); u16(m[4]); u16(m[5]); u16(m[0]); u16(m[1]); u16(m[6]); u16(m[7])
      u32(m[8]); u32(m[9])
      out[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = data
    }
    if let cll = c.maxCll, let fall = c.maxFall {
      let a = UInt16(clamping: cll), b = UInt16(clamping: fall)
      out[kCMFormatDescriptionExtension_ContentLightLevelInfo] = Data([UInt8(a >> 8), UInt8(a & 0xFF), UInt8(b >> 8), UInt8(b & 0xFF)])
    }
    return out
  }

  /// The picture size the viewer sees (display size for anamorphic files).
  static func displaySize(_ t: MediaTrack) -> CGSize {
    if let dw = t.displayWidth, let dh = t.displayHeight, dw > 0, dh > 0 {
      return CGSize(width: (Double(t.height) * Double(dw) / Double(dh)).rounded(), height: Double(t.height))
    }
    return CGSize(width: t.width, height: t.height)
  }

  private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }

  // MARK: - Audio

  /// How a track's audio reaches the renderer.
  struct Audio {
    /// Makes a decoder to PCM (every supported codec has one: the MP4 writer re-encodes from it).
    let decoderFactory: () -> NativePcmDecoder?
    /// The compressed format for the renderer, or nil when the audio goes through a decoder.
    let passthrough: CMAudioFormatDescription?
    let sampleRate: Double
    /// Frames per compressed packet (0: varies; the decoded length counts then).
    let framesPerPacket: Int
    let isAac: Bool
    /// Leading samples to drop (Opus / AAC priming).
    let delayNs: Int64

    var frameNs: Int64 { framesPerPacket > 0 ? Bytes.ns(Double(framesPerPacket) / sampleRate * 1_000_000_000) : 20_000_000 }

    /// A fresh decoder to PCM (each player or writer owns its own: decoders keep state), with
    /// click-free gaps where a damaged packet decodes to nothing.
    func makeDecoder() -> NativePcmDecoder? {
      guard let decoder = decoderFactory() else { return nil }
      return decoder is NativeAudioConcealer ? decoder : NativeAudioConcealer(decoder)
    }
  }

  static func isAac(_ id: String) -> Bool { id == "A_AAC" || id.hasPrefix("A_AAC/") }

  static func audio(_ t: MediaTrack) -> Audio? {
    guard t.kind == .audio, !t.unsupportedEncoding else { return nil }
    var asbd = AudioStreamBasicDescription()
    var cookies: [Data?] = [nil]
    var frames = 0
    var rate = t.sampleRate
    var channels = t.channels
    var passthrough = true
    switch t.codecId {
    case let id where isAac(id):
      guard let asc = t.codecPrivate ?? synthesizedAsc(t), let info = parseAsc(asc) else { return nil }
      rate = info.sampleRate
      if info.channels > 0 { channels = info.channels }
      frames = 1024
      asbd.mFormatID = kAudioFormatMPEG4AAC
      cookies = [esds(asc)]
    case "A_AC3":
      frames = 1536
      asbd.mFormatID = kAudioFormatAC3
    case "A_EAC3":
      frames = 1536
      asbd.mFormatID = kAudioFormatEnhancedAC3
    case "A_MPEG/L3":
      frames = rate < 32000 ? 576 : 1152
      asbd.mFormatID = kAudioFormatMPEGLayer3
    case "A_FLAC":
      guard let info = flacStreamInfo(t.codecPrivate) else { return nil }
      rate = info.sampleRate
      channels = info.channels
      frames = info.blockSize
      asbd.mFormatID = kAudioFormatFLAC
      asbd.mFormatFlags = info.depthFlag
      cookies = info.cookies
      passthrough = false
    case "A_OPUS":
      if let head = t.codecPrivate.flatMap(OpusHead.init), head.family != 0 {
        // Multichannel and ambisonic (RFC 7845 families 1 and 255, RFC 8486 families 2 and 3):
        // Dovo's multistream layer over AudioToolbox's mono / stereo Opus decoder.
        guard OpusMultistreamDecoder(head: head) != nil else { return nil }
        return Audio(decoderFactory: { OpusMultistreamDecoder(head: head) }, passthrough: nil, sampleRate: 48000,
                     framesPerPacket: 960, isAac: false, delayNs: t.codecDelayNs)
      }
      // Mapping family 0: mono / stereo straight through AudioToolbox.
      guard channels >= 1, channels <= 2 else { return nil }
      rate = 48000
      frames = 960
      asbd.mFormatID = kAudioFormatOpus
      passthrough = false
    case "A_TRUEHD", "A_MLP":
      // Dovo's own decoder (the speaker layout comes from the stream's first major sync).
      guard t.codecId == "A_TRUEHD", t.sampleRate > 0, t.channels > 0 else { return nil }
      let rate = t.sampleRate, count = t.channels
      return Audio(decoderFactory: { TrueHdDecoder(sampleRate: rate, channels: count) }, passthrough: nil,
                   sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_DTS":
      // Dovo's own DTS decoder: the core, DTS-HD Master Audio through its XLL extension, and
      // DTS-UHD (DTS:X Profile 2/3), recognized by its sync word.
      guard t.sampleRate > 0, t.channels > 0 else { return nil }
      let rate = t.sampleRate, count = t.channels
      return Audio(decoderFactory: { DtsDecoder(sampleRate: rate, channels: count) }, passthrough: nil,
                   sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_PCM/INT/LIT", "A_PCM/INT/BIG", "A_PCM/FLOAT/IEEE", "A_PCM/FLOAT/IEEE/BE":
      // Linear PCM (AVI, ASF, Blu-ray LPCM, WAV / AIFF / CAF): converted to Float32 by Dovo's own decoder.
      let rate = t.sampleRate, count = t.channels, bits = t.bitDepth ?? 16
      let big = t.codecId.hasSuffix("/BIG") || t.codecId.hasSuffix("/BE"), float = t.codecId.hasPrefix("A_PCM/FLOAT")
      let make = { LinearPcmDecoder(sampleRate: rate, channels: count, bits: bits, bigEndian: big, isFloat: float) }
      guard make() != nil else { return nil }
      return Audio(decoderFactory: make, passthrough: nil, sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_PCM/ALAW", "A_PCM/MULAW":
      let rate = t.sampleRate, count = t.channels, aLaw = t.codecId == "A_PCM/ALAW"
      let make = { G711Decoder(sampleRate: rate, channels: count, aLaw: aLaw) }
      guard make() != nil else { return nil }
      return Audio(decoderFactory: make, passthrough: nil, sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_VORBIS":
      // Dovo's own Vorbis decoder (the three header packets are Xiph-laced in CodecPrivate).
      guard let config = t.codecPrivate, let probe = VorbisDecoder(codecPrivate: config) else { return nil }
      return Audio(decoderFactory: { VorbisDecoder(codecPrivate: config) }, passthrough: nil,
                   sampleRate: probe.sampleRate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_MS/ACM":
      // A WAVEFORMATEX in CodecPrivate: WMA 7/8, Pro and Lossless by format tag go to Dovo's own
      // decoders; any other ACM format stays with libmpv.
      guard let config = t.codecPrivate, let format = WmaFormat(waveFormat: config),
            let probe = format.makeDecoder() else { return nil }
      return Audio(decoderFactory: { format.makeDecoder() }, passthrough: nil, sampleRate: probe.sampleRate,
                   framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_MPEG/L1", "A_MPEG/L2":
      // MPEG audio layers I and II: AudioToolbox where the system decodes them, else Dovo's own.
      guard t.sampleRate > 0 else { return nil }
      let rate = t.sampleRate, count = t.channels > 0 ? t.channels : 2, layer = t.codecId == "A_MPEG/L1" ? 1 : 2
      return Audio(decoderFactory: { MpegAudioDecoders.make(layer: layer, sampleRate: rate, channels: count) },
                   passthrough: nil, sampleRate: rate, framesPerPacket: 0, isAac: false, delayNs: 0)
    case "A_ALAC":
      guard let config = t.codecPrivate, let info = alacConfig(config) else { return nil }
      rate = info.sampleRate
      channels = info.channels
      frames = info.frames
      asbd.mFormatID = kAudioFormatAppleLossless
      cookies = [config]
      passthrough = false
    case let id where id.hasPrefix("A_REAL/"):
      // RealAudio: Dovo's own decoders (RealMediaCodecs).
      return RealMediaCodecs.audio(t)
    default:
      return nil
    }
    guard rate > 0, channels > 0 else { return nil }
    asbd.mSampleRate = rate
    asbd.mChannelsPerFrame = UInt32(channels)
    asbd.mFramesPerPacket = UInt32(frames)
    let input = NativeAudioInput(asbd: asbd, cookies: cookies)
    var description: CMAudioFormatDescription?
    if passthrough {
      let cookie = cookies.first ?? nil
      let status: OSStatus = withUnsafePointer(to: asbd) { pointer in
        if let cookie {
          return cookie.withUnsafeBytes {
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: pointer, layoutSize: 0, layout: nil,
                                           magicCookieSize: cookie.count, magicCookie: $0.baseAddress, extensions: nil,
                                           formatDescriptionOut: &description)
          }
        }
        return CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: pointer, layoutSize: 0, layout: nil,
                                              magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                              formatDescriptionOut: &description)
      }
      guard status == noErr, description != nil else { return nil }
    } else if NativeAudioDecoder(input) == nil {
      // AudioToolbox can't decode it on this system: libmpv plays the file.
      return nil
    }
    return Audio(decoderFactory: { NativeAudioDecoder(input) }, passthrough: description, sampleRate: rate,
                 framesPerPacket: frames, isAac: isAac(t.codecId), delayNs: t.codecDelayNs)
  }

  /// A frame's length when the track gives none (laced audio, packets without a duration).
  static func frameDurationNs(_ t: MediaTrack) -> Int64? {
    guard t.kind == .audio, t.sampleRate > 0 else { return nil }
    let frames: Double
    switch t.codecId {
    case let id where isAac(id): frames = 1024
    case "A_AC3", "A_EAC3": frames = 1536
    case "A_MPEG/L3": frames = t.sampleRate < 32000 ? 576 : 1152
    case "A_MPEG/L2": frames = 1152
    case "A_MPEG/L1": frames = 384
    case "A_OPUS": return 20_000_000
    default: return nil
    }
    guard t.sampleRate > 0 else { return nil }
    return Bytes.ns(frames / t.sampleRate * 1_000_000_000)
  }

  private struct AscInfo {
    let sampleRate: Double
    let channels: Int
  }

  private static let aacRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                                           16000, 12000, 11025, 8000, 7350]

  /// The core sample rate and channel count of an AudioSpecificConfig.
  private static func parseAsc(_ asc: Data) -> AscInfo? {
    var bits = BitReader([UInt8](asc))
    guard var objectType = bits.read(5) else { return nil }
    if objectType == 31 { objectType = 32 + (bits.read(6) ?? 0) }
    guard let index = bits.read(4) else { return nil }
    let rate: Double
    if index == 15 {
      guard let explicit = bits.read(24) else { return nil }
      rate = Double(explicit)
    } else {
      guard index < aacRates.count else { return nil }
      rate = aacRates[index]
    }
    let channels = bits.read(4) ?? 0
    return AscInfo(sampleRate: rate, channels: channels == 7 ? 8 : channels)
  }

  /// An AAC-LC AudioSpecificConfig for old-style codec ids that carry no CodecPrivate.
  private static func synthesizedAsc(_ t: MediaTrack) -> Data? {
    guard let index = aacRates.firstIndex(of: t.sampleRate), t.channels > 0, t.channels < 8 else { return nil }
    let objectType = t.codecId.contains("SBR") ? 5 : 2
    let bits = objectType << 11 | index << 7 | t.channels << 3
    return Data([UInt8(bits >> 8), UInt8(bits & 0xFF)])
  }

  /// The MPEG-4 elementary stream descriptor AudioToolbox takes as an AAC magic cookie.
  static func esds(_ asc: Data) -> Data {
    var out = Data()
    func descriptor(_ tag: UInt8, _ size: Int) {
      out.append(tag)
      for shift in stride(from: 21, through: 7, by: -7) { out.append(UInt8((size >> shift) & 0x7F) | 0x80) }
      out.append(UInt8(size & 0x7F))
    }
    descriptor(0x03, 3 + 5 + 13 + 5 + asc.count)
    out.append(contentsOf: [0, 0, 0]) // ES_ID, flags
    descriptor(0x04, 13 + 5 + asc.count)
    out.append(contentsOf: [0x40, 0x15]) // MPEG-4 audio, audio stream
    out.append(contentsOf: [UInt8](repeating: 0, count: 11)) // buffer size, max and average bitrate
    descriptor(0x05, asc.count)
    out.append(asc)
    return out
  }

  private struct FlacInfo {
    let sampleRate: Double
    let channels: Int
    let blockSize: Int
    /// kAppleLosslessFormatFlag_16/20/24BitSourceData for the stream's bit depth.
    let depthFlag: UInt32
    let cookies: [Data?]
  }

  /// STREAMINFO of a Matroska FLAC CodecPrivate ("fLaC" + metadata blocks), with the cookie
  /// layouts AudioToolbox may take (the `dfLa` box body, the bare block); its FLAC decoder on
  /// current systems takes none (FLAC frames carry their own format), so no cookie comes last.
  private static func flacStreamInfo(_ data: Data?) -> FlacInfo? {
    guard let data else { return nil }
    var bytes = [UInt8](data)
    if bytes.starts(with: Array("fLaC".utf8)) { bytes.removeFirst(4) }
    guard bytes.count >= 38, bytes[0] & 0x7F == 0 else { return nil }
    let info = Array(bytes[4..<38])
    let maxBlock = Int(info[2]) << 8 | Int(info[3])
    let rate = Int(info[10]) << 12 | Int(info[11]) << 4 | Int(info[12]) >> 4
    let channels = Int((info[12] >> 1) & 0x07) + 1
    let depth = Int((info[12] & 1) << 4 | info[13] >> 4) + 1
    guard rate > 0 else { return nil }
    let flag: UInt32 = depth <= 16 ? 1 : (depth <= 20 ? 2 : 3)
    let block = Data([0x80, 0x00, 0x00, 0x22] + info)
    return FlacInfo(sampleRate: Double(rate), channels: channels, blockSize: maxBlock, depthFlag: flag,
                    cookies: [Data([0, 0, 0, 0]) + block, block, Data(bytes), nil])
  }

  /// Frame length, channels and rate of an ALACSpecificConfig (bare or inside its atoms).
  private static func alacConfig(_ data: Data) -> (frames: Int, channels: Int, sampleRate: Double)? {
    var bytes = [UInt8](data)
    if let range = bytes.indices.first(where: { $0 + 4 <= bytes.count && Array(bytes[$0..<($0 + 4)]) == Array("alac".utf8) }) {
      // Inside an 'alac' atom: size, type, version/flags, then the config.
      bytes = Array(bytes[(range + 8)...])
    }
    guard bytes.count >= 24 else { return nil }
    func u32(_ i: Int) -> Int { Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) }
    let rate = u32(20)
    guard rate > 0 else { return nil }
    return (u32(0), Int(bytes[9]), Double(rate))
  }
}

/// Reads big-endian bit fields.
struct BitReader {
  private let bytes: [UInt8]
  private(set) var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  mutating func read(_ n: Int) -> Int? {
    var value = 0
    for _ in 0..<n {
      let byte = position / 8
      guard byte < bytes.count else { return nil }
      value = value << 1 | Int((bytes[byte] >> (7 - UInt8(position % 8))) & 1)
      position += 1
    }
    return value
  }
}
