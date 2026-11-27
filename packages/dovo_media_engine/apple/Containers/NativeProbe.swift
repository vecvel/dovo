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
public enum NativeProbe {
  static var extensions: Set<String> { MediaReaders.extensions }

  /// A local file or an http(s) link whose path ends in an extension a reader handles.
  public static func isCandidate(_ url: URL) -> Bool { MediaReaders.isCandidate(url) }

  /// An MP4 / MOV: the engine plays it only when AVPlayer refuses it.
  public static func isFallbackCandidate(_ url: URL) -> Bool { MediaReaders.isFallbackCandidate(url) }

  public struct Plan {
    /// The video track, or nil for an audio-only file (the engine plays those too).
    let video: MediaTrack?
    /// The hardware path's format, or nil when a software decoder (NativeVideoDecoders) decodes it.
    let videoFormat: CMVideoFormatDescription?

    /// The video track of a plan known to have one: the AirPlay cast and the rewrap writer only take
    /// plans with a video (their entry points check), so this never traps there.
    var videoTrack: MediaTrack {
      guard let video else { preconditionFailure("a video-only path got an audio-only plan") }
      return video
    }
    let audios: [(track: MediaTrack, format: NativeFormats.Audio)]

    /// The video format an MP4 carries as it is (H.264, HEVC, Dolby Vision HEVC), else nil: the
    /// rewrap writer copies only those.
    var passthroughVideoFormat: CMVideoFormatDescription? {
      guard video != nil, let videoFormat else { return nil }
      switch CMFormatDescriptionGetMediaSubType(videoFormat) {
      case kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC: return videoFormat
      default: return nil
      }
    }
  }

  /// What [reader] plays natively: a video decoded in hardware (preferred) or by a software
  /// decoder, and the audio tracks it can play. An audio track it can't decode is left out of the
  /// track list rather than refusing the file (iOS has no other engine to hand it to); an
  /// audio-only file plays when at least one of its audio tracks does.
  static func plan(_ reader: MediaReader) -> Plan? {
    var audios: [(track: MediaTrack, format: NativeFormats.Audio)] = []
    for track in reader.tracks where track.kind == .audio && track.isEnabled {
      if let format = NativeFormats.audio(track) { audios.append((track, format)) }
    }
    let videos = reader.tracks.filter { $0.kind == .video && $0.isEnabled }
    guard var video = videos.first(where: { $0.isDefault }) ?? videos.first else {
      return audios.isEmpty ? nil : Plan(video: nil, videoFormat: nil, audios: audios)
    }
    guard !video.unsupportedEncoding else { return nil }
    // A container that doesn't state the colours or the bit depth: the stream's own SPS does.
    if let info = VideoSequenceInfo.fromRecord(codecId: video.codecId, video.codecPrivate) {
      let c = video.colour
      if c.primaries == nil, c.transfer == nil, c.matrix == nil {
        video.colour.primaries = info.colour.primaries
        video.colour.transfer = info.colour.transfer
        video.colour.matrix = info.colour.matrix
        video.colour.fullRange = info.colour.fullRange
      }
      if video.bitDepth == nil { video.bitDepth = max(info.bitDepthLuma, info.bitDepthChroma) }
    }
    let videoFormat = NativeFormats.video(video)
    guard videoFormat != nil || NativeVideoDecoders.handles(video) else { return nil }
    return Plan(video: video, videoFormat: videoFormat, audios: audios)
  }
}
