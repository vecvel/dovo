// OWNER: NAT-09
//
// The Smacker file reader (`.smk`; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video").
// A 104-byte header (size, frame count, frame period, flags, the four Huffman tree sizes and up to
// seven audio tracks), a table of frame sizes and flags, the trees, then the frames. A frame holds
// an optional palette update (skips, copies from the previous palette, and new 6-bit colours),
// then one chunk per audio track present, then the video bits. The reader keeps the palette and
// hands SmackerCodec packets of flags + palette + video bits (see SmackerDecoder.swift); the first
// audio track becomes PCM, Smacker audio or Bink audio packets.

import Foundation

final class SmackerReader: MediaReader {
  let container = MediaContainer.smacker
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private let source: MediaByteSource
  private var frameSizes: [Int] = []
  private var frameFlags: [UInt8] = []
  private var frameOffsets: [Int64] = []
  private let frameNs: Int64
  private var audioIndex: Int?
  private var audioSamples: Int64 = 0
  private var audioRate = 0
  private var audioFrameBytes = 1
  private var audioCodedWithSizes = false
  private var next = 0
  private var palette = [UInt8](repeating: 0, count: 768)
  private var pending: [MediaPacket] = []

  static let videoTrack = 1
  static let audioTrack = 2

  static func sniff(_ head: [UInt8]) -> Bool {
    head.count >= 4 && head[0] == 0x53 && head[1] == 0x4D && head[2] == 0x4B && (head[3] == 0x32 || head[3] == 0x34)
  }

  init?(source: MediaByteSource) {
    self.source = source
    guard let h = source.read(0, 104).map({ [UInt8]($0) }), h.count == 104, Self.sniff(h) else { return nil }
    let width = Bytes.u32le(h, 4), height = Bytes.u32le(h, 8)
    var frames = Bytes.u32le(h, 12)
    let period = Int32(bitPattern: UInt32(Bytes.u32le(h, 16)))
    let flags = Bytes.u32le(h, 20)
    if flags & 1 != 0 { frames += 1 }
    guard width > 0, height > 0, width <= 8192, height <= 8192, frames > 0, frames <= 0xFFFFFF else { return nil }
    // The period: positive in milliseconds, negative in units of 10 µs.
    frameNs = period < 0 ? Int64(-period) * 10_000 : (period > 0 ? Int64(period) * 1_000_000 : 100_000_000)
    let treeSize = Bytes.u32le(h, 52)
    let tableStart: Int64 = 104
    guard let table = source.read(tableStart, frames * 5).map({ [UInt8]($0) }), table.count == frames * 5 else { return nil }
    frameSizes = (0..<frames).map { Bytes.u32le(table, 4 * $0) }
    frameFlags = Array(table[(frames * 4)...])
    let treeStart = tableStart + Int64(frames * 5)
    guard treeSize < 1 << 28, let trees = source.read(treeStart, treeSize) else { return nil }
    var offset = treeStart + Int64(treeSize)
    for size in frameSizes {
      frameOffsets.append(offset)
      offset += Int64(size & ~3)
    }
    durationNs = Int64(frames) * frameNs
    var video = MediaTrack()
    video.number = Self.videoTrack
    video.kind = .video
    video.codecId = ClassicVideoCodecs.smackerId
    video.width = width
    video.height = height
    video.defaultDurationNs = frameNs
    // Line-doubled or interlaced files show each line twice.
    if flags & 6 != 0 {
      video.displayWidth = width
      video.displayHeight = height * 2
    }
    video.codecPrivate = Data(h[0..<4]) + Data(h[56..<72]) + trees
    tracks.append(video)
    for i in 0..<7 {
      let rate = Bytes.u16le(h, 72 + 4 * i) | Int(h[74 + 4 * i]) << 16
      let audioFlags = h[75 + 4 * i]
      guard rate > 0, audioIndex == nil else { continue }
      var a = MediaTrack()
      a.number = Self.audioTrack
      a.kind = .audio
      a.sampleRate = Double(rate)
      a.channels = audioFlags & 0x10 != 0 ? 2 : 1
      a.bitDepth = audioFlags & 0x20 != 0 ? 16 : 8
      if audioFlags & 0x08 != 0 || audioFlags & 0x04 != 0 {
        a.codecId = ClassicAudioCodecs.binkAudioId
        a.codecPrivate = Data([audioFlags & 0x08 != 0 ? 0 : 1])
        audioCodedWithSizes = true
      } else if audioFlags & 0x80 != 0 {
        a.codecId = ClassicAudioCodecs.smackerAudioId
        audioCodedWithSizes = true
      } else {
        a.codecId = "A_PCM/INT/LIT"
      }
      audioRate = rate
      audioFrameBytes = a.channels * (a.bitDepth ?? 8) / 8
      audioIndex = i
      tracks.append(a)
    }
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    // Back to the last keyframe at or before the target; the palette is rebuilt from the start.
    let target = max(0, min(frameSizes.count - 1, Int(ns / frameNs)))
    var key = 0
    for i in stride(from: target, through: 0, by: -1) where i == 0 || frameSizes[i] & 1 != 0 {
      key = i
      break
    }
    palette = [UInt8](repeating: 0, count: 768)
    pending = []
    // Palette updates are cumulative: replay them up to the keyframe.
    for i in 0..<key { _ = readFrame(i, emit: false) }
    next = key
    audioSamples = Int64(Double(key) * Double(frameNs) / 1e9 * Double(audioRate))
  }

  func nextPacket() -> MediaPacket? {
    while pending.isEmpty {
      guard next < frameSizes.count else { return nil }
      let packets = readFrame(next, emit: true)
      next += 1
      pending = packets
    }
    return pending.removeFirst()
  }

  /// The packets of frame [i] (updating the palette).
  private func readFrame(_ i: Int, emit: Bool) -> [MediaPacket] {
    let size = frameSizes[i] & ~3
    guard let data = source.read(frameOffsets[i], size).map({ [UInt8]($0) }), data.count == size else { return [] }
    var at = 0
    let flags = frameFlags[i]
    if flags & 1 != 0, at < data.count {
      let chunk = Int(data[at]) * 4
      guard chunk <= data.count else { return [] }
      updatePalette(data, at + 1, at + chunk)
      at += chunk
    }
    var out: [MediaPacket] = []
    let pts = Int64(i) * frameNs
    for track in 0..<7 where flags & (2 << track) != 0 {
      guard at + 4 <= data.count else { return out }
      let chunk = Bytes.u32le(data, at)
      guard chunk >= 4, at + chunk <= data.count else { return out }
      if track == audioIndex, emit {
        let payload = Data(data[(at + 4)..<(at + chunk)])
        let samples: Int64 = audioCodedWithSizes ? Int64(payload.count >= 4 ? Bytes.u32le([UInt8](payload.prefix(4)), 0) / max(1, audioFrameBytes) : 0)
          : Int64(payload.count / max(1, audioFrameBytes))
        let aPts = audioRate > 0 ? audioSamples * 1_000_000_000 / Int64(audioRate) : pts
        audioSamples += samples
        out.append(MediaPacket(track: Self.audioTrack, ptsNs: aPts, durationNs: nil, keyframe: true, data: payload))
      }
      at += chunk
    }
    guard emit else { return out }
    let key = i == 0 || frameSizes[i] & 1 != 0
    var packet = Data([key ? 2 : 0])
    packet.append(contentsOf: palette)
    packet.append(contentsOf: data[at...])
    out.insert(MediaPacket(track: Self.videoTrack, ptsNs: pts, durationNs: frameNs, keyframe: key, data: packet), at: 0)
    return out
  }

  /// Applies a palette chunk: skip runs (top bit), copies from the old palette (0x40), or a new
  /// colour of three 6-bit components.
  private func updatePalette(_ b: [UInt8], _ start: Int, _ end: Int) {
    let old = palette
    var at = start, entry = 0
    // Six-bit components widen by repeating their top bits.
    func level(_ v: UInt8) -> UInt8 { (v & 0x3F) << 2 | (v & 0x3F) >> 4 }
    while entry < 256, at < end {
      let t = b[at]
      at += 1
      if t & 0x80 != 0 {
        entry += Int(t & 0x7F) + 1
      } else if t & 0x40 != 0 {
        guard at < end else { return }
        let from = Int(b[at])
        at += 1
        let count = Int(t & 0x3F) + 1
        guard from + count <= 256 else { return }
        for k in 0..<count where entry < 256 {
          for c in 0..<3 { palette[entry * 3 + c] = old[(from + k) * 3 + c] }
          entry += 1
        }
      } else {
        guard at + 1 < end else { return }
        palette[entry * 3] = level(t)
        palette[entry * 3 + 1] = level(b[at])
        palette[entry * 3 + 2] = level(b[at + 1])
        at += 2
        entry += 1
      }
    }
  }
}
