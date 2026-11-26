// OWNER: NAT-09
//
// Raw DV files (`.dv`, `.dif`; docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"):
// DV frames back to back, each a fixed number of 80-byte DIF blocks (IEC 61834, SMPTE 314M/370M).
// The reader hands out every frame as a video packet (`V_DV`, decoded by DvCodec) and the frame's
// audio, taken out of its audio DIF blocks, as 16-bit little-endian PCM.
//
// DV audio: each DIF sequence carries nine audio blocks of 72 sample bytes, shuffled across the
// frame; 16-bit samples are stored big-endian two bytes each, 12-bit (non-linear) ones as three
// bytes per left/right pair and expanded to 16 bits. The audio source pack names the rate, the
// quantization and how many samples this frame holds. The first stereo pair is read.

import Foundation

enum DvAudio {
  /// What the audio source pack of a frame says, or nil when the frame has no audio.
  struct Format {
    let sampleRate: Int
    let twelveBit: Bool
    let samples: Int
  }

  static func format(_ b: [UInt8], _ p: DvProfile) -> Format? {
    guard let pack = pack(b, 0x50) else { return nil }
    let frequency = Int(b[pack + 4] >> 3 & 7), quantization = Int(b[pack + 4] & 7)
    guard frequency < 3, quantization < 2 else { return nil }
    let minimum = p.fiveTwoFive ? [1580, 1452, 1053] : [1896, 1742, 1264]
    return Format(sampleRate: [48000, 44100, 32000][frequency], twelveBit: quantization == 1,
                  samples: minimum[frequency] + Int(b[pack + 1] & 0x3F))
  }

  /// The audio source pack (0x50) or control pack (0x51) in the first audio blocks of the frame.
  private static func pack(_ b: [UInt8], _ type: UInt8) -> Int? {
    for c in 0..<10 {
      let block = type == 0x50 ? (c & 1 == 1 ? 0 : 3) : (c & 1 == 1 ? 1 : 4)
      let at = 12000 * c + 80 * 6 + 80 * 16 * block + 3
      if at < b.count, b[at] == type { return at }
    }
    return nil
  }

  /// Where sample row [k] of audio block [j] in DIF sequence [i] lands: the blocks of a frame are
  /// interleaved over time so a lost sequence spreads into isolated samples.
  private static func position(_ i: Int, _ j: Int, _ p: DvProfile) -> Int {
    let half = p.fiveTwoFive ? 5 : 6, period = p.fiveTwoFive ? 30 : 36
    let groupOffset = p.fiveTwoFive ? [0, 20, 10] : [0, 26, 16]
    return (6 * (i % half) + groupOffset[j / 3]) % period + i / half + period * (j % 3)
  }

  /// One frame's first stereo pair as interleaved 16-bit little-endian PCM.
  static func extract(_ b: [UInt8], _ p: DvProfile) -> (Data, Format)? {
    guard let f = format(b, p) else { return nil }
    let stride = p.fiveTwoFive ? 90 : 108
    var pcm = [Int16](repeating: 0, count: f.samples * 2)
    let half = p.sequences / 2
    for i in 0..<p.sequences {
      for j in 0..<9 {
        let block = (i * 150 + 6 + j * 16) * 80
        guard block + 80 <= b.count else { continue }
        if !f.twelveBit {
          // Positions count interleaved samples: the first half of the sequences holds the left
          // channel (even positions), the second the right.
          for k in 0..<36 {
            let sample = position(i, j, p) + k * stride
            guard sample < f.samples * 2 else { continue }
            let at = block + 8 + 2 * k
            var v = Int16(bitPattern: UInt16(b[at]) << 8 | UInt16(b[at + 1]))
            if v == Int16.min { v = 0 }
            pcm[sample] = v
          }
        } else {
          // Three bytes carry a left and a right sample; the second half of the sequences holds
          // the second stereo pair, not read here.
          guard i < half else { continue }
          for k in 0..<24 {
            let at = block + 8 + 3 * k
            let left = Int(b[at]) << 4 | Int(b[at + 2]) >> 4
            let right = Int(b[at + 1]) << 4 | Int(b[at + 2]) & 0x0F
            let sample = position(i, j, p) + k * stride
            guard sample + 1 < f.samples * 2 else { continue }
            pcm[sample] = expand(left)
            pcm[sample + 1] = expand(right)
          }
        }
      }
    }
    let data = pcm.withUnsafeBytes { Data($0) }
    return (data, f)
  }

  /// A 12-bit non-linear sample to 16-bit linear (IEC 61834-4: segments of doubling step).
  static func expand(_ code: Int) -> Int16 {
    if code == 0x800 { return 0 }
    let v = code >= 0x800 ? code - 0x1000 : code
    let magnitude = v < 0 ? -v - 1 : v
    let segment = magnitude >> 8
    guard segment >= 2 else { return Int16(v) }
    let shift = segment - 1
    let linear = ((magnitude - 256 * shift) << shift)
    return Int16(clamping: v < 0 ? -linear - 1 : linear)
  }
}

final class DvReader: MediaReader {
  let container = MediaContainer.dv
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private let source: MediaByteSource
  private let profile: DvProfile
  private let frameNs: Int64
  private let frameCount: Int
  private var next = 0
  private var pendingAudio: MediaPacket?

  static let videoTrack = 1
  static let audioTrack = 2

  /// Whether [head] starts with a DIF header block.
  static func sniff(_ head: [UInt8]) -> Bool {
    head.count >= 4 && head[0] == 0x1F && head[1] == 0x07 && head[2] == 0x00 && head[3] & 0x7F == 0x3F
  }

  init?(source: MediaByteSource) {
    self.source = source
    guard let first = source.read(0, Int(min(source.size, 576000))) else { return nil }
    let b = [UInt8](first)
    guard Self.sniff(b), let p = DvProfile.of(b), b.count >= p.frameSize || Int64(b.count) == source.size else { return nil }
    profile = p
    frameNs = Int64(p.rate.0) * 1_000_000_000 / Int64(p.rate.1)
    frameCount = Int(source.size / Int64(p.frameSize))
    guard frameCount > 0 else { return nil }
    durationNs = Int64(frameCount) * frameNs
    var video = MediaTrack()
    video.number = Self.videoTrack
    video.kind = .video
    video.codecId = ClassicVideoCodecs.dvId
    video.width = p.width
    video.height = p.height
    video.defaultDurationNs = frameNs
    video.interlaced = p.height == 720 ? 2 : 1
    tracks.append(video)
    if b.count >= p.frameSize, let (_, f) = DvAudio.extract(Array(b[0..<p.frameSize]), p) {
      var audio = MediaTrack()
      audio.number = Self.audioTrack
      audio.kind = .audio
      audio.codecId = "A_PCM/INT/LIT"
      audio.sampleRate = Double(f.sampleRate)
      audio.channels = 2
      audio.bitDepth = 16
      tracks.append(audio)
    }
  }

  func seek(toNs ns: Int64, videoTrack: Int?) {
    next = max(0, min(frameCount, Int(ns / frameNs)))
    pendingAudio = nil
  }

  func nextPacket() -> MediaPacket? {
    if let audio = pendingAudio {
      pendingAudio = nil
      return audio
    }
    guard next < frameCount, let data = source.read(Int64(next) * Int64(profile.frameSize), profile.frameSize) else { return nil }
    let pts = Int64(next) * frameNs
    next += 1
    if tracks.count > 1, let (pcm, _) = DvAudio.extract([UInt8](data), profile) {
      pendingAudio = MediaPacket(track: Self.audioTrack, ptsNs: pts, durationNs: frameNs, keyframe: true, data: pcm)
    }
    return MediaPacket(track: Self.videoTrack, ptsNs: pts, durationNs: frameNs, keyframe: true, data: data)
  }
}

/// The readers of raw DV and the game formats, for MediaReaders.
enum ClassicReaders {
  static func sniff(_ head: [UInt8]) -> MediaContainer? {
    if DvReader.sniff(head) { return .dv }
    if SmackerReader.sniff(head) { return .smacker }
    if BinkReader.headerOffset(head) != nil { return .bink }
    return nil
  }

  static func open(_ source: MediaByteSource, head: [UInt8]) -> MediaReader? {
    switch sniff(head) {
    case .dv: return DvReader(source: source)
    case .smacker: return SmackerReader(source: source)
    case .bink: return BinkReader(source: source)
    default: return nil
    }
  }
}
