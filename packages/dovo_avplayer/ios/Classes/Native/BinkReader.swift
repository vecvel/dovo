// OWNER: NAT-09
//
// The Bink file reader (`.bik`, `.bk2`; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game
// video"): a header (signature and revision, frame count, size, frame rate, video flags, audio
// tracks with rate and flags), a table of frame offsets whose low bit marks keyframes, then the
// frames, each holding one sized chunk per audio track before the video data. Files wrapped in
// 512-byte "SMUS" blocks are found by their inner header. The first audio track is read.

import Foundation

final class BinkReader: MediaReader {
  let container = MediaContainer.bink
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private let source: MediaByteSource
  private var offsets: [Int64] = []
  private var keyframes: [Bool] = []
  private let frameNs: Double
  private var audioTracks = 0
  private var audioChannels = 1
  private var audioRate = 0
  private var audioSamples: Int64 = 0
  private var next = 0
  private var pending: [MediaPacket] = []

  static let videoTrack = 1
  static let audioTrack = 2

  /// The offset of the Bink header in [head] (0, or past "SMUS" blocks), or nil.
  static func headerOffset(_ head: [UInt8]) -> Int? {
    var at = 0
    let wrapped = head.count >= 4 && Array(head[0..<4]) == Array("SMUS".utf8)
    repeat {
      if at + 36 <= head.count, isHeader(head, at) { return at }
      at += 512
    } while wrapped && at + 36 <= head.count
    return nil
  }

  private static func isHeader(_ b: [UInt8], _ at: Int) -> Bool {
    let bink1 = b[at] == 0x42 && b[at + 1] == 0x49 && b[at + 2] == 0x4B && Array("bfghik".utf8).contains(b[at + 3])
    let bink2 = b[at] == 0x4B && b[at + 1] == 0x42 && b[at + 2] == 0x32 && Array("adfghijk".utf8).contains(b[at + 3])
    guard bink1 || bink2 else { return false }
    let w = Bytes.u32le(b, at + 20), h = Bytes.u32le(b, at + 24)
    return Bytes.u32le(b, at + 8) > 0 && w > 0 && w <= 7680 && h > 0 && h <= 4800 && Bytes.u32le(b, at + 28) > 0
      && Bytes.u32le(b, at + 32) > 0
  }

  init?(source: MediaByteSource) {
    self.source = source
    guard let head = source.read(0, Int(min(source.size, 16384))).map({ [UInt8]($0) }), let base = Self.headerOffset(head),
          let h = source.read(Int64(base), 44).map({ [UInt8]($0) }), h.count == 44 else { return nil }
    let bink2 = h[0] == 0x4B
    let revision = h[3]
    let fileSize = Int64(Bytes.u32le(h, 4)) + 8
    let frames = Bytes.u32le(h, 8)
    guard frames > 0, frames <= 1_000_000 else { return nil }
    let width = Bytes.u32le(h, 20), height = Bytes.u32le(h, 24)
    let rateNum = Bytes.u32le(h, 28), rateDen = Bytes.u32le(h, 32)
    frameNs = Double(rateDen) / Double(rateNum) * 1e9
    audioTracks = Bytes.u32le(h, 40)
    guard audioTracks <= 256 else { return nil }
    var at = Int64(base) + 44
    if (!bink2 && revision == 0x6B) || (bink2 && [0x69, 0x6A, 0x6B].contains(revision)) { at += 4 }
    var video = MediaTrack()
    video.number = Self.videoTrack
    video.kind = .video
    video.codecId = ClassicVideoCodecs.binkId
    video.width = width
    video.height = height
    video.defaultDurationNs = Int64(frameNs)
    video.codecPrivate = Data(h[0..<4]) + Data(h[36..<40])
    tracks.append(video)
    if audioTracks > 0 {
      at += Int64(4 * audioTracks)
      guard let info = source.read(at, 4 * audioTracks).map({ [UInt8]($0) }), info.count == 4 * audioTracks else { return nil }
      at += Int64(8 * audioTracks)
      let rate = Bytes.u16le(info, 0), flags = Bytes.u16le(info, 2)
      if rate > 0 {
        var a = MediaTrack()
        a.number = Self.audioTrack
        a.kind = .audio
        a.codecId = ClassicAudioCodecs.binkAudioId
        a.sampleRate = Double(rate)
        a.channels = flags & 0x2000 != 0 ? 2 : 1
        a.bitDepth = 16
        // The DCT flag, the revision letter, and bit 7 for second-generation files.
        a.codecPrivate = Data([flags & 0x1000 != 0 ? 1 : 0, revision | (bink2 ? 0x80 : 0)])
        audioRate = rate
        audioChannels = a.channels
        tracks.append(a)
      }
    }
    guard let table = source.read(at, 4 * frames).map({ [UInt8]($0) }), table.count == 4 * frames else { return nil }
    for i in 0..<frames {
      let raw = Bytes.u32le(table, 4 * i)
      offsets.append(Int64(raw & ~1) + Int64(base))
      keyframes.append(i == 0 || raw & 1 != 0)
    }
    offsets.append(fileSize + Int64(base))
    for i in 0..<frames where offsets[i + 1] <= offsets[i] { return nil }
    durationNs = Int64(Double(frames) * frameNs)
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    let target = max(0, min(keyframes.count - 1, Int(Double(ns) / frameNs)))
    var key = 0
    for i in stride(from: target, through: 0, by: -1) where keyframes[i] {
      key = i
      break
    }
    next = key
    pending = []
    audioSamples = Int64(Double(key) * frameNs / 1e9 * Double(audioRate))
  }

  func nextPacket() -> MediaPacket? {
    while pending.isEmpty {
      guard next < keyframes.count else { return nil }
      pending = readFrame(next)
      next += 1
    }
    return pending.removeFirst()
  }

  private func readFrame(_ i: Int) -> [MediaPacket] {
    let size = Int(offsets[i + 1] - offsets[i])
    guard size > 0, size < 1 << 28, let data = source.read(offsets[i], size).map({ [UInt8]($0) }), data.count == size else { return [] }
    var at = 0
    var out: [MediaPacket] = []
    let pts = Int64(Double(i) * frameNs)
    for t in 0..<audioTracks {
      guard at + 4 <= data.count else { return out }
      let chunk = Bytes.u32le(data, at)
      at += 4
      guard at + chunk <= data.count else { return out }
      if t == 0, chunk >= 4, tracks.count > 1 {
        let aPts = audioRate > 0 ? audioSamples * 1_000_000_000 / Int64(audioRate) : pts
        audioSamples += Int64(Bytes.u32le(data, at) / (2 * audioChannels))
        out.append(MediaPacket(track: Self.audioTrack, ptsNs: aPts, durationNs: nil, keyframe: true, data: Data(data[at..<(at + chunk)])))
      }
      at += chunk
    }
    out.insert(MediaPacket(track: Self.videoTrack, ptsNs: pts, durationNs: Int64(frameNs), keyframe: keyframes[i],
                           data: Data(data[at...])), at: 0)
    return out
  }
}
