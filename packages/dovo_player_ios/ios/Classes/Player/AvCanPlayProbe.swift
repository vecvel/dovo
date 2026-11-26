// OWNER: HYB-01
//
// `canPlay`: whether AVFoundation plays a URL, asked before the hybrid engine routes to AVPlayer.
// An AVURLAsset loads `playable`, `hasProtectedContent` and `tracks`; the URL is playable only if
// playable, not protected and with at least one track (HLS playlists list no asset tracks, so they
// need none). Loading that takes longer than 4 s counts as not playable. With the native engine on,
// an MP4 / MOV AVFoundation refuses gets the native engine's answer (its own MP4 reader). The reason
// never carries the URL.

import AVFoundation
import Foundation
import DovoMediaEngine

enum AvCanPlayProbe {
  static let timeout: TimeInterval = 4

  /// Whether [url] is an HLS playlist (by path extension), whose tracks live in the player item.
  static func isHls(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    return ext == "m3u8" || ext == "m3u"
  }

  /// [raw] as a URL: a `file://` or http(s) URL, or a bare absolute path.
  static func url(from raw: String) -> URL? {
    if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
    guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return nil }
    return ["file", "http", "https"].contains(scheme) ? url : nil
  }

  /// The probe result for [raw] (main thread in, main thread out). With [nativeFallback], an MP4 /
  /// MOV that AVFoundation refuses (not a timeout, not protected) is asked of the native engine.
  static func probe(_ raw: String, nativeFallback: Bool = false) async -> AvCanPlayResult {
    guard let url = url(from: raw) else {
      return AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false, reason: "unsupported scheme")
    }
    // A container the native engine reads (MKV, WebM, TS, M2TS, AVI, FLV, Ogg, ASF): the native
    // engine answers (the hybrid only asks when it is on).
    if NativeProbe.isCandidate(url) { return AvCanPlayResult(await NativeProbe.probe(url)) }
    let answer = await avFoundation(url)
    guard !answer.playable, nativeFallback, NativeProbe.isFallbackCandidate(url),
          answer.reason != "timeout", answer.reason != "protected" else { return answer }
    let native = AvCanPlayResult(await NativeProbe.probe(url))
    return native.playable ? native : answer
  }

  private static func avFoundation(_ url: URL) async -> AvCanPlayResult {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
    let keys = ["playable", "hasProtectedContent", "tracks"]
    let loaded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      // Both paths hop to the main queue, so the gate is only touched there.
      let gate = AvOnce()
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        guard gate.claim() else { return }
        asset.cancelLoading()
        continuation.resume(returning: false)
      }
      asset.loadValuesAsynchronously(forKeys: keys) {
        DispatchQueue.main.async {
          guard gate.claim() else { return }
          continuation.resume(returning: true)
        }
      }
    }
    guard loaded else {
      return AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false, reason: "timeout")
    }
    for key in keys {
      var error: NSError?
      if asset.statusOfValue(forKey: key, error: &error) != .loaded {
        let why = error.map { AvErrorMapper.describe($0) } ?? "not loaded"
        return AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false, reason: "\(key): \(why)")
      }
    }
    let tracks = asset.tracks
    let hasVideo = tracks.contains { $0.mediaType == .video }
    let hasAudio = tracks.contains { $0.mediaType == .audio }
    if !asset.isPlayable {
      return AvCanPlayResult(playable: false, hasVideo: hasVideo, hasAudio: hasAudio, reason: "not playable")
    }
    if asset.hasProtectedContent {
      return AvCanPlayResult(playable: false, hasVideo: hasVideo, hasAudio: hasAudio, reason: "protected")
    }
    if tracks.isEmpty && !isHls(url) {
      return AvCanPlayResult(playable: false, hasVideo: false, hasAudio: false, reason: "no tracks")
    }
    return AvCanPlayResult(playable: true, hasVideo: hasVideo || isHls(url), hasAudio: hasAudio || isHls(url), reason: nil)
  }
}

/// A one-shot gate (main thread only): the first [claim] wins.
final class AvOnce: @unchecked Sendable {
  private var claimed = false

  func claim() -> Bool {
    if claimed { return false }
    claimed = true
    return true
  }
}
