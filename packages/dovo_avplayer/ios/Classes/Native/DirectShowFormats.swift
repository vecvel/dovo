// OWNER: NAT-07
//
// DirectShow media types (AM_MEDIA_TYPE: major type, subtype, format type and format block) as the
// engine's tracks (docs/v1.2/player/NATIVE_ENGINE.md, containers). Windows Media Center recordings
// describe their streams with them: WTV in its stream descriptor chunks (WtvDemuxer), DVR-MS in
// ASF stream properties of the binary media type (AsfDemuxer). Format blocks: WAVEFORMATEX (and
// MPEG1WAVEFORMATEX), VIDEOINFOHEADER / VIDEOINFOHEADER2 and MPEG2VIDEOINFO (its sequence header
// becomes the MPEG-2 track's configuration); "copy-protection processed" types carry the real
// subtype and format type in their last 32 bytes.

import Foundation

enum DirectShowFormats {
  enum Stream {
    case video(RiffVideo)
    case audio(MediaTrack, AudioFrameKind?)
    case subtitle(MediaTrack)
  }

  static let videoType = AsfDemuxer.guid("73646976-0000-0010-8000-00AA00389B71") // 'vids'
  static let audioType = AsfDemuxer.guid("73647561-0000-0010-8000-00AA00389B71") // 'auds'
  static let mpeg2PesType = AsfDemuxer.guid("E06D8020-DB46-11CF-B4D1-00805F6CBBEA")
  static let captionType = AsfDemuxer.guid("B88B8A89-B049-4C80-ADCF-5898985E22C1")
  static let mpeg2VideoSubtype = AsfDemuxer.guid("E06D8026-DB46-11CF-B4D1-00805F6CBBEA")
  static let mpeg1PayloadSubtype = AsfDemuxer.guid("E436EB81-524F-11CE-9F53-0020AF0BA770")
  static let mpeg2AudioSubtype = AsfDemuxer.guid("E06D802B-DB46-11CF-B4D1-00805F6CBBEA")
  static let ac3Subtype = AsfDemuxer.guid("E06D802C-DB46-11CF-B4D1-00805F6CBBEA")
  static let eac3Subtype = AsfDemuxer.guid("A7FB87AF-2D02-42FB-A4D4-05CD93843BDD")
  static let dvbSubtitleSubtype = AsfDemuxer.guid("34FFCBC3-D5B3-4171-9002-D4C60301697F")
  static let teletextSubtype = AsfDemuxer.guid("F72A76E3-EB0A-11D0-ACE4-0000C0CC16BA")
  static let ccSubtype = AsfDemuxer.guid("F52ADDAA-36F0-43F5-95EA-6D866484262A")
  static let protectedSubtype = AsfDemuxer.guid("46ADBD28-6FD0-4796-93B2-155C51DC048D")
  static let waveFormat = AsfDemuxer.guid("05589F81-C356-11CE-BF01-00AA0055595A")
  static let videoInfo = AsfDemuxer.guid("05589F80-C356-11CE-BF01-00AA0055595A")
  static let videoInfo2 = AsfDemuxer.guid("F72A76A0-EB0A-11D0-ACE4-0000C0CC16BA")
  static let mpeg2VideoFormat = AsfDemuxer.guid("E06D80E3-DB46-11CF-B4D1-00805F6CBBEA")
  static let mpeg1VideoFormat = AsfDemuxer.guid("05589F82-C356-11CE-BF01-00AA0055595A")
  static let protectedFormat = AsfDemuxer.guid("6739B36F-1D5F-4AC2-8192-28BB0E73D16A")

  /// The tail every FourCC / format-tag subtype shares.
  private static let baseTail = Array(videoType[4...])

  /// The stream an AM_MEDIA_TYPE describes, or nil for one the engine doesn't use.
  static func stream(major: [UInt8], subtype: [UInt8], formatType: [UInt8], format: Data) -> Stream? {
    var subtype = subtype, formatType = formatType, format = format
    if subtype == protectedSubtype, formatType == protectedFormat, format.count >= 32 {
      let tail = [UInt8](format.suffix(32))
      subtype = Array(tail[0..<16])
      formatType = Array(tail[16..<32])
      format = format.prefix(format.count - 32)
    }
    let fourCCSubtype = Array(subtype[4...]) == baseTail
    if major == audioType {
      var wave = formatType == waveFormat && format.count >= 16 ? format : Data(count: 18)
      if fourCCSubtype {
        // The subtype's format tag decides (MP3, AC-3, AAC, PCM…).
        let tag = UInt16(subtype[0]) | UInt16(subtype[1]) << 8
        wave[wave.startIndex] = UInt8(tag & 0xFF)
        wave[wave.startIndex + 1] = UInt8(tag >> 8)
      } else if subtype == ac3Subtype {
        setTag(&wave, 0x2000)
      } else if subtype == eac3Subtype {
        guard var (track, _) = RiffFormats.audio(wave) else { return nil }
        track.codecId = "A_EAC3"
        return .audio(track, .ac3)
      } else if subtype == mpeg1PayloadSubtype || subtype == mpeg2AudioSubtype {
        // MPEG1WAVEFORMATEX: fwHeadLayer picks the layer.
        let layer = wave.count >= 20 ? Int(Bytes.u16le(wave, 18)) : 2
        setTag(&wave, 0x0050)
        guard var (track, _) = RiffFormats.audio(wave) else { return nil }
        track.codecId = layer == 4 ? "A_MPEG/L3" : (layer == 1 ? "A_MPEG/L1" : "A_MPEG/L2")
        return .audio(track, .mpeg)
      }
      guard let (track, framing) = RiffFormats.audio(wave) else { return nil }
      return .audio(track, framing)
    }
    if major == videoType {
      var header: Data?
      var sequence: Data?
      if formatType == videoInfo, format.count >= 88 {
        header = format.subdata(in: (format.startIndex + 48)..<format.endIndex)
      } else if formatType == videoInfo2 || formatType == mpeg2VideoFormat || formatType == mpeg1VideoFormat, format.count >= 112 {
        let at = formatType == mpeg1VideoFormat ? 48 : 72
        header = format.subdata(in: (format.startIndex + at)..<(format.startIndex + at + 40))
        if formatType == mpeg2VideoFormat, format.count >= 132 {
          let length = Int(Bytes.u32le(format, 116))
          if length > 0, 132 + length <= format.count {
            sequence = format.subdata(in: (format.startIndex + 132)..<(format.startIndex + 132 + length))
          }
        }
      }
      var bitmap = header ?? Data(count: 40)
      if bitmap.count < 40 { bitmap.append(Data(count: 40 - bitmap.count)) }
      if fourCCSubtype {
        bitmap.replaceSubrange((bitmap.startIndex + 16)..<(bitmap.startIndex + 20), with: subtype[0..<4])
      } else if subtype == mpeg2VideoSubtype {
        bitmap.replaceSubrange((bitmap.startIndex + 16)..<(bitmap.startIndex + 20), with: Array("MPG2".utf8))
      }
      guard var video = RiffFormats.video(bitmap) else { return nil }
      // AvgTimePerFrame (100 ns units) right after the two rectangles and the bit rates.
      if header != nil, format.count >= 48 {
        let perFrame = Int64(bitPattern: Bytes.u64le(format, 40))
        if perFrame > 10_000, perFrame < 10_000_000 { video.track.defaultDurationNs = perFrame * 100 }
      }
      if video.track.codecId == "V_MPEG2" {
        // Windows Media Center writes an MPEG-1 style sequence header here that means nothing:
        // the stream's own one comes with the first frame.
        if let sequence, sequence.count > 12, StartCodeVideo.mpegSequence([UInt8](sequence))?.mpeg2 == true {
          video.track.codecPrivate = sequence
        }
      }
      return .video(video)
    }
    if major == mpeg2PesType, subtype == dvbSubtitleSubtype {
      var t = MediaTrack()
      t.kind = .subtitle
      t.codecId = "S_DVBSUB"
      return .subtitle(t)
    }
    if major == captionType, subtype == teletextSubtype || subtype == ccSubtype {
      var t = MediaTrack()
      t.kind = .subtitle
      t.codecId = subtype == teletextSubtype ? "S_DVBTELETEXT" : "S_EIA608"
      return .subtitle(t)
    }
    return nil
  }

  private static func setTag(_ wave: inout Data, _ tag: UInt16) {
    wave[wave.startIndex] = UInt8(tag & 0xFF)
    wave[wave.startIndex + 1] = UInt8(tag >> 8)
  }

  /// An AM_MEDIA_TYPE as ASF's binary media streams store it: major type, subtype, fixed size,
  /// temporal compression, sample size, format type, format size, format block.
  static func stream(binaryMedia b: Data) -> Stream? {
    guard b.count >= 64 else { return nil }
    let a = [UInt8](b)
    let length = Bytes.u32le(a, 60)
    guard 64 + length <= a.count else { return nil }
    return stream(major: Array(a[0..<16]), subtype: Array(a[16..<32]), formatType: Array(a[44..<60]),
                  format: Data(a[64..<(64 + length)]))
  }
}
