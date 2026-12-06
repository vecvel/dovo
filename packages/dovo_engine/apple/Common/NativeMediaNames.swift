// Plain names for what a file carries, for the player's statistics: codecs (from the readers'
// codec IDs, AVI FourCCs or QuickTime sample-description types), channel layouts, and the colour
// code points of ISO/IEC 23091-2 (matrix, primaries, transfer).

import CoreMedia
import Foundation

public enum NativeMediaNames {
  // MARK: Codecs

  /// A reader codec ID ("V_MPEGH/ISO/HEVC", "A_EAC3", …) as a plain name. An `A_MS/ACM` track is
  /// named by the format tag at the start of its WAVEFORMATEX ([codecPrivate]).
  public static func codec(id: String, codecPrivate: Data? = nil) -> String {
    if id == "A_MS/ACM", let p = codecPrivate, p.count >= 2,
       let name = waveFormatNames[UInt16(p[p.startIndex]) | UInt16(p[p.startIndex + 1]) << 8] {
      return name
    }
    if let name = codecIds[id] ?? CodecPlaceholders.name(id) { return name }
    for (prefix, name) in codecPrefixes where id.hasPrefix(prefix) { return name }
    if id.hasPrefix("V_MS/VFW/") || id.hasPrefix("A_MS/") { return "Windows Media / VfW" }
    return id.isEmpty ? "Unknown" : id
  }

  private static let codecIds: [String: String] = [
    "V_MPEG4/ISO/AVC": "H.264 / AVC", "V_MPEGH/ISO/HEVC": "HEVC / H.265", "V_AV1": "AV1", "V_VP8": "VP8",
    "V_VP9": "VP9", "V_VVC": "VVC / H.266", "V_MPEG1": "MPEG-1 Video", "V_MPEG2": "MPEG-2 Video",
    "V_MPEG4/ISO/ASP": "MPEG-4 Part 2", "V_MPEG4/ISO/SP": "MPEG-4 Part 2", "V_MPEG4/ISO/AP": "MPEG-4 Part 2",
    "V_H263": "H.263", "V_FLV1": "Sorenson Spark", "V_VP6": "VP6", "V_MJPEG": "Motion JPEG", "V_THEORA": "Theora",
    "V_PRORES": "Apple ProRes", "V_VC1": "VC-1",
    "V_CINEFORM": "CineForm", "V_CFHD": "CineForm", "V_QUICKTIME/CFHD": "CineForm",
    "V_QUICKTIME/IV41": "Indeo 4", "V_QUICKTIME/IV50": "Indeo 5", "V_QUICKTIME/SVQ3": "Sorenson Video 3",
    "A_AAC": "AAC", "A_AC3": "AC-3 (Dolby Digital)", "A_EAC3": "E-AC-3 (Dolby Digital Plus)",
    "A_TRUEHD": "Dolby TrueHD", "A_MLP": "MLP", "A_DTS": "DTS", "A_DTS/UHD": "DTS:X (DTS-UHD)", "A_FLAC": "FLAC",
    "A_ALAC": "Apple Lossless", "A_OPUS": "Opus", "A_VORBIS": "Vorbis", "A_WAVPACK4": "WavPack",
    "A_MPC": "Musepack", "A_MPC8": "Musepack", "A_MPEG/L1": "MPEG Layer I",
    "A_MPEG/L2": "MPEG Layer II", "A_MPEG/L3": "MP3", "A_SPEEX": "Speex", "A_G711": "G.711",
    "A_PCM/INT/LIT": "PCM", "A_PCM/INT/BIG": "PCM", "A_PCM/FLOAT/IEEE": "PCM (float)",
    "A_PCM/FLOAT/IEEE/BE": "PCM (float)", "A_MS/ACM": "Windows Media Audio",
    "V_REAL/RV10": "RealVideo 1.0", "V_REAL/RV20": "RealVideo 2.0", "V_REAL/RV30": "RealVideo 3.0",
    "V_REAL/RV40": "RealVideo 4.0", "A_REAL/COOK": "RealAudio Cook", "A_REAL/ATRC": "ATRAC3",
    "A_REAL/14_4": "RealAudio 14.4", "A_REAL/28_8": "RealAudio 28.8", "A_REAL/SIPR": "RealAudio Sipro",
    "A_REAL/RALF": "RealAudio Lossless",
  ]
  /// The WAVE format tags the core decodes behind `A_MS/ACM`.
  private static let waveFormatNames: [UInt16: String] = [
    0x000A: "Windows Media Audio Voice", 0x0160: "Windows Media Audio 1", 0x0161: "Windows Media Audio",
    0x0162: "Windows Media Audio Pro", 0x0163: "Windows Media Audio Lossless", 0x0270: "ATRAC3",
  ]
  private static let codecPrefixes: [(String, String)] = [("A_AAC/", "AAC"), ("V_QUICKTIME/", "QuickTime video"),
                                                          ("A_QUICKTIME/", "QuickTime audio"), ("A_FLV/", "FLV audio")]

  /// A format description's media subtype (FourCC) as a plain name.
  public static func codec(fourCC: FourCharCode) -> String {
    switch fourCC {
    case kCMVideoCodecType_H264: return "H.264 / AVC"
    case kCMVideoCodecType_HEVC: return "HEVC / H.265"
    case kCMVideoCodecType_DolbyVisionHEVC: return "Dolby Vision (HEVC)"
    case 0x6176_3031: return "AV1"
    case kCMVideoCodecType_VP9: return "VP9"
    case kCMVideoCodecType_MPEG2Video: return "MPEG-2 Video"
    case kCMVideoCodecType_MPEG4Video: return "MPEG-4 Part 2"
    case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422LT,
         kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ:
      return "Apple ProRes"
    case kCMVideoCodecType_JPEG: return "Motion JPEG"
    case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD,
         kAudioFormatMPEG4AAC_ELD:
      return "AAC"
    case kAudioFormatAC3: return "AC-3 (Dolby Digital)"
    case kAudioFormatEnhancedAC3: return "E-AC-3 (Dolby Digital Plus)"
    case kAudioFormatMPEGLayer3: return "MP3"
    case kAudioFormatAppleLossless: return "Apple Lossless"
    case kAudioFormatFLAC: return "FLAC"
    case kAudioFormatOpus: return "Opus"
    case kAudioFormatLinearPCM: return "PCM"
    default:
      let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((fourCC >> $0) & 0xFF))) }
      return String(chars).trimmingCharacters(in: .whitespaces)
    }
  }

  // MARK: Containers

  static func container(_ c: MediaContainer) -> String {
    switch c {
    case .matroska: return "Matroska / WebM"
    case .mpegTs: return "MPEG-TS"
    case .mpegPs: return "MPEG-PS"
    case .avi: return "AVI"
    case .flv: return "FLV"
    case .ogg: return "Ogg"
    case .asf: return "ASF / WMV"
    case .mp4: return "MP4 / QuickTime"
    case .mxf: return "MXF"
    case .wtv: return "Windows Recorded TV"
    case .elementary: return "Raw stream"
    case .audioFile: return "Audio file"
    case .realMedia: return "RealMedia"
    }
  }

  // MARK: Audio

  /// A channel count as the usual layout name.
  public static func channels(_ count: Int) -> String? {
    switch count {
    case ..<1: return nil
    case 1: return "Mono"
    case 2: return "Stereo"
    case 3: return "2.1"
    case 6: return "5.1"
    case 7: return "6.1"
    case 8: return "7.1"
    case 10: return "5.1.4"
    case 12: return "7.1.4"
    default: return "\(count) channels"
    }
  }

  private static let noLanguageCodes: Set<String> = ["und", "mul", "zxx", "mis"]

  /// Dynamic OS-localized language name for an ISO-639 / BCP-47 tag (nil when missing or
  /// undetermined like `und`, `mul`, `zxx`, `mis`).
  public static func localizedLanguage(_ code: String?) -> String? {
    guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let primary = raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() ?? raw.lowercased()
    if noLanguageCodes.contains(primary) { return nil }
    let canonical = Locale.canonicalLanguageIdentifier(from: raw).replacingOccurrences(of: "_", with: "-")
    let name = Locale.current.localizedString(forIdentifier: canonical)
      ?? Locale.current.localizedString(forLanguageCode: canonical)
      ?? Locale.current.localizedString(forLanguageCode: primary)
    let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  // MARK: Colour (ISO/IEC 23091-2 code points)

  public static func matrix(_ code: Int?) -> String? {
    switch code {
    case 1?: return "BT.709"
    case 5?, 6?: return "BT.601"
    case 9?: return "BT.2020 (non-constant)"
    case 10?: return "BT.2020 (constant)"
    case 14?: return "ICtCp"
    case 0?: return "RGB"
    default: return nil
    }
  }

  public static func primaries(_ code: Int?) -> String? {
    switch code {
    case 1?: return "BT.709"
    case 5?: return "BT.601 PAL"
    case 6?: return "BT.601 NTSC"
    case 9?: return "BT.2020"
    case 11?: return "DCI-P3"
    case 12?: return "Display P3"
    default: return nil
    }
  }

  public static func transfer(_ code: Int?) -> String? {
    switch code {
    case 1?, 6?, 14?, 15?: return "SDR (BT.709)"
    case 13?: return "sRGB"
    case 16?: return "PQ (HDR10)"
    case 18?: return "HLG"
    default: return nil
    }
  }

  /// CoreVideo colour attachment values as plain names.
  public static func matrix(cv value: String?) -> String? {
    switch value as CFString? {
    case kCVImageBufferYCbCrMatrix_ITU_R_709_2?: return "BT.709"
    case kCVImageBufferYCbCrMatrix_ITU_R_601_4?: return "BT.601"
    case kCVImageBufferYCbCrMatrix_ITU_R_2020?: return "BT.2020 (non-constant)"
    default: return value
    }
  }

  public static func primaries(cv value: String?) -> String? {
    switch value as CFString? {
    case kCVImageBufferColorPrimaries_ITU_R_709_2?: return "BT.709"
    case kCVImageBufferColorPrimaries_ITU_R_2020?: return "BT.2020"
    case kCVImageBufferColorPrimaries_P3_D65?: return "Display P3"
    case kCVImageBufferColorPrimaries_EBU_3213?: return "BT.601 PAL"
    case kCVImageBufferColorPrimaries_SMPTE_C?: return "BT.601 NTSC"
    default: return value
    }
  }

  public static func transfer(cv value: String?) -> String? {
    switch value as CFString? {
    case kCVImageBufferTransferFunction_ITU_R_709_2?: return "SDR (BT.709)"
    case kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ?: return "PQ (HDR10)"
    case kCVImageBufferTransferFunction_ITU_R_2100_HLG?: return "HLG"
    default: return value
    }
  }
}
