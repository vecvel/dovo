// OWNER: NAT-01
//
// What the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md): a file or link in a container
// one of its readers knows (Matroska / WebM, MPEG-TS / M2TS, AVI, FLV, Ogg, ASF, and MP4 / MOV that
// AVPlayer refuses) whose video the
// device decodes in hardware or one of Dovo's software decoders decodes, and whose every audio
// track the engine decodes. Shared by the player, the MP4 rewrap writer and the Mac codec harness.

import CoreMedia
import Foundation

/// Whether the native engine plays a file or link, and what it would play.
enum NativeProbe {
  static var extensions: Set<String> { MediaReaders.extensions }

  /// A local file or an http(s) link whose path ends in an extension a reader handles.
  static func isCandidate(_ url: URL) -> Bool { MediaReaders.isCandidate(url) }

  /// An MP4 / MOV: the engine plays it only when AVPlayer refuses it.
  static func isFallbackCandidate(_ url: URL) -> Bool { MediaReaders.isFallbackCandidate(url) }

  struct Plan {
    let video: MediaTrack
    /// The hardware path's format, or nil when a software decoder (NativeVideoDecoders) decodes it.
    let videoFormat: CMVideoFormatDescription?
    let audios: [(track: MediaTrack, format: NativeFormats.Audio)]

    /// The video format an MP4 carries as it is (H.264, HEVC, Dolby Vision HEVC), else nil: the
    /// rewrap writer copies only those.
    var passthroughVideoFormat: CMVideoFormatDescription? {
      guard let videoFormat else { return nil }
      switch CMFormatDescriptionGetMediaSubType(videoFormat) {
      case kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC: return videoFormat
      default: return nil
      }
    }
  }

  /// What [reader] plays natively: a video decoded in hardware (preferred) or by a software
  /// decoder, and only playable audio tracks (a file with one audio track the engine can't play
  /// stays with libmpv, so none is lost).
  static func plan(_ reader: MediaReader) -> Plan? {
    let videos = reader.tracks.filter { $0.kind == .video && $0.isEnabled }
    guard let video = videos.first(where: { $0.isDefault }) ?? videos.first, !video.unsupportedEncoding else { return nil }
    let videoFormat = NativeFormats.video(video)
    guard videoFormat != nil || NativeVideoDecoders.handles(video) else { return nil }
    var audios: [(track: MediaTrack, format: NativeFormats.Audio)] = []
    for track in reader.tracks where track.kind == .audio && track.isEnabled {
      guard let format = NativeFormats.audio(track) else { return nil }
      audios.append((track, format))
    }
    return Plan(video: video, videoFormat: videoFormat, audios: audios)
  }
}

/// The probe's name from the Matroska-only engine, kept while code written against it moves over.
typealias NativeMkvProbe = NativeProbe
