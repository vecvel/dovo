// OWNER: NAT-09
//
// Dovo's own Opus decoder, one elementary stream (RFC 6716 with the RFC 8251 updates): packet
// framing (codes 0 to 3, padding, the self-delimited framing of multistream packets, appendix B),
// the SILK, hybrid and CELT modes, redundant CELT frames and the cross-fades at mode switches
// (section 4.5), concealment of missing packets, and the output gain of the Ogg / Matroska header.
// Output is 48 kHz float PCM, interleaved over the decoder's one or two channels.

final class OpusDecoder {
  private enum Mode: Int { case none = 0, silk, hybrid, celt }

  /// The longest packet: 120 ms at 48 kHz.
  static let maxFrames = 5760

  let channels: Int
  /// Output gain in 1/256 dB (the header's gain, applied like the reference decoder applies it).
  var gainQ8 = 0

  private let celt: OpusCeltDecoder
  private let silk = OpusSilkDecoder()
  private var streamChannels: Int
  private var bandwidth = 0
  private var mode = Mode.none
  private var prevMode = Mode.none
  private var frameSize = 120
  private var prevRedundancy = false
  /// SILK's last configuration, kept for concealment.
  private var silkInternalRate = 16000
  private var silkStreamChannels: Int
  private(set) var finalRange: UInt32 = 0

  private var silkPcm = [Int16](repeating: 0, count: 2880 * 2)
  private var transition = [Float](repeating: 0, count: 240 * 2)
  private var redundant = [Float](repeating: 0, count: 240 * 2)

  init(channels: Int) {
    self.channels = channels
    celt = OpusCeltDecoder(channels: channels)
    streamChannels = channels
    silkStreamChannels = channels
  }

  /// Forgets everything (after a seek).
  func reset() {
    celt.reset()
    silk.reset()
    streamChannels = channels
    silkStreamChannels = channels
    bandwidth = 0
    mode = .none
    prevMode = .none
    frameSize = 120
    prevRedundancy = false
    finalRange = 0
  }

  // MARK: Framing

  /// A parsed packet: each frame's offset and size, the payload start, and the bytes the packet
  /// took (for a self-delimited packet inside a multistream one).
  struct Packet {
    var toc: UInt8 = 0
    var frames: [(offset: Int, size: Int)] = []
    var consumed = 0

    /// 48 kHz samples per frame of a TOC byte (RFC 6716 3.1).
    static func samplesPerFrame(_ toc: UInt8) -> Int {
      if toc & 0x80 != 0 { return (48000 << Int((toc >> 3) & 3)) / 400 }
      if toc & 0x60 == 0x60 { return toc & 0x08 != 0 ? 960 : 480 }
      let size = Int((toc >> 3) & 3)
      return size == 3 ? 2880 : (48000 << size) / 100
    }

    var samples: Int { frames.count * Self.samplesPerFrame(toc) }

    /// RFC 6716 3.2 and appendix B; nil for a malformed packet.
    init?(_ p: UnsafePointer<UInt8>, count: Int, selfDelimited: Bool) {
      guard count > 0 else { return nil }
      toc = p[0]
      var pos = 1
      var len = count - 1
      var lastSize = len
      var sizes: [Int] = []
      var cbr = false
      var padding = 0
      func size() -> Int? {
        guard len >= 1 else { return nil }
        if p[pos] < 252 {
          defer { pos += 1; len -= 1 }
          return Int(p[pos])
        }
        guard len >= 2 else { return nil }
        defer { pos += 2; len -= 2 }
        return Int(p[pos]) + 4 * Int(p[pos + 1])
      }
      let frameSamples = Self.samplesPerFrame(toc)
      var frameCount: Int
      switch toc & 3 {
      case 0:
        frameCount = 1
      case 1:
        frameCount = 2
        cbr = true
        if !selfDelimited {
          guard len & 1 == 0 else { return nil }
          lastSize = len / 2
          sizes = [lastSize]
        }
      case 2:
        frameCount = 2
        guard let first = size(), first <= len else { return nil }
        sizes = [first]
        lastSize = len - first
      default:
        guard len >= 1 else { return nil }
        let header = p[pos]
        pos += 1
        len -= 1
        frameCount = Int(header & 0x3F)
        guard frameCount > 0, frameSamples * frameCount <= 5760 else { return nil }
        if header & 0x40 != 0 {
          var v: Int
          repeat {
            guard len > 0 else { return nil }
            v = Int(p[pos])
            pos += 1
            len -= 1
            let t = v == 255 ? 254 : v
            len -= t
            padding += t
          } while v == 255
        }
        guard len >= 0 else { return nil }
        cbr = header & 0x80 == 0
        if !cbr {
          lastSize = len
          for _ in 0..<(frameCount - 1) {
            let before = len
            guard let s = size(), s <= len else { return nil }
            sizes.append(s)
            lastSize -= (before - len) + s
          }
          guard lastSize >= 0 else { return nil }
        } else if !selfDelimited {
          lastSize = len / frameCount
          guard lastSize * frameCount == len else { return nil }
          sizes = [Int](repeating: lastSize, count: frameCount - 1)
        }
      }
      if selfDelimited {
        let before = len
        guard let s = size(), s <= len else { return nil }
        let bytes = before - len
        if cbr {
          guard s * frameCount <= len else { return nil }
          sizes = [Int](repeating: s, count: frameCount)
        } else {
          guard bytes + s <= lastSize else { return nil }
          sizes.append(s)
        }
      } else {
        guard lastSize <= 1275 else { return nil }
        sizes.append(lastSize)
      }
      guard sizes.count == frameCount else { return nil }
      var at = pos
      for s in sizes {
        guard s <= 1275 else { return nil }
        frames.append((at, s))
        at += s
      }
      guard at <= count else { return nil }
      consumed = min(count, at + padding)
    }
  }

  // MARK: Frames

  private func smoothFade(_ in1: UnsafePointer<Float>, _ in2: UnsafePointer<Float>, _ out: UnsafeMutablePointer<Float>) {
    let window = OpusTables.celtWindow
    for c in 0..<channels {
      for i in 0..<120 {
        let w = window[i] * window[i]
        out[i * channels + c] = w * in2[i * channels + c] + (1 - w) * in1[i * channels + c]
      }
    }
  }

  private static let silence: [UInt8] = [0xFF, 0xFF]

  /// One Opus frame (or its concealment when [data] is nil) into [pcm]; the samples decoded.
  private func decodeFrame(_ dataIn: UnsafePointer<UInt8>?, count lenIn: Int, into pcm: UnsafeMutablePointer<Float>,
                           frameSize frameSizeIn: Int) -> Int {
    var data = dataIn
    var len = lenIn
    var frameSize = min(frameSizeIn, 5760)
    guard frameSize >= 120 else { return -1 }
    if len <= 1 {
      data = nil
      frameSize = min(frameSize, self.frameSize)
    }
    var audioSize: Int
    var mode: Mode
    var bandwidth: Int
    var rd: OpusRangeDecoder?
    if let data {
      audioSize = self.frameSize
      mode = self.mode
      bandwidth = self.bandwidth
      rd = OpusRangeDecoder(data, count: len)
    } else {
      audioSize = frameSize
      mode = prevRedundancy ? .celt : prevMode
      bandwidth = -1
      if mode == .none {
        for i in 0..<(audioSize * channels) { pcm[i] = 0 }
        return audioSize
      }
      if audioSize > 960 {
        var out = pcm
        var left = audioSize
        repeat {
          let n = decodeFrame(nil, count: 0, into: out, frameSize: min(left, 960))
          guard n > 0 else { return -1 }
          out += n * channels
          left -= n
        } while left > 0
        return frameSize
      } else if audioSize < 960 {
        if audioSize > 480 {
          audioSize = 480
        } else if mode != .silk && audioSize > 240 && audioSize < 480 {
          audioSize = 240
        }
      }
    }
    var transition = data != nil && prevMode != .none &&
      ((mode == .celt && prevMode != .celt && !prevRedundancy) || (mode != .celt && prevMode == .celt))
    if transition && mode == .celt {
      _ = self.transition.withUnsafeMutableBufferPointer {
        decodeFrame(nil, count: 0, into: $0.baseAddress!, frameSize: min(240, audioSize))
      }
    }
    guard audioSize <= frameSize else { return -1 }
    frameSize = audioSize

    if mode != .celt {
      if prevMode == .celt { silk.reset() }
      let payloadMs = max(10, 1000 * audioSize / 48000)
      if data != nil {
        silkStreamChannels = streamChannels
        if mode == .silk {
          silkInternalRate = bandwidth == 0 ? 8000 : (bandwidth == 1 ? 12000 : 16000)
        } else {
          silkInternalRate = 16000
        }
      }
      var decoded = 0
      var dummy = OpusRangeDecoder(Self.silence, count: 0)
      while decoded < frameSize {
        let n = silkPcm.withUnsafeMutableBufferPointer { buffer -> Int in
          if rd != nil {
            return silk.decode(&rd!, outChannels: channels, streamChannels: silkStreamChannels, internalRate: silkInternalRate,
                               payloadMs: payloadMs, lost: data == nil, firstFrame: decoded == 0,
                               into: buffer.baseAddress! + decoded * channels)
          }
          return silk.decode(&dummy, outChannels: channels, streamChannels: silkStreamChannels, internalRate: silkInternalRate,
                             payloadMs: payloadMs, lost: true, firstFrame: decoded == 0,
                             into: buffer.baseAddress! + decoded * channels)
        }
        guard n > 0 else { return -1 }
        decoded += n
      }
    }

    var startBand = 0
    var redundancy = false
    var redundancyBytes = 0
    var celtToSilk = false
    if mode != .celt, data != nil, var r = rd, r.tell + 17 + (mode == .hybrid ? 20 : 0) <= 8 * len {
      redundancy = mode == .hybrid ? r.bit(logp: 12) : true
      if redundancy {
        celtToSilk = r.bit(logp: 1)
        redundancyBytes = mode == .hybrid ? Int(r.uniform(256)) + 2 : len - ((r.tell + 7) >> 3)
        len -= redundancyBytes
        if len * 8 < r.tell {
          len = 0
          redundancyBytes = 0
          redundancy = false
        }
        r.storage -= redundancyBytes
      }
      rd = r
    }
    if mode != .celt { startBand = 17 }
    if redundancy { transition = false }
    if transition && mode != .celt {
      _ = self.transition.withUnsafeMutableBufferPointer {
        decodeFrame(nil, count: 0, into: $0.baseAddress!, frameSize: min(240, audioSize))
      }
    }
    if bandwidth >= 0 {
      celt.endBand = [13, 17, 17, 19, 21][bandwidth]
    }
    celt.streamChannels = streamChannels
    var redundantRange: UInt32 = 0
    var noDecoder: OpusRangeDecoder?
    if redundancy && celtToSilk, let data {
      celt.startBand = 0
      redundant.withUnsafeMutableBufferPointer {
        _ = celt.decode(data + len, count: redundancyBytes, frameSize: 240, rd: &noDecoder, into: $0.baseAddress!)
      }
      redundantRange = celt.rng
    }
    celt.startBand = startBand
    var celtOk = true
    if mode != .silk {
      let celtFrame = min(960, frameSize)
      if mode != prevMode && prevMode != .none && !prevRedundancy { celt.reset() }
      celtOk = celt.decode(data, count: len, frameSize: celtFrame, rd: &rd, into: pcm)
    } else {
      for i in 0..<(frameSize * channels) { pcm[i] = 0 }
      if prevMode == .hybrid && !(redundancy && celtToSilk && prevRedundancy) {
        celt.startBand = 0
        Self.silence.withUnsafeBufferPointer {
          _ = celt.decode($0.baseAddress!, count: 2, frameSize: 120, rd: &noDecoder, into: pcm)
        }
      }
    }
    if mode != .celt {
      for i in 0..<(frameSize * channels) { pcm[i] = pcm[i] + (1 / 32768.0 as Float) * Float(silkPcm[i]) }
    }
    if redundancy && !celtToSilk, let data {
      celt.reset()
      celt.startBand = 0
      redundant.withUnsafeMutableBufferPointer {
        _ = celt.decode(data + len, count: redundancyBytes, frameSize: 240, rd: &noDecoder, into: $0.baseAddress!)
      }
      redundantRange = celt.rng
      let at = pcm + channels * (frameSize - 120)
      redundant.withUnsafeBufferPointer { smoothFade(at, $0.baseAddress! + channels * 120, at) }
    }
    if redundancy && celtToSilk && (prevMode != .silk || prevRedundancy) {
      for i in 0..<(120 * channels) { pcm[i] = redundant[i] }
      redundant.withUnsafeBufferPointer { smoothFade($0.baseAddress! + channels * 120, pcm + channels * 120, pcm + channels * 120) }
    }
    if transition {
      self.transition.withUnsafeBufferPointer { t in
        if audioSize >= 240 {
          for i in 0..<(120 * channels) { pcm[i] = t[i] }
          smoothFade(t.baseAddress! + channels * 120, pcm + channels * 120, pcm + channels * 120)
        } else {
          smoothFade(t.baseAddress!, pcm, pcm)
        }
      }
    }
    if gainQ8 != 0 {
      let gain = celtExp2(6.48814081e-4 * Float(gainQ8))
      for i in 0..<(frameSize * channels) { pcm[i] = pcm[i] * gain }
    }
    finalRange = len <= 1 ? 0 : (rd?.range ?? 0) ^ redundantRange
    prevMode = mode
    prevRedundancy = redundancy && !celtToSilk
    return celtOk ? audioSize : -1
  }

  // MARK: Packets

  /// Decodes one packet into [pcm] (room for 5760 frames × channels). A nil or empty packet
  /// conceals [lostFrames] samples. Returns the samples per channel, or nil for a malformed packet.
  func decode(_ data: UnsafePointer<UInt8>?, count: Int, packet: Packet? = nil, lostFrames: Int = 960,
              into pcm: UnsafeMutablePointer<Float>) -> Int? {
    guard let data, count > 0 else {
      var done = 0
      let total = min(max(lostFrames - lostFrames % 120, 120), Self.maxFrames)
      while done < total {
        let n = decodeFrame(nil, count: 0, into: pcm + done * channels, frameSize: total - done)
        guard n > 0 else { return nil }
        done += n
      }
      return done
    }
    guard let parsed = packet ?? Packet(data, count: count, selfDelimited: false) else { return nil }
    let toc = parsed.toc
    if toc & 0x80 != 0 {
      mode = .celt
      let b = Int((toc >> 5) & 3)
      bandwidth = b == 0 ? 0 : b + 1
    } else if toc & 0x60 == 0x60 {
      mode = .hybrid
      bandwidth = toc & 0x10 != 0 ? 4 : 3
    } else {
      mode = .silk
      bandwidth = Int((toc >> 5) & 3)
    }
    frameSize = Packet.samplesPerFrame(toc)
    streamChannels = toc & 4 != 0 ? 2 : 1
    var samples = 0
    for frame in parsed.frames {
      let n = decodeFrame(data + frame.offset, count: frame.size, into: pcm + samples * channels,
                          frameSize: Self.maxFrames - samples)
      guard n > 0 else { return nil }
      samples += n
    }
    return samples
  }
}
