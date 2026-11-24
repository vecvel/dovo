// OWNER: NAT-01
//
// What the native engine plays (docs/v1.2/player/NATIVE_ENGINE.md): a Matroska file or link whose
// video the device decodes in hardware or one of Dovo's software decoders decodes, and whose every
// audio track the engine decodes. Shared by the player, the MP4 rewrap writer and the Mac codec
// harness.

import CoreMedia
import Foundation

/// Whether the native engine plays a file or link, and what it would play.
enum NativeMkvProbe {
  static let extensions: Set<String> = ["mkv", "webm"]

  /// A local file or an http(s) link whose path ends in a Matroska extension.
  static func isCandidate(_ url: URL) -> Bool {
    guard extensions.contains(url.pathExtension.lowercased()) else { return false }
    if url.isFileURL { return true }
    let scheme = url.scheme?.lowercased()
    return scheme == "http" || scheme == "https"
  }

  struct Plan {
    let video: MkvTrack
    /// The hardware path's format, or nil when a software decoder (NativeVideoDecoders) decodes it.
    let videoFormat: CMVideoFormatDescription?
    let audios: [(track: MkvTrack, format: NativeFormats.Audio)]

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

  /// What [demuxer] plays natively: a video decoded in hardware (preferred) or by a software
  /// decoder, and only playable audio tracks (a file with one audio track the engine can't play
  /// stays with libmpv, so none is lost).
  static func plan(_ demuxer: MkvDemuxer) -> Plan? {
    let videos = demuxer.tracks.filter { $0.kind == .video && $0.isEnabled }
    guard let video = videos.first(where: { $0.isDefault }) ?? videos.first, !video.unsupportedEncoding else { return nil }
    let videoFormat = NativeFormats.video(video)
    guard videoFormat != nil || NativeVideoDecoders.handles(video) else { return nil }
    var audios: [(track: MkvTrack, format: NativeFormats.Audio)] = []
    for track in demuxer.tracks where track.kind == .audio && track.isEnabled {
      guard let format = NativeFormats.audio(track) else { return nil }
      audios.append((track, format))
    }
    return Plan(video: video, videoFormat: videoFormat, audios: audios)
  }
}
